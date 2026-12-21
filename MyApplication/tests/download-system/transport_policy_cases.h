/**
 * 统一传输策略的真实生产路径回归。
 *
 * 本头在 native.cpp 的宿主夹具 helpers 之后引入：直接运行真实 DownloadEngine、
 * worker/CURLM、Range 和磁盘提交，不在测试里复制下载重试算法。服务器只监听回环，
 * 目标均位于命令行指定的 fixture root；不访问公网或用户实例。
 */
#pragma once

#include <algorithm>
#include <cassert>
#include <atomic>
#include <chrono>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <string>
#include <thread>
#include <sys/socket.h>
#include <arpa/inet.h>
#include <poll.h>
#include <unistd.h>
#include <sys/time.h>
#include <new>
#include "engine.h"
#include "sha1.h"
#include "transport_policy.h"

namespace transport_policy_cases {

/**
 * 一次断流→Range重试→相对重定向→最终206，或一次503冷却→成功。
 * 每个 server 单独占回环 IP，避免其他用例保留的合法主机冷却影响测试前提。
 */
class HttpFixture {
public:
    enum class Mode { ResumedRedirect, Redirect, Cooldown, Complete, ServerError, Missing, IgnoreResumedRange,
                      StalledSuffix, ProgressingSuffix, StalledArchive };
    const Mode mode;
    const std::string host;
    std::string payload;
    std::string redirect_target;
    // 精确匹配最终 request-target（含 query）；默认值保留原有传输策略场景。
    const std::string expected_target;
    // 真实 CERNET 节点对未携带产品 UA 的跳转请求返回 403；默认关闭以保留其他夹具语义。
    const bool require_redirect_user_agent;
    int listener = -1;
    int port = 0;
    std::atomic<bool> stopping{false};
    std::atomic<int> head_requests{0}, origin_requests{0}, target_requests{0};
    std::atomic<int64_t> target_offset{-1};
    std::atomic<int64_t> last_offset{-1};
    std::atomic<int> exact_suffix_requests{0};
    std::thread worker;

    HttpFixture(size_t bytes, Mode fixture_mode, std::string address, std::string target = {},
                std::string expected = "/target", bool require_ua = false)
        : mode(fixture_mode), host(std::move(address)), redirect_target(std::move(target)),
          expected_target(std::move(expected)), require_redirect_user_agent(require_ua) {
        payload.resize(bytes);
        // 非恒定内容同时验证前缀、偏移和3xx正文未混入，不能仅靠文件长度冒充正确。
        for (size_t i = 0; i < bytes; ++i) payload[i] = static_cast<char>('a' + i % 23);
        listener = ::socket(AF_INET, SOCK_STREAM, 0); assert(listener >= 0);
        sockaddr_in local{}; local.sin_family = AF_INET;
        assert(::inet_pton(AF_INET, host.c_str(), &local.sin_addr) == 1);
        assert(::bind(listener, reinterpret_cast<sockaddr*>(&local), sizeof(local)) == 0);
        socklen_t length = sizeof(local);
        assert(::getsockname(listener, reinterpret_cast<sockaddr*>(&local), &length) == 0);
        port = ntohs(local.sin_port); assert(::listen(listener, 8) == 0);
        worker = std::thread([this] { serve(); });
    }

    ~HttpFixture() {
        stopping.store(true);
        if (worker.joinable()) worker.join();
        if (listener >= 0) ::close(listener);
    }

    std::string url() const { return "http://" + host + ":" + std::to_string(port) + "/start"; }

private:
    /** 完整发送尽力而为；客户取消/故障会中断发送，测试服务器不因SIGPIPE终止进程。 */
    static void sendBytes(int client, const char* data, size_t bytes) {
        size_t sent = 0;
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
        while (sent < bytes && std::chrono::steady_clock::now() < deadline) {
            const ssize_t n = ::send(client, data + sent, bytes - sent, MSG_NOSIGNAL);
            if (n <= 0) break;
            sent += static_cast<size_t>(n);
        }
    }

    /** 只解释夹具需要的 Range 起点；生产区间校验仍由真正的下载器执行。 */
    static int64_t rangeOffset(const std::string& request, bool& ranged) {
        const auto begin = request.find("Range: bytes=");
        ranged = begin != std::string::npos;
        return ranged ? std::stoll(request.substr(begin + 13)) : 0;
    }

