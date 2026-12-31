#pragma once

#include "drawable_review_abi.h"
#include "render_resolution_state.h"
#include <cstdint>

namespace amcl::renderscale {

// 只有同一轮真实交付能消耗一次观测。每个结果先落到局部副本，CAS 输给撤销者时
// 连失败次数也不提交。调用方持有 surface gate，不在本函数里调用平台、订阅者或驱动。
enum class DeliveryResult { kIgnored, kWaiting, kConfirmed, kFailed };

inline DeliveryResult CommitDrawable(ResolutionState& live, const AmclDrawableReviewV1& review, uint64_t stamp,
                                     uint64_t generation, int width, int height, uint32_t source) {
    if (!amclReviewWaiting(stamp) || stamp != review.read() || !generation ||
        generation != live.generation() || live.phase() == ResolutionPhase::kRestartRequired) {
        return DeliveryResult::kIgnored;
    }
    ResolutionState candidate = live;
    candidate.recheck();
    if (!(candidate.flags() & 2u)) return DeliveryResult::kIgnored;
    // 变化可能落在游戏已经写完、前端才进入 swap 之间。已出帧后的第一张过渡图
    // 不具备证明新目标的条件。首次启动没有更早的已确认映射，不设置额外一帧的屏障。
    const bool transition = (stamp & AMCL_REVIEW_PHASE_MASK) == AMCL_REVIEW_CLOSED &&
        candidate.hasConfirmedDuringLaunch();
    if (!transition && !candidate.observe(generation, width, height, source)) return DeliveryResult::kIgnored;
    const bool confirmed = !transition && candidate.hasConfirmedDrawable();
    const bool failed = candidate.phase() == ResolutionPhase::kRestartRequired;
    const uint32_t phase = failed ? AMCL_REVIEW_TERMINAL : confirmed ? AMCL_REVIEW_OPEN : AMCL_REVIEW_ARMED;
    if (!review.resolve(stamp, phase)) return DeliveryResult::kIgnored;
    live = candidate;
    return failed ? DeliveryResult::kFailed : confirmed ? DeliveryResult::kConfirmed : DeliveryResult::kWaiting;
}

/** 运行期限仅跟真实前台及故障段关联。重复观察、重挂、改比例和进入下一补救阶段都不延长。 */
class RecoveryDeadline {
public:
    static constexpr int64_t kTimeoutNs = INT64_C(30000000000);
    void reset() { sinceNs_ = 0; }
    void observe(bool eligible, int64_t nowNs) {
        if (!eligible) reset();
        else if (!sinceNs_ && nowNs > 0) sinceNs_ = nowNs;
    }
    bool elapsed(int64_t nowNs) const {
        return sinceNs_ > 0 && nowNs >= sinceNs_ && nowNs - sinceNs_ >= kTimeoutNs;
    }
    int64_t sinceNs() const { return sinceNs_; }
private:
    int64_t sinceNs_ = 0;
};

} // namespace amcl::renderscale
