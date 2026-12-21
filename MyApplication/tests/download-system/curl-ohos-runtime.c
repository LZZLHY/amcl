/* 用实际 OHOS libcurl 验证高位描述符和并发 HTTPS 分段读取。 */
#include <curl/curl.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/select.h>
#include <unistd.h>

struct sample { unsigned char data[32]; size_t size; };
/* 限定每段 32 字节，来源忽略 Range 时中止，避免把整个工件下载到内存。 */
static size_t collect(char *p, size_t size, size_t count, void *user) {
    struct sample *s = user;
    if (size && count > (sizeof s->data - s->size) / size) return 0;
    size_t n = size * count;
    memcpy(s->data + s->size, p, n);
    s->size += n;
    return n;
}

/* 复用同一事件循环，覆盖 select 边界、原报告的 1048 和归还高位句柄后的普通传输。 */
static int poll_at_fd(CURLM *m, int minimum) {
    int fds[2];
    if (pipe(fds)) return 1;
    int high = fcntl(fds[0], F_DUPFD_CLOEXEC, minimum);
    if (high < 0) perror("curl test descriptor allocation");
    int ready = 0, ok = 0;
    if (high >= 0 && write(fds[1], "x", 1) == 1) {
        struct curl_waitfd item = {high, CURL_WAIT_POLLIN, 0};
        CURLMcode rc = curl_multi_poll(m, &item, 1, 2000, &ready);
        printf("fd=%d multi=%d ready=%d revents=%d\n", high, rc, ready, item.revents);
        ok = rc == CURLM_OK && ready == 1 && (item.revents & CURL_WAIT_POLLIN);
    }
    if (high >= 0) close(high);
    close(fds[0]);
    close(fds[1]);
    return !ok;
}

/* 用真实服务协商 HTTP/2。输出两个范围的正文，宿主与上游原件的对应字节比较。 */
static int range_pair(CURLM *m, const char *ca, const char *url) {
    CURL *easy[2] = {NULL, NULL};
    struct sample samples[2] = {0};
    int active = 0, completed = 0;
    for (int i = 0; i < 2; ++i) {
        easy[i] = curl_easy_init();
        if (!easy[i] || curl_easy_setopt(easy[i], CURLOPT_URL, url) ||
            curl_easy_setopt(easy[i], CURLOPT_CAINFO, ca) ||
            curl_easy_setopt(easy[i], CURLOPT_HTTP_VERSION, CURL_HTTP_VERSION_2TLS) ||
            curl_easy_setopt(easy[i], CURLOPT_SSL_VERIFYPEER, 1L) ||
            curl_easy_setopt(easy[i], CURLOPT_SSL_VERIFYHOST, 2L) ||
            curl_easy_setopt(easy[i], CURLOPT_TIMEOUT, 20L) ||
            curl_easy_setopt(easy[i], CURLOPT_RANGE, i ? "32-63" : "0-31") ||
            curl_easy_setopt(easy[i], CURLOPT_WRITEFUNCTION, collect) ||
            curl_easy_setopt(easy[i], CURLOPT_WRITEDATA, &samples[i]) ||
            curl_multi_add_handle(m, easy[i]) != CURLM_OK) goto finish;
    }
    do {
        if (curl_multi_perform(m, &active) != CURLM_OK) goto finish;
        if (active && curl_multi_poll(m, NULL, 0, 1000, NULL) != CURLM_OK) goto finish;
    } while (active);
    CURLMsg *msg;
    int pending;
    while ((msg = curl_multi_info_read(m, &pending)) != NULL) {
        long status = 0, version = 0;
        if (msg->msg != CURLMSG_DONE) goto finish;
        if (msg->data.result != CURLE_OK) {
            fprintf(stderr, "%s\n", curl_easy_strerror(msg->data.result));
            goto finish;
        }
        if (curl_easy_getinfo(msg->easy_handle, CURLINFO_RESPONSE_CODE, &status) ||
            curl_easy_getinfo(msg->easy_handle, CURLINFO_HTTP_VERSION, &version)) goto finish;
        int i = msg->easy_handle == easy[0] ? 0 : 1;
        printf("range=%d status=%ld http=%ld size=%zu data=", i, status, version, samples[i].size);
        for (size_t j = 0; j < samples[i].size; ++j) printf("%02x", samples[i].data[j]);
        putchar('\n');
        if (status != 206 || version != CURL_HTTP_VERSION_2_0 || samples[i].size != 32) goto finish;
        ++completed;
    }
finish:
    for (int i = 0; i < 2; ++i) if (easy[i]) {
        curl_multi_remove_handle(m, easy[i]);
        curl_easy_cleanup(easy[i]);
    }
    return completed != 2;
}

int main(int argc, char **argv) {
    if ((argc != 1 && argc != 3) || curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK) return 2;
    const curl_version_info_data *v = curl_version_info(CURLVERSION_NOW);
    if (!v || !v->ssl_version || !v->nghttp2_version) return 3;
    printf("libcurl=%s ssl=%s nghttp2=%s\n", v->version, v->ssl_version, v->nghttp2_version);
    if (strcmp(v->version, LIBCURL_VERSION) || !(v->features & CURL_VERSION_SSL) || !(v->features & CURL_VERSION_HTTP2)) return 4;
    CURLM *m = curl_multi_init();
    if (!m) return 5;
    const int positions[] = {63, FD_SETSIZE - 1, FD_SETSIZE, FD_SETSIZE + 1, 1048, 63};
    int rc = 0;
    for (size_t i = 0; i < sizeof positions / sizeof positions[0]; ++i) {
        rc |= poll_at_fd(m, positions[i]);
    }
    if (!rc && argc == 3) rc = range_pair(m, argv[1], argv[2]);
    curl_multi_cleanup(m);
    curl_global_cleanup();
    return rc;
}