    void serve() {
        while (!stopping.load()) {
            pollfd ready{listener, POLLIN, 0};
            if (::poll(&ready, 1, 100) <= 0) continue;
            const int client = ::accept(listener, nullptr, nullptr);
            if (client < 0) continue;
            timeval socket_timeout{1, 0};
            ::setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &socket_timeout, sizeof(socket_timeout));
            ::setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &socket_timeout, sizeof(socket_timeout));
            std::string request;
            char buffer[2048];
            const auto request_deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
            while (!stopping.load() && std::chrono::steady_clock::now() < request_deadline &&
                   request.find("\r\n\r\n") == std::string::npos && request.size() < 16384) {
                const ssize_t n = ::recv(client, buffer, sizeof(buffer), 0);
                if (n <= 0) break;
                request.append(buffer, static_cast<size_t>(n));
            }
            bool ranged = false;
            const int64_t offset = rangeOffset(request, ranged);
            last_offset.store(offset);
            // 这轮重连应明确指定已知对象末端，且跳到正文地址时不能退回开放区间。
            if (request.find("Range: bytes=908012-2005575\r\n") != std::string::npos)
                ++exact_suffix_requests;
            const bool target = request.find(" " + expected_target + " ") != std::string::npos;
            const bool head = request.compare(0, 5, "HEAD ") == 0;
            if (head) ++head_requests;
            const int request_number = target ? ++target_requests : ++origin_requests;
            if (mode == Mode::ServerError || mode == Mode::Missing) {
                const std::string status = mode == Mode::Missing ? "404 Not Found" : "500 Server Error";
                const std::string header = "HTTP/1.1 " + status + "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                sendBytes(client, header.data(), header.size());
            } else if (target && require_redirect_user_agent &&
                request.find("\r\nUser-Agent: amcl/0.1 (OHOS; libcurl/" LIBCURL_VERSION ")\r\n") == std::string::npos) {
                const std::string denied = "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                sendBytes(client, denied.data(), denied.size());
            } else if (mode == Mode::Cooldown && request_number == 1) {
                const std::string header = "HTTP/1.1 503 Service Unavailable\r\nRetry-After: 6\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                sendBytes(client, header.data(), header.size());
            } else if (!target && (mode == Mode::Redirect || mode == Mode::StalledArchive ||
                        ((mode == Mode::ResumedRedirect || mode == Mode::IgnoreResumedRange) && request_number > 1))) {
                // 第一跳的 Retry-After/Content-Range 不得污染最终200/206响应。
                const std::string body = "redirect body is not artifact bytes";
                const std::string next = redirect_target.empty() ? "/target" : redirect_target;
                const std::string header = "HTTP/1.1 302 Found\r\nLocation: " + next + "\r\nRetry-After: 999\r\nContent-Length: " +
                    std::to_string(body.size()) + "\r\nConnection: close\r\n\r\n";
                sendBytes(client, header.data(), header.size());
                if (!head) sendBytes(client, body.data(), body.size());
            } else {
                assert(offset >= 0 && static_cast<size_t>(offset) < payload.size());
                const bool supports_range = ranged && !(target && mode == Mode::IgnoreResumedRange);
                const size_t response_offset = supports_range ? static_cast<size_t>(offset) : 0;
                const size_t remaining = payload.size() - response_offset;
                std::string header = supports_range ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n";
                header += "Content-Length: " + std::to_string(remaining) + "\r\n";
                if (supports_range) header += "Content-Range: bytes " + std::to_string(offset) + "-" +
                    std::to_string(payload.size() - 1) + "/" + std::to_string(payload.size()) + "\r\n";
                header += "Connection: close\r\n\r\n";
                sendBytes(client, header.data(), header.size());
                size_t bytes = remaining;
                if ((mode == Mode::ResumedRedirect || mode == Mode::IgnoreResumedRange) &&
                    !target && request_number == 1) bytes /= 2;
                if (target) target_offset.store(offset);
                if (!head && request_number == 1 && (mode == Mode::StalledSuffix ||
                    mode == Mode::ProgressingSuffix || mode == Mode::StalledArchive)) {
                    // 两次平板实测断点分别在内容文件的后半段和单包体的前半段。
                    // 模拟镜像跳转至正文站点，保持 TCP 存活。慢速对照组每两秒继续交付一块。
                    const size_t prefix = mode == Mode::StalledArchive ? 908012 : 1374357;
                    assert(bytes > prefix);
                    sendBytes(client, payload.data(), prefix);
                    if (mode != Mode::ProgressingSuffix) {
                        pollfd peer{client, POLLIN, 0};
                        ::poll(&peer, 1, 12500);
                    } else {
                        for (size_t from = prefix; from < bytes && !stopping.load(); ) {
                            std::this_thread::sleep_for(std::chrono::seconds(2));
                            const size_t part = std::min<size_t>(160000, bytes - from);
                            sendBytes(client, payload.data() + from, part);
                            from += part;
                        }
                    }
                } else if (!head) sendBytes(client, payload.data() + response_offset, bytes);
            }
            ::shutdown(client, SHUT_RDWR); ::close(client);
        }
    }
};

