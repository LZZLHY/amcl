#ifndef AMCL_DRAWABLE_REVIEW_ABI_H
#define AMCL_DRAWABLE_REVIEW_ABI_H

#include <stddef.h>
#include <stdint.h>

/*
 * 仅供受管主目标使用。窗口发布代次、资源身份和呈现权仍由租约表核验。
 * review 是同一个窗口宿主内的单调值。0 为未接入，不能把其它窗口的值搬过来。
 * 受管路径读取同一张表，在已有提交入口前取值，返回后仍须相等才能使用本次结果。
 */
enum {
    AMCL_REVIEW_CLOSED = 0,
    AMCL_REVIEW_ARMED = 1,
    AMCL_REVIEW_OPEN = 2,
    AMCL_REVIEW_TERMINAL = 3,
    AMCL_REVIEW_PHASE_MASK = 3,
    AMCL_REVIEW_HOLD = 4,
    AMCL_REVIEW_SERIAL = 256
};

typedef struct AmclDrawableReviewV1 {
    uint32_t structSize;
    uint32_t abiVersion;
    uint64_t (*read)(void);
    // 仅持有本局窗口的写入者可以撤销。expected 非零用于拒绝旧资源的迟到通知。
    int (*invalidate)(uint64_t expected);
    // 只能由实际成功交付的主目标报告。source 0 是查询失败，1 是 EGL，2 是受管 Vulkan。
    int (*report)(void* window, uint64_t generation, uint64_t token, uint64_t observed,
                  int width, int height, uint32_t source);
    // 以下三项供注册的几何所有者提交结论、包围锁外平台操作。不能在请求发出时开放。
    int (*resolve)(uint64_t observed, uint32_t phase);
    uint64_t (*beginChange)(void);
    void (*endChange)(uint64_t ticket);
    // 版本化 OHOS 提供者从同一张表取得逻辑目标。高频读取不获取窗口锁，不借出窗口地址。
    uint64_t (*windowTarget)(void* window, uint32_t* width, uint32_t* height);
    uint64_t (*beginWindowChange)(void* window, uint64_t generation);
} AmclDrawableReviewV1;

static inline int amclReviewOpen(uint64_t value) {
    return (value & (AMCL_REVIEW_SERIAL - 1u)) == AMCL_REVIEW_OPEN;
}

static inline int amclReviewWaiting(uint64_t value) {
    return value != 0 && (value & (AMCL_REVIEW_SERIAL - 1u)) <= AMCL_REVIEW_ARMED;
}

static inline int amclReviewValid(const AmclDrawableReviewV1* api) {
    return api && api->abiVersion == 1 && api->structSize >=
        offsetof(AmclDrawableReviewV1, endChange) + sizeof(api->endChange) &&
        api->read && api->invalidate && api->report && api->resolve && api->beginChange && api->endChange;
}
#endif
