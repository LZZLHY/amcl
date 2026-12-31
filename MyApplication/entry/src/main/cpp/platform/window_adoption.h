#pragma once

#include <cstdint>
#include "drawable_review_abi.h"

namespace amcl::window {

// 图像提交与游戏采用分别取证。任务只借用进程寿命的复查表，不把窗口指针带到 Java。
struct ClientSizeRequest {
    uint64_t id = 0, generation = 0, stamp = 0;
    uint32_t scope = 0;
    int width = 0, height = 0;
    bool repair = false;
    const AmclDrawableReviewV1* review = nullptr;
    uint32_t expectedWindow = 0;
    bool live() const {
        return id && scope && generation && review && amclReviewOpen(stamp) && review->read() == stamp;
    }
};

struct ClientSizeSample {
    // 等候初始化、缺少可选能力、当前窗口的实读值分开。提交补通知不能冒充已采用。
    enum Status : int { Retry = 0, Unsupported = 1, Observed = 2, Queued = 3, Rejected = 4 };
    int status = Retry;
    uint32_t windowId = 0;
    int width = 0, height = 0, framebufferWidth = 0, framebufferHeight = 0, guiWidth = 0, guiHeight = 0;
};

/** 由组件输入锁串行维护。只对成功识别过的游戏收紧下一次交接。
 * 第一次读不到可选接口保持兼容；已确认的冲突不能因下一次读失败而变成成功。 */
class WindowAdoption {
public:
    enum class Phase { Compatible, Observing, Waiting, Verified, Redraw, Failed };
    static constexpr int64_t kDeadline = INT64_C(30000000000);

    void reset() {
        const uint64_t previous = serial_;
        *this = WindowAdoption{};
        serial_ = previous;
    }
    void attach(uint32_t scope) {
        if (scope > scope_) { reset(); scope_ = scope; }
    }
    // 只有玩家在已经超时后重新检查才重开一次期限，不反复延长进行中的恢复。
    void retryFailed() { if (phase_ == Phase::Failed) since_ = 0; }
    uint64_t pendingId() const { return current_.id; }
    bool belongsTo(uint64_t generation, uint64_t stamp) const {
        return generation && generation == generation_ && stamp && stamp == stamp_;
    }
    // 同一映射的确认只能由本轮的图形回报推进。正常 resolve 也推进复查号，
    // 因此只在对应提交返回时续接本次重画，不能在后续心跳中借用任意新号。
    void presented(uint64_t before, uint64_t after, uint64_t generation, int width, int height) {
        if (!scope_ || !generation || !after) return;
        if (phase_ == Phase::Redraw && before == stamp_ && generation == generation_ &&
            width == width_ && height == height_ && after / AMCL_REVIEW_SERIAL == before / AMCL_REVIEW_SERIAL + 1) {
            stamp_ = after;
            if (amclReviewOpen(after)) { phase_ = Phase::Verified; since_ = 0; }
            return;
        }
        if (!amclReviewOpen(after) || (generation_ == generation && stamp_ == after)) return;
        generation_ = generation; stamp_ = after; width_ = width; height_ = height;
        phase_ = established_ ? Phase::Waiting : Phase::Observing;
        current_ = {}; sample_ = {}; attempted_ = false;
    }
    // 沿用运行中可见期限，不向资源加载或后台计时，不因连续拖窗刷新同一故障段。
    void maintain(bool visible, int64_t now) {
        if (!visible) { since_ = 0; return; }
        if (phase_ != Phase::Observing && phase_ != Phase::Waiting && phase_ != Phase::Redraw) return;
        if (!since_ && now > 0) since_ = now;
        if (since_ && now >= since_ && now - since_ >= kDeadline) {
            current_ = {};
            phase_ = established_ ? Phase::Failed : Phase::Compatible;
            if (!established_) since_ = 0;
        }
    }
    ClientSizeRequest request(const AmclDrawableReviewV1* api) {
        if (!api || (phase_ != Phase::Observing && phase_ != Phase::Waiting) ||
            !amclReviewOpen(stamp_) || api->read() != stamp_) return {};
        if (!current_.id && serial_ < INT64_MAX) {
            current_ = {++serial_, generation_, stamp_, scope_, width_, height_,
                        !attempted_ && sample_.status == ClientSizeSample::Observed && mismatch(), api, sample_.windowId};
        }
        return current_;
    }
    bool accept(const ClientSizeRequest& job, const ClientSizeSample& value) {
        if (!job.id || job.id != current_.id || job.scope != scope_ || job.stamp != stamp_ ||
            job.generation != generation_ || !job.live()) return false;
        current_ = {};
        if (value.status == ClientSizeSample::Unsupported) {
            phase_ = established_ ? Phase::Failed : Phase::Compatible;
            if (!established_) since_ = 0;
            return true;
        }
        if (value.status < ClientSizeSample::Observed || value.status > ClientSizeSample::Rejected ||
            !value.windowId || value.width <= 0 || value.height <= 0 ||
            value.framebufferWidth <= 0 || value.framebufferHeight <= 0 || value.guiWidth <= 0 || value.guiHeight <= 0)
            return false;
        if (sample_.windowId && sample_.windowId != value.windowId) {
            phase_ = Phase::Failed;
            return true;
        }
        const bool changed = sample_.status != value.status || sample_.width != value.width ||
            sample_.height != value.height || phase_ != Phase::Waiting;
        sample_ = value; established_ = true;
        if (value.status == ClientSizeSample::Queued || value.status == ClientSizeSample::Rejected) attempted_ = true;
        if (mismatch()) { phase_ = Phase::Waiting; return changed; }
        // 只有等待中的映射才需要额外的采用后重画，观察首份正常样本不干扰游戏。
        if (phase_ == Phase::Waiting) {
            if (!job.review->invalidate(stamp_)) return false;
            const auto next = job.review->read();
            if (!amclReviewWaiting(next) || next / AMCL_REVIEW_SERIAL != job.stamp / AMCL_REVIEW_SERIAL + 1) return false;
            stamp_ = next;
            phase_ = Phase::Redraw;
        } else { phase_ = Phase::Verified; since_ = 0; }
        return true;
    }
    bool blocked() const { return phase_ == Phase::Waiting || phase_ == Phase::Redraw || phase_ == Phase::Failed; }
    Phase phase() const { return phase_; }
    const ClientSizeSample& sample() const { return sample_; }
    const char* status() const {
        switch (phase_) {
        case Phase::Observing: return "observing";
        case Phase::Waiting: return "waiting";
        case Phase::Verified: return "verified";
        case Phase::Redraw: return "redraw";
        case Phase::Failed: return "failed";
        default: return "compatible";
        }
    }
private:
    bool mismatch() const { return sample_.width != width_ || sample_.height != height_; }
    uint64_t serial_ = 0, generation_ = 0, stamp_ = 0;
    int width_ = 0, height_ = 0;
    int64_t since_ = 0;
    uint32_t scope_ = 0;
    bool established_ = false, attempted_ = false;
    Phase phase_ = Phase::Compatible;
    ClientSizeRequest current_{};
    ClientSizeSample sample_{};
};
} // namespace amcl::window