/** 终态与真实执行收敛一起等待；任何超时直接失败，不把等待超时当已释放。 */
inline void waitSettled(download::DownloadEngine& engine, const download::LoaderDownloadPtr& task) {
    for (int i = 0; i < 2000; ++i) {
        const auto state = task->state();
        if (state != download::LoadState::Loading && state != download::LoadState::Waiting &&
            task->isExecutionSettled() && engine.isTaskExecutionSettled(task->taskId())) return;
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    assert(false && "transport fixture failed to settle");
}

/** 同一个真实故障分别通过文件大小进入CURLM和worker，不手工调用私有完成函数。 */
inline void resumedRedirect(download::DownloadEngine& engine, const std::filesystem::path& root, size_t size) {
    const bool small = size < 1024 * 1024;
    HttpFixture server(size, HttpFixture::Mode::ResumedRedirect, small ? "127.0.0.41" : "127.0.0.42");
    download::NetFile::Config file;
    file.local_path = (root / (small ? "policy-redirect-multi" : "policy-redirect-worker")).string();
    file.allowed_root = root.string(); file.urls = {server.url()}; file.max_connections = 1;
    file.check.expected_size = size;
    download::Sha1 hash; hash.update(server.payload.data(), server.payload.size());
    file.check.expected_sha1 = hash.finalizeHex();
    download::LoaderDownload::Config config; config.name = "real resumed redirect"; config.files.push_back(file);
    auto task = engine.createTask(config); assert(engine.startTask(task->taskId())); waitSettled(engine, task);
    assert(task->state() == download::LoadState::Finished);
    assert(server.head_requests == 0 && server.origin_requests == 2 && server.target_requests == 1);
    assert(server.target_offset == static_cast<int64_t>(size / 2));
    std::ifstream input(file.local_path, std::ios::binary);
    const std::string saved((std::istreambuf_iterator<char>(input)), std::istreambuf_iterator<char>());
    assert(saved == server.payload);
    assert(engine.purgeTask(task->taskId()));
    std::cout << "PASS real resumed relative redirect preserves prefix path=" << (small ? "multi" : "worker") << std::endl;
}

/** 只允许无进展且可准确续传的工件提早重连。持续写入的弱网不能按总耗时断开。 */
inline void stalledSuffix(download::DownloadEngine& engine, const std::filesystem::path& root, HttpFixture::Mode mode) {
    const bool archive = mode == HttpFixture::Mode::StalledArchive;
    const bool progressing = mode == HttpFixture::Mode::ProgressingSuffix;
    const size_t bytes = archive ? 2005576 : 2023375;
    HttpFixture server(bytes, mode, archive ? "127.0.0.93" : progressing ? "127.0.0.92" : "127.0.0.91");
    download::NetFile::Config file;
    file.local_path = (root / (archive ? "archive-resume" : progressing ? "tail-progress" : "tail-resume")).string();
    file.allowed_root = root.string(); file.urls = {server.url()}; file.max_connections = 1;
    file.check.expected_size = bytes;
    download::Sha1 sha; sha.update(server.payload.data(), bytes); file.check.expected_sha1 = sha.finalizeHex();
    download::LoaderDownload::Config config; config.name = "verified suffix"; config.files.push_back(file);
    const auto start = std::chrono::steady_clock::now();
    auto task = engine.createTask(config); assert(engine.startTask(task->taskId())); waitSettled(engine, task);
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - start).count();
    std::cout << "suffix scenario progressing=" << progressing << " GETs=" << server.origin_requests
              << " offset=" << server.last_offset << " ms=" << elapsed << std::endl;
    assert(task->state() == download::LoadState::Finished && server.head_requests == 0);
    if (archive) {
        std::cout << "archive redirect target GETs=" << server.target_requests
                  << " bounded=" << server.exact_suffix_requests << std::endl;
        assert(server.origin_requests == 2 && server.target_requests == 2 && server.exact_suffix_requests == 2);
        assert(server.last_offset == 908012 && server.target_offset == 908012 && elapsed < 11000);
    } else if (progressing) assert(server.origin_requests == 1 && elapsed >= 9000);
    else assert(server.origin_requests == 2 && server.last_offset == 1374357 && elapsed < 11000);
    std::ifstream input(file.local_path, std::ios::binary);
    assert(std::string(std::istreambuf_iterator<char>(input), {}) == server.payload);
    assert(engine.purgeTask(task->taskId()));
    std::cout << "PASS verified partial file reconnects only without progress" << std::endl;
}

/** 真实执行器覆盖顺序选择、已知缺失不重试及全部瞬时失败时仅再遍历一次。 */
inline void orderedSources(download::DownloadEngine& engine, const std::filesystem::path& root, size_t size,
                           HttpFixture::Mode second_mode, int host_number) {
    HttpFixture first(size, HttpFixture::Mode::ServerError, "127.0.0." + std::to_string(host_number));
    HttpFixture second(size, second_mode, "127.0.0." + std::to_string(host_number + 1));
    download::NetFile::Config file;
    file.local_path = (root / ("ordered-version-" + std::to_string(host_number))).string();
    file.allowed_root = root.string(); file.urls = {first.url(), second.url()};
    file.ordered_version_download = true; file.max_connections = 1;
    file.check.expected_size = size;
    download::Sha1 hash; hash.update(first.payload.data(), first.payload.size());
    file.check.expected_sha1 = hash.finalizeHex();
    download::LoaderDownload::Config config; config.name = "ordered version sources"; config.files.push_back(file);
    auto task = engine.createTask(config); assert(engine.startTask(task->taskId())); waitSettled(engine, task);
    const bool complete = second_mode == HttpFixture::Mode::Complete;
    assert(task->state() == (complete ? download::LoadState::Finished : download::LoadState::Failed));
    assert(first.origin_requests == (complete ? 1 : 2));
    assert(second.origin_requests == (second_mode == HttpFixture::Mode::ServerError ? 2 : 1));
    if (complete) assert(readFixtureFile(file.local_path) == second.payload);
    else assert(!std::filesystem::exists(file.local_path));
    assert(engine.purgeTask(task->taskId()));
    std::cout << "PASS ordered version source traversal bytes=" << size
              << " requests=" << first.origin_requests << ',' << second.origin_requests << std::endl;
}

