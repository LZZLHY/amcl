/**
 * loader_download.cpp — 任务级封装
 */
#include "loader_download.h"
#include "download_execution_context.h"
#include "engine.h"

#include <hilog/log.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <unordered_set>

#include "../utils/amcl_log.h"

#undef LOG_TAG
#define LOG_TAG "DL_TASK"

namespace download {

namespace {

/** 获取 basename（最后一个 / 或 \ 之后的部分） */
std::string basenameOf(const std::string& path) {
    if (path.empty()) return {};
    auto pos = path.find_last_of("/\\");
    if (pos == std::string::npos) return path;
    return path.substr(pos + 1);
}

/** 当前 steady_clock 时间戳（毫秒） */
int64_t nowMs() {
    using namespace std::chrono;
    return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

bool isTerminalFileState(NetState state) {
    return state == NetState::Finished || state == NetState::Failed || state == NetState::Aborted;
}

} // namespace

LoaderDownload::LoaderDownload(Config cfg, bool deferred)
    : cfg_(std::move(cfg)), file_count_(cfg_.objects.count ? cfg_.objects.count : cfg_.files.size()),
      object_batch_(cfg_.objects.count != 0) {
    if (!deferred) buildFiles_();
}

void LoaderDownload::buildFiles_() {
    // 成千个 URL、路径和摘要的唯一副本移入 NetFile。未成功建完时不发布，调用者负责拒绝。
    std::vector<NetFilePtr> built;
    built.reserve(file_count_);
    if (!cfg_.object_entries.empty()) built.resize(file_count_);
    for (auto& fc : cfg_.files) {
        if (isAbortRequested()) return;
        fc.task_id = cfg_.task_id;
        auto f = std::make_shared<NetFile>(std::move(fc));
        f->setOwner(this, built.size());
        built.push_back(std::move(f));
    }
    std::vector<NetFile::Config>().swap(cfg_.files);
    files_.swap(built);
    {
        std::lock_guard<std::mutex> lk(completion_mu_);
        failed_indices_.reserve(file_count_);
        resetAccountingLocked_();
    }
    prepared_.store(true, std::memory_order_release);
}

LoaderDownload::~LoaderDownload() = default;

DownloadExceptionPtr LoaderDownload::error() const {
    std::lock_guard<std::mutex> lk(mu_);
    return error_;
}

void LoaderDownload::setError(DownloadExceptionPtr ex) {
    std::lock_guard<std::mutex> lk(mu_);
    error_ = std::move(ex);
}

void LoaderDownload::onStart() {
    // 每个 start/retry 都发布新选择 epoch；startup 线程可据此只启动本轮文件。
    selection_epoch_.fetch_add(1, std::memory_order_acq_rel);

    // 此时可能仍在调用线程；总量由后台快照计算，不在这里重扫文件。
    started_at_ms_.store(nowMs(), std::memory_order_release);
    finished_at_ms_.store(0, std::memory_order_release);
    consecutive_meta_failures_.store(0, std::memory_order_release);

    transitTo(LoadState::Loading);
    LoadState preserved_result = LoadState::Loading;
    {
        std::lock_guard<std::mutex> completion_lk(completion_mu_);
        // 取消可在最后一个文件已 Finished、Loader 聚合尚未完成时获胜；resume 保留
        // 全部成功文件后 startup 不会再收到 callback，须在这里按已归集结果同步收敛。
        // 同样检查失败/取消分类，不能把子集 retry 保留的失败文件一并洗成成功。
        if (prepared()) preserved_result = resultLocked_();
    }
    if (preserved_result != LoadState::Loading) transitTo(preserved_result);
}

void LoaderDownload::setOnStateChanged(StateChangedCb cb) {
    std::lock_guard<std::mutex> lk(mu_);
    on_state_changed_ = std::move(cb);
}

void LoaderDownload::setOnProgressChanged(ProgressChangedCb cb) {
    std::lock_guard<std::mutex> lk(mu_);
    on_progress_changed_ = std::move(cb);
}

void LoaderDownload::setOnExecutionSettled(ProgressChangedCb cb) {
    std::lock_guard<std::mutex> lk(mu_);
    on_execution_settled_ = std::move(cb);
}

void LoaderDownload::setOnComplete(CompleteCb cb) {
    std::lock_guard<std::mutex> lk(mu_);
    on_complete_ = std::move(cb);
}

void LoaderDownload::setOnTerminal(std::function<void(uint64_t)> cb) {
    std::lock_guard<std::mutex> lk(mu_);
    on_terminal_ = std::move(cb);
}

// 普通文件和紧凑对象共用路径所有权。空槽是尚未检查或本地命中的对象，不能视为传输完成。
const std::string& LoaderDownload::pathAt_(size_t index) const {
    return cfg_.object_entries.empty() ? files_[index]->localPath() : cfg_.object_entries[index].path;
}

size_t LoaderDownload::runtimeCount() const {
    if (!prepared()) return 0;
    size_t count = 0;
    for (size_t i = 0; i < file_count_; ++i) if (fileAt_(i)) ++count;
    return count;
}

std::vector<NetFilePtr> LoaderDownload::activeFiles() const {
    std::lock_guard<std::mutex> lk(completion_mu_);
    std::vector<NetFilePtr> active;
    active.reserve(active_files_.size());
    for (auto* f : active_files_) active.push_back(fileAt_(f->ownerIndex()));
    return active;
}

bool LoaderDownload::beginFile_(const NetFilePtr& file) {
    std::lock_guard<std::mutex> lk(completion_mu_);
    if (isAbortRequested() || state() != LoadState::Loading ||
        completed_files_.count(file.get()) || (selection_enabled_ && !selected_retry_paths_.count(file->localPath()))) return false;
    return active_files_.insert(file.get()).second;
}

// 预检由已登记的启动线程执行。只为缓存缺件分配传输状态，等待时不持有目录或文件描述符。
NetFilePtr LoaderDownload::prepareObject_(size_t index) {
    auto& item = cfg_.object_entries[index];
    // 选择集只在执行完全停止后更换。未选的空槽不能被预检命中、更不能发起 HTTP。
    if (item.local_size >= 0 || isAbortRequested() ||
        (selection_enabled_ && !selected_retry_paths_.count(item.path))) return nullptr;
    FileChecker check;
    check.expected_sha1 = item.path.substr(item.path.size() - 40);
    check.expected_size = item.expected_size;
    const auto& batch = cfg_.objects;
    const auto local = NetFile::verifiedLocalObject(batch.root, item.path, check);
    if (local >= 0) {
        accountCached_(index, local);
        return nullptr;
    }
    // 只在待传输量到达高水位时暂停准备，降到低水位再成批补充。每完成一件就唤醒三个
    // 校验线程会造成明显争用。已运行的 HTTP 仍由原有的连接/主机规则控制。
    {
        std::unique_lock<std::mutex> lk(completion_mu_);
        if (active_files_.size() >= kObjectHighWater) {
            ready_for_file_.wait(lk, [&] {
                return active_files_.size() <= kObjectLowWater || isAbortRequested() || state() != LoadState::Loading;
            });
        }
        if (isAbortRequested() || state() != LoadState::Loading) return nullptr;
    }
    NetFile::Config spec;
    spec.task_id = cfg_.task_id;
    spec.local_path = item.path;
    spec.allowed_root = batch.root;
    spec.check = std::move(check);
    spec.ordered_version_download = batch.ordered;
    for (const auto& base : batch.bases) spec.urls.push_back(base + item.path.substr(batch.root.size() + 1));
    auto file = std::make_shared<NetFile>(std::move(spec));
    file->setOwner(this, index);
    std::atomic_store(&files_[index], file);
    return file;
}

LoadState LoaderDownload::resultLocked_() const {
    if (settledCountLocked_() != file_count_) return LoadState::Loading;
    if (isAbortRequested() || skipped_objects_ || files_aborted_count_.load() > 0) return LoadState::Aborted;
    return files_failed_count_.load() > 0 ? LoadState::Failed : LoadState::Finished;
}

void LoaderDownload::accountCached_(size_t index, int64_t bytes) {
    LoadState result;
    {
        std::lock_guard<std::mutex> lk(completion_mu_);
        auto& item = cfg_.object_entries[index];
        if (item.local_size >= 0) return;
        item.local_size = bytes;
        if (item.expected_size < 0) { --unknown_sizes_; plan_bytes_ += bytes; }
        ++local_objects_;
        ++verified_files_;
        cached_bytes_ += bytes;
        verified_bytes_ += bytes;
        files_done_count_.store(static_cast<int>(settledCountLocked_()), std::memory_order_release);
        result = resultLocked_();
    }
    if (result != LoadState::Loading) transitTo(result);
}

void LoaderDownload::accountResultLocked_(const NetFile& file, NetState state, int64_t bytes) {
    const int64_t actual = file.fileSize();
    if (file.checker().expected_size <= 0 && actual > 0) { --unknown_sizes_; plan_bytes_ += actual; }
    if (state == NetState::Finished) {
        ++verified_files_;
        const int64_t verified = std::max<int64_t>(0, actual > 0 ? actual : file.checker().expected_size);
        verified_bytes_ += verified;
        if (file.cachedLocally()) cached_bytes_ += verified;
    } else {
        unverified_bytes_ += std::max<int64_t>(0, bytes);
        if (state == NetState::Failed) failed_indices_.push_back(file.ownerIndex());
    }
}

// 只在准备或新一轮恢复时完整归并一次。保留既有成功件，不将历史接收量重复算到本轮网络。
void LoaderDownload::resetAccountingLocked_() {
    active_files_.clear();
    failed_indices_.clear();
    verified_bytes_ = cached_bytes_ = unverified_bytes_ = plan_bytes_ = 0;
    verified_files_ = local_objects_ = skipped_objects_ = unknown_sizes_ = 0;
    received_bytes_.store(0, std::memory_order_release);
    for (size_t i = 0; i < files_.size(); ++i) {
        const auto& file = files_[i];
        if (!file && !cfg_.object_entries.empty() && cfg_.object_entries[i].local_size >= 0) {
            const auto size = cfg_.object_entries[i].local_size;
            plan_bytes_ += size; verified_bytes_ += size; cached_bytes_ += size;
            ++verified_files_; ++local_objects_;
            continue;
        }
        if (!file && selection_enabled_ && !selected_retry_paths_.count(pathAt_(i))) ++skipped_objects_;
        const int64_t expected = file ? file->checker().expected_size : cfg_.object_entries[i].expected_size;
        if (expected > 0) plan_bytes_ += expected;
        else ++unknown_sizes_;
        if (file && completed_files_.count(file.get())) accountResultLocked_(*file, file->state(), file->downloadedBytes());
    }
}

bool LoaderDownload::isExecutionSettled() const {
    // 用户可见终态先发布，随后才同步投递 state/complete/owner 回调；这些回调也可能
    // 反入 Engine。全部退出前不得 purge、复位 epoch 或释放 final-path 所有权。
    if (active_callbacks_.load(std::memory_order_acquire) != 0) return false;
    if (!prepared()) return true;
    for (size_t i = 0; i < file_count_; ++i) {
        auto file = fileAt_(i);
        if (file && !file->isExecutionSettled()) return false;
    }
    return true;
}

bool LoaderDownload::shouldStartFile(const NetFile* file) const {
    if (!file) return false;
    std::lock_guard<std::mutex> lk(completion_mu_);
    if (completed_files_.count(file) > 0) return false;
    return !selection_enabled_ || selected_retry_paths_.count(file->localPath()) > 0;
}

void LoaderDownload::reportMetaPersistenceResult(bool success, const std::string& meta_path) {
    if (success) {
        consecutive_meta_failures_.store(0, std::memory_order_release);
        return;
    }
    constexpr int kFailureLimit = 3;
    int failures = consecutive_meta_failures_.fetch_add(1, std::memory_order_acq_rel) + 1;
    if (failures >= kFailureLimit) {
        reject(makeException(ErrorKind::StorageIoError,
            "download meta persistence repeatedly failed: " + meta_path));
    }
}

void LoaderDownload::reject(DownloadExceptionPtr ex) {
    LoadState cur = state_.load(std::memory_order_acquire);
    if (cur == LoadState::Finished || cur == LoadState::Failed || cur == LoadState::Aborted) return;
    infrastructure_failure_.store(true, std::memory_order_release);
    setError(ex ? std::move(ex) : makeException(ErrorKind::InternalError, "download task rejected"));
    stopFiles_();
    transitTo(LoadState::Failed);
}

void LoaderDownload::failSchedulingWithoutAllocation() noexcept {
    const auto current = state();
    if (current == LoadState::Finished || current == LoadState::Failed || current == LoadState::Aborted) return;
    infrastructure_failure_.store(true, std::memory_order_release);
    // 这里不能再次 makeException/string 拼接以“处理”分配失败。先取消所有实际执行，
    // transitTo 在 callback 快照分配前就发布 Failed；即使持续 OOM 导致观察未送达，
    // Native 查询仍读到失败且完整执行屏障仍阻止提前释放。不是全系统 OOM 恢复框架。
    stopFiles_();
    try { transitTo(LoadState::Failed); }
    catch (...) { AMCL_LOG_E(LOG_TAG, "scheduling failure: terminal snapshot unavailable; query retains Failed state"); }
    // Failed 已发布，cancelTask 的 Loader.abort 因终态而幂等，不会改成用户取消；仍沿
    // 现有 Engine 通道唤醒多路循环，避免另一文件卡在 120s Retry-After 睡眠直到旧期限。
    // 所有调用点均在 lifecycle/task/file 锁外进入此降级方法。
    try { DownloadEngine::instance().cancelTask(cfg_.task_id); }
    catch (...) { AMCL_LOG_E(LOG_TAG, "scheduling failure cancellation wake unavailable; execution remains guarded"); }
}

void LoaderDownload::transitTo(LoadState new_state) {
    DownloadExecutionContext callback_context;
    // 在终态 CAS 之前占用回调屏障，消除“已读到终态但回调尚未登记”的回收窗口。
    // 局部守卫保证重复转移、异常退出也归还计数，且整个回调过程不持 Loader 的锁。
    struct CallbackGuard {
        std::atomic<unsigned>& count;
        explicit CallbackGuard(std::atomic<unsigned>& value) : count(value) {
            count.fetch_add(1, std::memory_order_acq_rel);
        }
        ~CallbackGuard() { count.fetch_sub(1, std::memory_order_release); }
    } callback_guard(active_callbacks_);
    // L-4 修复：终态吸收 — 一旦进入 Finished/Failed/Aborted 任一终态，
    // 拒绝再次 transitTo。原实现仅判 `old == new_state`，可能从 Finished
    // 被误转到 Failed/Aborted（外部调用方或后续逻辑误触），导致 onComplete
    // 重复触发 / UI 看到任务"先成功又失败"的诡异状态。
    //
    // 用 compare_exchange_strong 而非 exchange：
    //   - 读 old；
    //   - 若 old 已是终态 → 直接 return，不动 state_；
    //   - 若 old 非终态 → CAS 写入 new_state；CAS 失败说明并发者已抢先
    //     转走（也大概率是终态），同样 return。
    LoadState old = state_.load(std::memory_order_acquire);
    while (true) {
        if (old == new_state) return;
        if (old == LoadState::Finished || old == LoadState::Failed
                || old == LoadState::Aborted) {
            AMCL_LOG_W(LOG_TAG,
                "transitTo rejected: already terminal old=%{public}d, attempted=%{public}d",
                (int)old, (int)new_state);
            return;
        }
        if (state_.compare_exchange_weak(old, new_state,
                                         std::memory_order_acq_rel,
                                         std::memory_order_acquire)) {
            break;
        }
        // CAS 失败：old 已被并发更新，重读后再判。loop 会自然处理新 old。
    }

    bool is_terminal = (new_state == LoadState::Finished ||
                        new_state == LoadState::Failed ||
                        new_state == LoadState::Aborted);

    // v5: 终态时记录完成时间戳，durationMs 从此使用 finished_at 而非当前时间
    if (is_terminal) {
        { std::lock_guard<std::mutex> lk(completion_mu_); }
        ready_for_file_.notify_all();
        finished_at_ms_.store(nowMs(), std::memory_order_release);
    }

    StateChangedCb sc;
    CompleteCb cc;
    std::function<void(uint64_t)> terminal_cb;
    DownloadExceptionPtr err;
    {
        std::lock_guard<std::mutex> lk(mu_);
        sc = on_state_changed_;
        cc = on_complete_;
        terminal_cb = on_terminal_;
        err = error_;
    }

    if (sc) sc(old, new_state);

    if (is_terminal) {
        // 在 C++ 线程里抢先拿一个 final progress 快照。UI 在 onComplete 里
        // 直接从 ev.finalProgress 读完整数据，不再依赖 onProgress 是否触发。
        TaskProgress final_p = computeProgress();
        rememberProgress_(final_p, true);
        bool success = (new_state == LoadState::Finished);
        bool aborted = (new_state == LoadState::Aborted);
        if (cc) cc(success, aborted, err, final_p);
        // 独立 owner 通道与 UI callback 解耦，并由终态 CAS 保证 exactly-once。
        if (terminal_cb) terminal_cb(cfg_.task_id);
    }
}

int64_t LoaderDownload::durationMs() const {
    int64_t start = started_at_ms_.load(std::memory_order_relaxed);
    if (start == 0) return 0;
    int64_t finish = finished_at_ms_.load(std::memory_order_relaxed);
    if (finish == 0) finish = nowMs();
    return finish - start;
}

// tick 与终态可能交叠；终态优先，新执行不能读到上一轮的速度和进度。
void LoaderDownload::rememberProgress_(const TaskProgress& p, bool terminal) {
    std::lock_guard<std::mutex> lock(snapshot_mu_);
    if (p.execution_epoch != selectionEpoch() || terminal_snapshot_) return;
    snapshot_ = p;
    terminal_snapshot_ = terminal;
}

TaskProgress LoaderDownload::progressSnapshot() const {
    {
        std::lock_guard<std::mutex> lock(snapshot_mu_);
        if (snapshot_.execution_epoch == selectionEpoch() && (terminal_snapshot_ ||
                ((state() == LoadState::Loading || state() == LoadState::Waiting) && snapshot_.files_total > 0)))
            return snapshot_;
    }
    // 只有终态 CAS 刚完成而最终快照未发布的极短窗口才回读真实完成事实。
    const auto current = state();
    if (current != LoadState::Waiting && current != LoadState::Loading) return computeProgress();
    TaskProgress p;
    p.execution_epoch = selectionEpoch();
    p.files_total = static_cast<int>(file_count_);
    p.bytes_total = -1;
    return p;
}

TaskProgress LoaderDownload::computeProgress() const {
    TaskProgress p;
    p.execution_epoch = selection_epoch_.load(std::memory_order_acquire);
    p.files_total = static_cast<int>(file_count_);
    if (!prepared()) { p.bytes_total = -1; return p; }
    int64_t done_bytes = 0, total_bytes = 0, speed = 0;
    size_t unknown = 0;
    std::vector<NetFilePtr> active;
    {
        // 只复制活跃引用，释放归集锁后再访问文件和分段。避免与文件收尾反向取锁或重复累计。
        std::lock_guard<std::mutex> lk(completion_mu_);
        p.files_done = files_done_count_.load(std::memory_order_acquire);
        p.verified_bytes = verified_bytes_;
        p.verified_files = static_cast<int>(verified_files_);
        p.cached_bytes = cached_bytes_;
        p.received_bytes = received_bytes_.load(std::memory_order_acquire);
        total_bytes = plan_bytes_;
        done_bytes = verified_bytes_ + unverified_bytes_;
        unknown = unknown_sizes_;
        active.reserve(active_files_.size());
        for (auto* f : active_files_) active.push_back(fileAt_(f->ownerIndex()));
    }
    constexpr size_t kMaxCurrentFiles = 3;
    for (const auto& f : active) {
        const auto st = f->state();
        const int64_t size = f->fileSize();
        if (f->checker().expected_size <= 0 && size > 0) { --unknown; total_bytes += size; }
        done_bytes += st == NetState::Finished && size > 0 ? size : std::max<int64_t>(0, f->downloadedBytes());
        if (st == NetState::Downloading || st == NetState::Connecting || st == NetState::Reading ||
            st == NetState::CheckingLocal) {
            speed += f->recentFileSpeedBps();
            p.active_threads += f->activeSegmentCount();
            if (p.current_file.empty()) p.current_file = f->localPath();
            if (p.current_files.size() < kMaxCurrentFiles) p.current_files.push_back(basenameOf(f->localPath()));
        }
    }
    const bool all_known = unknown == 0;
    p.bytes_total = all_known ? total_bytes : -1;
    p.bytes_done = done_bytes;
    if (all_known && total_bytes > 0) {
        p.overall_progress = static_cast<double>(done_bytes) / static_cast<double>(total_bytes);
    } else {
        p.overall_progress = p.files_total > 0
            ? static_cast<double>(p.files_done) / p.files_total : 0.0;
    }
    p.overall_progress = std::max(0.0, std::min(1.0, p.overall_progress));
    p.speed_bps = speed;

    if (p.bytes_total > 0 && p.speed_bps > 0) {
        int64_t remaining = p.bytes_total - p.bytes_done;
        p.eta_seconds = remaining > 0 ? (remaining / p.speed_bps) : 0;
    }

    // 成功终态规范化为 100%，避免本地缓存或最后一次 tick 时序导致 UI 小于 100%。
    if (state_.load(std::memory_order_acquire) == LoadState::Finished) {
        p.files_done = p.files_total;
        p.overall_progress = 1.0;
        if (p.bytes_total >= 0) p.bytes_done = p.bytes_total;
        p.speed_bps = 0;
        p.active_threads = 0;
        p.eta_seconds = 0;
        p.current_file.clear();
        p.current_files.clear();
    }
    return p;
}

void LoaderDownload::settleFile_(NetFile* f, NetState terminal_state,
                                 bool require_file_terminal) {
    if (!f) {
        AMCL_LOG_E(LOG_TAG, "settleFile rejected null file");
        return;
    }

    NetState observed = f->state();
    if (require_file_terminal && !isTerminalFileState(observed)) {
        AMCL_LOG_E(LOG_TAG,
            "reportFileFinished rejected non-terminal file state=%{public}d: %{public}s",
            (int)observed, f->localPath().c_str());
        return;
    }
    if (isTerminalFileState(observed)) terminal_state = observed;

    // 原先每次完成从头查找，5404 项会比较一千多万次。下标与指针一起验证，拒绝伪造 owner。
    if (!prepared() || f->ownerIndex() >= files_.size() || fileAt_(f->ownerIndex()).get() != f) {
        AMCL_LOG_E(LOG_TAG, "settleFile rejected foreign file");
        return;
    }

    LoadState final_state = LoadState::Loading;
    bool refill = false;
    // 文件异常先按 NetFile 自身的锁复制，不能持 Loader.mu_ 反向进入 NetFile；后面
    // 统一按 completion_mu_ -> mu_ 归集。reset 的 mu_/completion 两段从不嵌套。
    const int64_t partial = terminal_state == NetState::Finished ? 0 : f->downloadedBytes();
    DownloadExceptionPtr file_error = terminal_state == NetState::Failed ? f->error() : nullptr;
    {
        std::lock_guard<std::mutex> lk(completion_mu_);
        if (!completed_files_.insert(f).second) {
            AMCL_LOG_W(LOG_TAG, "file completion duplicate ignored: %{public}s",
                        f->localPath().c_str());
            return;
        }
        // 不能先发布 done 再登记 failed/error：失败 A 在 done++ 后被抢占时，最后
        // 成功的 B 会误判 failed=0 并发出 Finished。身份去重、分类、异常、done 和
        // 最终结果必须形成同一个临界区的完整收据，之后才允许锁外发回调。
        if (terminal_state == NetState::Failed) {
            files_failed_count_.fetch_add(1, std::memory_order_relaxed);
            std::lock_guard<std::mutex> error_lk(mu_);
            if (!error_) error_ = std::move(file_error);
        } else if (terminal_state == NetState::Aborted) {
            files_aborted_count_.fetch_add(1, std::memory_order_relaxed);
        }
        active_files_.erase(f);
        refill = object_batch_ && active_files_.size() == kObjectLowWater;
        accountResultLocked_(*f, terminal_state, partial);
        files_done_count_.store(static_cast<int>(settledCountLocked_()), std::memory_order_release);
        final_state = resultLocked_();
    }
    if (refill) ready_for_file_.notify_all();
    if (final_state != LoadState::Loading) transitTo(final_state);
}

void LoaderDownload::reportFileFinished(NetFile* f) {
    settleFile_(f, f ? f->state() : NetState::Failed, true);
}

void LoaderDownload::reportFileAbortedBeforeStart(NetFile* f) {
    // NetFile::abort() 同时记录文件 token 和取消已有段；尚未 start 的文件没有执行
    // 侧终态 callback，由任务层记录逻辑 Aborted，保证 files_done 与取消收敛完整。
    settleFile_(f, NetState::Aborted, false);
}

void LoaderDownload::stopFiles_() noexcept {
    ready_for_file_.notify_all();
    if (!prepared()) return;
    for (size_t i = 0; i < file_count_; ++i) {
        if (auto f = fileAt_(i)) {
            try { f->abort(); } catch (...) { /* 执行屏障保留未完全退出的文件。 */ }
        }
    }
}

void LoaderDownload::abort() {
    LoadState cur = state_.load(std::memory_order_acquire);
    if (cur == LoadState::Finished || cur == LoadState::Failed || cur == LoadState::Aborted) return;

    // 先发布 cancel token，startup 在每个文件 start 前后都检查；再立即让任务收敛，
    // 避免“尚未启动的文件永远不会回调”导致取消 Promise pending。
    abort_requested_.store(true, std::memory_order_release);
    stopFiles_();
    transitTo(LoadState::Aborted);
}

size_t LoaderDownload::failureCount() const {
    std::lock_guard<std::mutex> lk(completion_mu_);
    return failed_indices_.size();
}

std::vector<FailedFileInfo> LoaderDownload::failedFiles(size_t offset, size_t limit) const {
    std::vector<FailedFileInfo> out;
    if (!prepared() || state() == LoadState::Finished) return out;
    std::vector<size_t> failures;
    {
        std::lock_guard<std::mutex> lk(completion_mu_);
        if (offset >= failed_indices_.size()) return out;
        const auto count = std::min(limit, failed_indices_.size() - offset);
        failures.assign(failed_indices_.begin() + offset, failed_indices_.begin() + offset + count);
    }
    for (size_t index : failures) {
        const auto f = fileAt_(index);
        if (!f || f->state() != NetState::Failed) continue;

        FailedFileInfo info;
        info.local_path = f->localPath();
        info.last_error = f->error();

        // 去重收集试过的源 URL
        std::unordered_set<std::string> seen;
        for (const auto& s : f->sources()) {
            if (seen.insert(s->url).second) {
                info.tried_urls.push_back(s->url);
            }
        }
        // 如果 error 对象里还有 tried_urls（理论可能额外有 302 跳转到的镜像域名），补进去
        if (info.last_error) {
            for (const auto& u : info.last_error->tried_urls) {
                if (seen.insert(u).second) {
                    info.tried_urls.push_back(u);
                }
            }
        }
        out.push_back(std::move(info));
    }
    return out;
}

int64_t LoaderDownload::deleteFilesOnDisk() {
    if (!prepared() || !admitted_) return 0;
    // 必须在 Aborted / Failed 状态才允许清理，避免误删正在写入的文件
    LoadState cur = state_.load(std::memory_order_acquire);
    if (cur != LoadState::Aborted && cur != LoadState::Failed) {
        AMCL_LOG_W(LOG_TAG, "deleteFilesOnDisk rejected in state=%{public}d", (int)cur);
        return 0;
    }

    int64_t freed = 0;
    for (auto& f : files_) {
        if (!f) continue;
        // 只清理非 Finished 的文件（成功的不碰 — 用户可能仍想保留）
        if (f->state() == NetState::Finished) continue;
        freed += f->deleteLocalAndMeta();
    }
    AMCL_LOG_I(LOG_TAG, "deleteFilesOnDisk: freed=%{public}lld bytes", (long long)freed);
    return freed;
}

bool LoaderDownload::resetToWaiting() {
    // 无准入资格的失败不得通过 resume 绕过路径检查，重试由上层重建原计划。
    if (!prepared() || !admitted_) return false;
    // 仅 Aborted / Failed 可 reset
    LoadState cur = state_.load(std::memory_order_acquire);
    if (cur != LoadState::Aborted && cur != LoadState::Failed) {
        AMCL_LOG_W(LOG_TAG, "resetToWaiting rejected in state=%{public}d", (int)cur);
        return false;
    }
    if (!isExecutionSettled()) {
        AMCL_LOG_W(LOG_TAG, "resetToWaiting rejected: native execution still active");
        return false;
    }
    // 清 error、files_done_count_、files_failed_count_
    // H-5 修复：error_ 和 last_pushed_* 都由 mu_ 保护；统一在同一临界区清，
    // 避免与 tickProgress（同样需要 mu_ 读 last_pushed_*）发生撕裂读写。
    {
        std::lock_guard<std::mutex> lk(mu_);
        error_.reset();
        last_pushed_progress_ = -1.0;
        last_pushed_files_done_ = -1;
        last_pushed_speed_bps_ = -1;
        last_pushed_eta_seconds_ = -2;
        last_pushed_active_threads_ = -1;
        last_pushed_current_file_.clear();
        last_pushed_current_files_.clear();
        last_pushed_bytes_done_ = -1;
        last_pushed_bytes_total_ = -2;
        last_push_at_ms_ = 0;
    }
    {
        std::lock_guard<std::mutex> lock(snapshot_mu_);
        snapshot_ = {};
        terminal_snapshot_ = false;
    }
    int preserved_finished = 0;
    {
        std::lock_guard<std::mutex> lk(completion_mu_);
        completed_files_.clear();
        selected_retry_paths_.clear();
        selection_enabled_ = false;
        // resume/retry 不应重新启动已成功文件；它们在新 epoch 中仍是已收敛成功。
        for (const auto& f : files_) {
            if (f && f->state() == NetState::Finished) {
                completed_files_.insert(f.get());
                ++preserved_finished;
            }
        }
        resetAccountingLocked_();
        preserved_finished += static_cast<int>(local_objects_);
    }
    settled_epoch_.store(UINT64_MAX, std::memory_order_release);
    files_done_count_.store(preserved_finished, std::memory_order_release);
    files_failed_count_.store(0, std::memory_order_release);
    files_aborted_count_.store(0, std::memory_order_release);  // H-4 修复：retry/resume 时也清零
    abort_requested_.store(false, std::memory_order_release);
    infrastructure_failure_.store(false, std::memory_order_release);
    consecutive_meta_failures_.store(0, std::memory_order_release);
    finished_at_ms_.store(0, std::memory_order_release);

    // 注意：不清 started_at_ms_，durationMs 视为"续上的总时长"
    state_.store(LoadState::Waiting, std::memory_order_release);
    return true;
}

bool LoaderDownload::retryFailedFiles(const std::vector<std::string>& local_paths) {
    if (!prepared() || !admitted_) return false;
    LoadState cur = state_.load(std::memory_order_acquire);
    if (cur != LoadState::Aborted && cur != LoadState::Failed) {
        AMCL_LOG_W(LOG_TAG, "retryFailedFiles rejected in state=%{public}d", (int)cur);
        return false;
    }

    std::unordered_set<std::string> requested(local_paths.begin(), local_paths.end());
    const bool retry_all = requested.empty();
    std::unordered_set<std::string> selected;
    // 准备过程中被取消的条目可能还没有创建传输对象，或已创建却没有进入 start。
    // 只排除真正交付的文件，按准入时固定的路径匹配，避免永远等不到未领取条目的回调。
    for (size_t i = 0; i < files_.size(); ++i) {
        const auto& f = files_[i];
        if (f ? f->state() == NetState::Finished : cfg_.object_entries[i].local_size >= 0) continue;
        const auto& path = pathAt_(i);
        if (retry_all || requested.count(path) > 0) selected.insert(path);
    }
    if (selected.empty()) {
        AMCL_LOG_W(LOG_TAG, "retryFailedFiles: no retryable file selected");
        return false;
    }

    if (!resetToWaiting()) return false;

    int done_count = 0;
    int failed_count = 0;
    int aborted_count = 0;
    const int retry_count = static_cast<int>(selected.size());
    {
        std::lock_guard<std::mutex> lk(completion_mu_);
        selected_retry_paths_ = std::move(selected);
        selection_enabled_ = !retry_all;
        for (auto& f : files_) {
            if (!f) continue;
            if (selected_retry_paths_.count(f->localPath()) > 0) {
                f->resetForRetry();
                continue;
            }
            NetState fs = f->state();
            completed_files_.insert(f.get());
            if (fs == NetState::Failed) ++failed_count;
            else if (fs != NetState::Finished) ++aborted_count;
        }
        resetAccountingLocked_();
        done_count = static_cast<int>(settledCountLocked_());
    }
    files_done_count_.store(done_count, std::memory_order_release);
    files_failed_count_.store(failed_count, std::memory_order_release);
    files_aborted_count_.store(aborted_count, std::memory_order_release);

    AMCL_LOG_I(LOG_TAG,
        "retryFailedFiles: task_id=%{public}lu settled=%{public}d selected=%{public}d epoch(next)=%{public}lu",
        (unsigned long)cfg_.task_id, done_count, retry_count,
        (unsigned long)(selection_epoch_.load(std::memory_order_acquire) + 1));
    return true;
}

void LoaderDownload::tickProgress() {
    // 直接 C++ 调用 tickProgress 也遵循同步 callback 的 shutdown 防重入合同。
    DownloadExecutionContext callback_context;
    ProgressChangedCb cb;
    {
        std::lock_guard<std::mutex> lk(mu_);
        cb = on_progress_changed_;
    }
    TaskProgress p = computeProgress();
    rememberProgress_(p, false);
    if (!cb) return;
    constexpr int64_t kMaxSilentMs = 1000;
    int64_t now = nowMs();
    {
        std::lock_guard<std::mutex> lk(mu_);
        bool progress_changed = last_pushed_progress_ < 0.0 ||
            std::fabs(p.overall_progress - last_pushed_progress_) >= 0.001;
        bool details_changed = p.files_done != last_pushed_files_done_ ||
            p.speed_bps != last_pushed_speed_bps_ ||
            p.eta_seconds != last_pushed_eta_seconds_ ||
            p.active_threads != last_pushed_active_threads_ ||
            p.current_file != last_pushed_current_file_ ||
            p.current_files != last_pushed_current_files_ ||
            p.bytes_done != last_pushed_bytes_done_ ||
            p.bytes_total != last_pushed_bytes_total_;
        bool silence_expired = last_push_at_ms_ == 0 || now - last_push_at_ms_ >= kMaxSilentMs;
        if (!progress_changed && !details_changed && !silence_expired) return;

        last_pushed_progress_ = p.overall_progress;
        last_pushed_files_done_ = p.files_done;
        last_pushed_speed_bps_ = p.speed_bps;
        last_pushed_eta_seconds_ = p.eta_seconds;
        last_pushed_active_threads_ = p.active_threads;
        last_pushed_current_file_ = p.current_file;
        last_pushed_current_files_ = p.current_files;
        last_pushed_bytes_done_ = p.bytes_done;
        last_pushed_bytes_total_ = p.bytes_total;
        last_push_at_ms_ = now;
    }
    cb(p);
}

} // namespace download