/** CDN 忽略非零 Range 时，验证旧前缀被放弃、下一跳仍带 UA 并安全重下完整工件。 */
inline void orderedIgnoredRange(download::DownloadEngine& engine, const std::filesystem::path& root, size_t bytes) {
    const bool small = bytes < 1024 * 1024;
    HttpFixture server(bytes, HttpFixture::Mode::IgnoreResumedRange,
                       small ? "127.0.0.79" : "127.0.0.78", {}, "/target", true);
    download::NetFile::Config file;
    file.local_path = (root / (small ? "ordered-ignore-range-multi" : "ordered-ignore-range-worker")).string();
    file.allowed_root = root.string();
    file.urls = {server.url()}; file.ordered_version_download = true; file.max_connections = 1;
    file.check.expected_size = bytes;
    download::Sha1 hash; hash.update(server.payload.data(), server.payload.size());
    file.check.expected_sha1 = hash.finalizeHex();
    download::LoaderDownload::Config config; config.name = "ordered version ignored Range"; config.files.push_back(file);
    auto task = engine.createTask(config); assert(engine.startTask(task->taskId())); waitSettled(engine, task);
    if (task->state() != download::LoadState::Finished || server.origin_requests != 3 || server.target_requests != 2) {
        auto error = task->error();
        std::cerr << "ordered ignored Range state=" << static_cast<int>(task->state())
                  << " origin=" << server.origin_requests << " target=" << server.target_requests
                  << " last_offset=" << server.target_offset << " error="
                  << (error ? error->toString() : "none") << std::endl;
    }
    assert(task->state() == download::LoadState::Finished && server.origin_requests == 3 && server.target_requests == 2);
    assert(server.target_offset == 0 && readFixtureFile(file.local_path) == server.payload);
    assert(engine.purgeTask(task->taskId()));
    std::cout << "PASS ordered version redirected 200 restarts ignored resumed Range from zero bytes=" << bytes << std::endl;
}

/** 6s冷却长于小文件5s stall阈值；第二请求必须重新起钟，恰好两次GET完成。 */
inline void cooldownStartsFreshAttempt(download::DownloadEngine& engine, const std::filesystem::path& root) {
    HttpFixture server(4096, HttpFixture::Mode::Cooldown, "127.0.0.43");
    download::NetFile::Config file;
    file.local_path = (root / "policy-cooldown-multi").string(); file.allowed_root = root.string();
    file.urls = {server.url()}; file.max_connections = 1; file.check.expected_size = server.payload.size();
    download::LoaderDownload::Config config; config.name = "fresh HTTP attempt after cooldown"; config.files.push_back(file);
    const auto start = std::chrono::steady_clock::now();
    auto task = engine.createTask(config); assert(engine.startTask(task->taskId())); waitSettled(engine, task);
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - start).count();
    assert(task->state() == download::LoadState::Finished && server.origin_requests == 2);
    assert(elapsed >= 6000 && server.head_requests == 0);
    assert(engine.purgeTask(task->taskId()));
    std::cout << "PASS cooldown excluded from next HTTP stall clock elapsed=" << elapsed << "ms" << std::endl;
}

/** 用生产账本证明120s服务端等待不被45s本地cap截短，极大值也不溢出成可重试。 */
inline void serverDeadline(download::DownloadEngine& engine) {
    const int64_t before = download::netThreadSteadyNowMs();
    const int64_t until = engine.noteHostRateLimit("policy-server-deadline.invalid", 120000);
    assert(until >= before + 120000);
    uint64_t token = 0;
    assert(!engine.tryAcquireHostSlot("policy-server-deadline.invalid", &token));
    assert(download::parseTransportRetryAfter("120") == 120000);
    const auto huge = download::parseTransportRetryAfter("999999999999999999999999999999");
    assert(huge == std::numeric_limits<int64_t>::max());
    assert(download::transportDeadlineAfter(before, huge) == std::numeric_limits<int64_t>::max());
    assert(!download::slowerThanTransportPeers(7000, 16 * 7000, 16));
    assert(!download::slowerThanTransportPeers(7000, 7000, 1));
    assert(download::slowerThanTransportPeers(7000, 7000 + 3 * 500000, 4));
    std::cout << "PASS server Retry-After is an uncapped not-before" << std::endl;
}

/** metadata真实HTTP夹具，覆盖条件请求、跨origin重定向、限长及服务器冷却。 */
class MetadataFixture {
public:
    std::string host;
    std::string redirect_target;
    int listener = -1, port = 0;
    std::atomic<bool> stopping{false}, credential_received{false};
    std::atomic<int> requests{0};
    std::thread worker;

    explicit MetadataFixture(std::string address, std::string target = {})
        : host(std::move(address)), redirect_target(std::move(target)) {
        listener = ::socket(AF_INET, SOCK_STREAM, 0); assert(listener >= 0);
        sockaddr_in local{}; local.sin_family = AF_INET;
        assert(::inet_pton(AF_INET, host.c_str(), &local.sin_addr) == 1);
        assert(::bind(listener, reinterpret_cast<sockaddr*>(&local), sizeof(local)) == 0);
        socklen_t length = sizeof(local);
        assert(::getsockname(listener, reinterpret_cast<sockaddr*>(&local), &length) == 0);
        port = ntohs(local.sin_port); assert(::listen(listener, 8) == 0);
        worker = std::thread([this] {
            while (!stopping.load()) {
                pollfd ready{listener, POLLIN, 0}; if (::poll(&ready, 1, 100) <= 0) continue;
                const int client = ::accept(listener, nullptr, nullptr); if (client < 0) continue;
                timeval socket_timeout{1, 0};
                ::setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &socket_timeout, sizeof(socket_timeout));
                ::setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &socket_timeout, sizeof(socket_timeout));
                std::string request; char buffer[2048];
                const auto request_deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
                while (!stopping.load() && std::chrono::steady_clock::now() < request_deadline &&
                       request.find("\r\n\r\n") == std::string::npos && request.size() < 16384) {
                    const ssize_t n = ::recv(client, buffer, sizeof(buffer), 0); if (n <= 0) break;
                    request.append(buffer, static_cast<size_t>(n));
                }
                ++requests;
                if (request.find("Authorization:") != std::string::npos || request.find("Cookie:") != std::string::npos)
                    credential_received = true;
                int status = 200;
                std::string extra = "ETag: metadata-v1\r\n";
                std::string body = "metadata-ok";
                if (!redirect_target.empty()) {
                    status = 302; extra = "Location: " + redirect_target + "\r\nETag: wrong-hop\r\n";
                    body.assign(256, 'r'); // 大于最终16B额度的3xx体必须被丢弃。
                } else if (request.find(" /rate ") != std::string::npos) {
                    status = 503; extra += "Retry-After: 120\r\n"; body.clear();
                } else if (request.find(" /large ") != std::string::npos) body.assign(128, 'l');
                else if (request.find("If-None-Match: metadata-v1") != std::string::npos) { status = 304; body.clear(); }
                const std::string header = "HTTP/1.1 " + std::to_string(status) + " Fixture\r\n" + extra +
                    "Content-Length: " + std::to_string(body.size()) + "\r\nConnection: close\r\n\r\n";
                const std::string response = header + body;
                size_t sent = 0;
                const auto send_deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
                while (!stopping.load() && std::chrono::steady_clock::now() < send_deadline && sent < response.size()) {
                    const ssize_t n = ::send(client, response.data() + sent, response.size() - sent, MSG_NOSIGNAL);
                    if (n <= 0) break; sent += static_cast<size_t>(n);
                }
                ::shutdown(client, SHUT_RDWR); ::close(client);
            }
        });
    }

    ~MetadataFixture() { stopping = true; if (worker.joinable()) worker.join(); ::close(listener); }
    std::string url(const char* path = "/ok") const { return "http://" + host + ":" + std::to_string(port) + path; }
};

/** 两个公开metadata入口真实经过同一执行，保留304、限长、最终headers和凭据隔离。 */
inline void metadataAdmission(download::DownloadEngine& engine) {
    MetadataFixture target("127.0.0.45");
    MetadataFixture origin("127.0.0.44", target.url());
    download::FetchResponse response;
    assert(engine.fetchToBufferEx(origin.url(), {}, 5,
        {{"If-None-Match", "metadata-v1"}, {"Authorization", "Bearer fixture-not-a-real-credential"}},
        16, response) == 0);
    assert(response.status_code == 304 && response.body.empty());
    assert(response.headers.at("etag") == "metadata-v1");
    assert(origin.credential_received && !target.credential_received);
    std::string body, kind, message;
    assert(engine.fetchToBuffer(origin.url(), {}, 5, body, kind, message) == 0 && body == "metadata-ok");
    assert(engine.fetchToBufferEx(target.url("/large"), {}, 5, {}, 16, response) != 0);
    assert(response.err_kind == "ResponseTooLarge" && response.body.empty());
    MetadataFixture limited("127.0.0.46");
    assert(engine.fetchToBufferEx(limited.url("/rate"), {}, 5, {}, 16, response) != 0);
    assert(response.status_code == 503 && response.headers.at("retry-after") == "120");
    const int before = limited.requests.load();
    assert(engine.fetchToBufferEx(limited.url(), {}, 1, {}, 16, response) != 0);
    assert(response.err_kind == "RetryAfter" && limited.requests == before);
    MetadataFixture saturated("127.0.0.47");
    uint64_t occupied[64] = {};
    for (auto& token : occupied) assert(engine.tryAcquireHostSlot(saturated.host, &token));
    assert(engine.fetchToBufferEx(saturated.url(), {}, 1, {}, 16, response) != 0);
    assert(response.err_kind == "Timeout" && saturated.requests == 0);
    for (auto token : occupied) engine.releaseHostSlot(saturated.host, false, token);
    assert(engine.fetchToBufferEx(saturated.url(), {}, 5, {}, 16, response) == 0 && saturated.requests == 1);
    std::cout << "PASS real metadata GET hop admission, 304, bounds, credentials and Retry-After" << std::endl;
}

/** 首次HTTP前已有一小时冷却，不能因retry时钟尚未建立而睡一小时或提前打请求。 */
inline void initialCooldownIsBounded(download::DownloadEngine& engine, const std::filesystem::path& root) {
    for (bool small : {true, false}) {
        HttpFixture server(small ? 4096 : 2 * 1024 * 1024, HttpFixture::Mode::Cooldown,
                           small ? "127.0.0.48" : "127.0.0.49");
        engine.noteHostRateLimit(server.host, 60 * 60 * 1000LL);
        download::NetFile::Config file;
        file.local_path = (root / (small ? "policy-initial-cooldown-multi" : "policy-initial-cooldown-worker")).string();
        file.allowed_root = root.string(); file.urls = {server.url()}; file.max_connections = 1;
        file.check.expected_size = server.payload.size();
        download::LoaderDownload::Config cfg; cfg.name = "bounded initial host cooldown"; cfg.files.push_back(file);
        auto task = engine.createTask(cfg); assert(engine.startTask(task->taskId())); waitSettled(engine, task);
        assert(task->state() == download::LoadState::Failed && server.origin_requests == 0 && server.head_requests == 0);
        assert(engine.purgeTask(task->taskId()));
    }
    std::cout << "PASS initial cooldown beyond admission budget performs zero HTTP on both paths" << std::endl;
}

/** A已写前缀后302至冷却X，健康备源B必须马上接续；两执行器都不得钉住X。 */
inline void deferredRedirectSelectsFallback(download::DownloadEngine& engine, const std::filesystem::path& root) {
    for (bool small : {true, false}) {
        const size_t size = small ? 4096 : 2 * 1024 * 1024;
        HttpFixture blocked(size, HttpFixture::Mode::Complete, small ? "127.0.0.52" : "127.0.0.55");
        HttpFixture alternate(size, HttpFixture::Mode::Complete, small ? "127.0.0.53" : "127.0.0.56");
        HttpFixture origin(size, HttpFixture::Mode::ResumedRedirect, small ? "127.0.0.51" : "127.0.0.54", blocked.url());
        engine.noteHostRateLimit(blocked.host, 120000);
        download::NetFile::Config file;
        file.local_path = (root / (small ? "policy-deferred-redirect-multi" : "policy-deferred-redirect-worker")).string();
        file.allowed_root = root.string(); file.urls = {origin.url(), alternate.url()}; file.max_connections = 1;
        file.check.expected_size = size;
        download::Sha1 hash; hash.update(origin.payload.data(), origin.payload.size()); file.check.expected_sha1 = hash.finalizeHex();
        download::LoaderDownload::Config cfg; cfg.name = "redirect admission yields to healthy fallback"; cfg.files.push_back(file);
        auto task = engine.createTask(cfg);
        // A带既有快样本，使第一次断流后仍优先A，保证真实经过A第二次GET与302。
        // B全程合法且可用；只在X实际准入被拒后，调度才应让它接管原有效前缀。
        task->files()[0]->sources()[0]->recordSample(0, 1000000000.0);
        const auto start = std::chrono::steady_clock::now();
        assert(engine.startTask(task->taskId())); waitSettled(engine, task);
        const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - start).count();
        assert(task->state() == download::LoadState::Finished && elapsed < 10000);
        assert(origin.origin_requests == 2 && blocked.origin_requests == 0 && alternate.origin_requests == 1);
        assert(alternate.last_offset == static_cast<int64_t>(size / 2));
        std::ifstream input(file.local_path, std::ios::binary);
        const std::string saved((std::istreambuf_iterator<char>(input)), std::istreambuf_iterator<char>());
        assert(saved == origin.payload && engine.purgeTask(task->taskId()));
    }
    std::cout << "PASS deferred redirect reselects healthy fallback with exact prefix on both paths" << std::endl;
}

/**
 * 唯一origin已解析302，但目标CDN暂时没有名额：等待不能丢hop并反复重取origin。
 * 使用生产共享准入的真实64份名额和回环HTTP，不模拟调度函数；4秒后归还名额，
 * 旧实现会先把30次请求耗在origin，新实现应各请求origin/目标一次并写出准确完整内容。
 */
inline void temporaryRedirectCapacityPreservesHop(download::DownloadEngine& engine,
    const std::filesystem::path& root) {
    for (bool small : {true, false}) {
        const size_t size = small ? 4096 : 2 * 1024 * 1024;
        HttpFixture target(size, HttpFixture::Mode::Complete, small ? "127.0.0.58" : "127.0.0.60");
        HttpFixture origin(size, HttpFixture::Mode::Redirect, small ? "127.0.0.59" : "127.0.0.61", target.url());
        uint64_t occupied[64] = {};
        for (auto& token : occupied) assert(engine.tryAcquireHostSlot(target.host, &token));
        download::NetFile::Config file;
        file.local_path = (root / (small ? "policy-redirect-capacity-multi" : "policy-redirect-capacity-worker")).string();
        file.allowed_root = root.string(); file.urls = {origin.url()}; file.max_connections = 1;
        file.check.expected_size = size;
        download::Sha1 sha; sha.update(origin.payload.data(), origin.payload.size()); file.check.expected_sha1 = sha.finalizeHex();
        download::LoaderDownload::Config cfg; cfg.name = "redirect waits for real host capacity"; cfg.files.push_back(file);
        auto task = engine.createTask(cfg);
        std::thread release([&] {
            std::this_thread::sleep_for(std::chrono::seconds(4));
            for (auto token : occupied) engine.releaseHostSlot(target.host, false, token);
        });
        assert(engine.startTask(task->taskId())); waitSettled(engine, task); release.join();
        std::cout << "RESULT redirect-capacity " << (small ? "multi" : "worker")
            << " finished=" << (task->state() == download::LoadState::Finished)
            << " origin=" << origin.origin_requests << " target=" << target.origin_requests << std::endl;
        assert(task->state() == download::LoadState::Finished);
        assert(origin.origin_requests == 1 && target.origin_requests == 1);
        std::ifstream input(file.local_path, std::ios::binary);
        const std::string saved((std::istreambuf_iterator<char>(input)), std::istreambuf_iterator<char>());
        assert(saved == origin.payload && engine.purgeTask(task->taskId()));
    }
    std::cout << "PASS temporary redirect capacity preserves one resolved hop on multi and worker" << std::endl;
}

/** 已解析hop等待名额时取消仍需迅速收敛，不能因worker保留调用栈而卡住退出/文件所有权。 */
inline void cancelPendingRedirectCapacity(download::DownloadEngine& engine,
    const std::filesystem::path& root) {
    for (bool small : {true, false}) {
        HttpFixture target(small ? 4096 : 2 * 1024 * 1024, HttpFixture::Mode::Complete,
            small ? "127.0.0.62" : "127.0.0.64");
        HttpFixture origin(target.payload.size(), HttpFixture::Mode::Redirect,
            small ? "127.0.0.63" : "127.0.0.65", target.url());
        uint64_t occupied[64] = {};
        for (auto& token : occupied) assert(engine.tryAcquireHostSlot(target.host, &token));
        download::NetFile::Config file;
        file.local_path = (root / (small ? "policy-redirect-cancel-multi" : "policy-redirect-cancel-worker")).string();
        file.allowed_root = root.string(); file.urls = {origin.url()}; file.max_connections = 1;
        file.check.expected_size = target.payload.size();
        download::LoaderDownload::Config cfg; cfg.name = "cancel resolved hop waiting for capacity"; cfg.files.push_back(file);
        auto task = engine.createTask(cfg); assert(engine.startTask(task->taskId()));
        for (int i = 0; i < 400 && origin.origin_requests == 0; ++i)
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        assert(origin.origin_requests == 1 && target.origin_requests == 0);
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
        const auto start = std::chrono::steady_clock::now();
        assert(engine.cancelTask(task->taskId())); waitSettled(engine, task);
        const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - start).count();
        assert(task->state() == download::LoadState::Aborted && elapsed < 1500);
        assert(origin.origin_requests == 1 && target.origin_requests == 0);
        for (auto token : occupied) engine.releaseHostSlot(target.host, false, token);
        assert(engine.purgeTask(task->taskId()));
    }
    std::cout << "PASS cancellation while waiting on resolved redirect settles both executors without origin replay" << std::endl;
}

/**
 * 生产入口 acquireCurlUse 后的urls.reserve真实抛bad_alloc，两入口都必须被RAII归还。
 * 原Native main随后有带限时断言的真实shutdown；若计数泄漏，该既有收尾反例将失败。
 * 所有参数先构造，TLS钩子后直接调用，不让测试日志/实参构造抢先消费故障。
 */
inline void metadataExceptionReleasesUse(download::DownloadEngine& engine) {
    const std::string url = "http://127.0.0.57:1/unused";
    const std::vector<std::string> mirrors;
    const std::map<std::string, std::string> headers;
    std::string body, kind, message;
    download::FetchResponse response;
    bool plain_threw = false, extended_threw = false;
    amclNativeTestFailNextAllocation();
    try { engine.fetchToBuffer(url, mirrors, 1, body, kind, message); }
    catch (const std::bad_alloc&) { plain_threw = true; }
    amclNativeTestFailNextAllocation();
    try { engine.fetchToBufferEx(url, mirrors, 1, headers, 16, response); }
    catch (const std::bad_alloc&) { extended_threw = true; }
    assert(plain_threw && extended_threw);
    std::cout << "PASS both metadata entry allocation exceptions unwind curl-use receipt before final bounded shutdown" << std::endl;
}

/**
 * 真实生产熔断TTL过后反复纯查询不能消费探针。取消/未发请求归还后仍需新探针，
 * 只有显式成功归还后才闭路。等待生产最短15s TTL，不为测试修改下载器时间源。
 */
inline void halfOpenObservation(download::DownloadEngine& engine) {
    const std::string host = "policy-half-open.invalid";
    uint64_t old_inflight = 0;
    assert(engine.tryAcquireHostSlot(host, &old_inflight) && old_inflight != 0);
    engine.addBadHost(host); engine.addBadHost(host); engine.addBadHost(host);
    const int64_t ready = engine.badHostReadyAtMs(host);
    assert(ready > download::netThreadSteadyNowMs());
    const int64_t remaining = ready - download::netThreadSteadyNowMs();
    std::this_thread::sleep_for(std::chrono::milliseconds(std::max<int64_t>(0, remaining) + 5));
    for (int i = 0; i < 8; ++i) assert(!engine.isBadHost(host));
    uint64_t first = 0, other = 0;
    assert(engine.tryAcquireHostSlot(host, &first) && first != 0);
    // 旧A在B探针期间到达的有效正文/EOF不得清掉新故障代次，也不得释放B名额。
    engine.markHostHealthy(host, old_inflight);
    engine.markHostHealthy(host, old_inflight);
    engine.releaseHostSlot(host, true, old_inflight);
    engine.releaseHostSlot(host, false, old_inflight);
    assert(engine.isBadHost(host) && !engine.tryAcquireHostSlot(host, &other));
    engine.releaseHostSlot(host, false, first);
    uint64_t second = 0;
    assert(engine.tryAcquireHostSlot(host, &second) && second != 0 && second != first);
    engine.releaseHostSlot(host, true, second);
    uint64_t closed = 99;
    assert(engine.tryAcquireHostSlot(host, &closed) && closed != 0);
    engine.releaseHostSlot(host, true, closed);
    uint64_t occupied[64] = {};
    for (auto& receipt : occupied) assert(engine.tryAcquireHostSlot(host, &receipt));
    engine.releaseHostSlot("wrong-host.invalid", false, occupied[0]);
    engine.releaseHostSlot(host, false, old_inflight); // 旧收据再次归还不能空出第65份额度
    uint64_t overflow = 0; assert(!engine.tryAcquireHostSlot(host, &overflow));
    for (auto receipt : occupied) engine.releaseHostSlot(host, false, receipt);
    std::cout << "PASS read-only half-open observation and explicit request settlement" << std::endl;
}

} // namespace transport_policy_cases

/** native.cpp 只需显式调用一次；所有场景复用它已启动的唯一 Engine。 */
inline void runTransportPolicyCases(download::DownloadEngine& engine, const std::filesystem::path& root) {
    transport_policy_cases::stalledSuffix(engine, root, transport_policy_cases::HttpFixture::Mode::StalledArchive);
    transport_policy_cases::stalledSuffix(engine, root, transport_policy_cases::HttpFixture::Mode::StalledSuffix);
    transport_policy_cases::stalledSuffix(engine, root, transport_policy_cases::HttpFixture::Mode::ProgressingSuffix);
    transport_policy_cases::temporaryRedirectCapacityPreservesHop(engine, root);
    transport_policy_cases::cancelPendingRedirectCapacity(engine, root);
    transport_policy_cases::serverDeadline(engine);
    transport_policy_cases::resumedRedirect(engine, root, 4096);
    transport_policy_cases::resumedRedirect(engine, root, 2 * 1024 * 1024);
    using Mode = transport_policy_cases::HttpFixture::Mode;
    transport_policy_cases::orderedSources(engine, root, 4096, Mode::Complete, 70);
    transport_policy_cases::orderedSources(engine, root, 1988880, Mode::Complete, 72);
    transport_policy_cases::orderedSources(engine, root, 4096, Mode::ServerError, 74);
    transport_policy_cases::orderedSources(engine, root, 1988880, Mode::Missing, 76);
    transport_policy_cases::orderedIgnoredRange(engine, root, 4096);
    transport_policy_cases::orderedIgnoredRange(engine, root, 1551593);
    transport_policy_cases::cooldownStartsFreshAttempt(engine, root);
    transport_policy_cases::metadataAdmission(engine);
    transport_policy_cases::initialCooldownIsBounded(engine, root);
    transport_policy_cases::deferredRedirectSelectsFallback(engine, root);
    transport_policy_cases::halfOpenObservation(engine);
    transport_policy_cases::metadataExceptionReleasesUse(engine);
}
