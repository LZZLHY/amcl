#pragma once
#include "drawable_review_abi.h"
#include <atomic>
#include <array>
#include <cstdint>

namespace amcl::window {

/**
 * 一个原子字只回答“这一轮是否还能放行”。不包含地址，不保护对象寿命。
 * 高 56 位单调递增，低 6 个计数位只用于变化期。持有端始终使用原宿主的函数表。
 */
class DrawableReview final {
public:
    static_assert(std::atomic<uint64_t>::is_always_lock_free, "Window review needs lock-free 64-bit loads");
    explicit DrawableReview(uint64_t serial = 1) :
        state_(serial && serial <= UINT64_MAX / AMCL_REVIEW_SERIAL
            ? serial * AMCL_REVIEW_SERIAL : static_cast<uint64_t>(AMCL_REVIEW_TERMINAL)) {
        for (auto& slot : pending_) slot.store(0, std::memory_order_relaxed);
    }

    uint64_t read() const { return state_.load(std::memory_order_acquire); }

    /** 不等待其它锁，可从当前生产者的锁域撤销。传入旧身份不能影响已经替换的窗口。 */
    bool invalidate(uint64_t expected = 0) {
        auto value = read();
        while (!terminal(value) && (!expected || expected == value)) {
            if (replace(value, advance(value, holds(value)))) return true;
        }
        return false;
    }

    /** 只有已核齐的同一次操作能消费观测。未匹配或过期不会刷新次数与时限。 */
    bool resolve(uint64_t observed, uint32_t phase) {
        if (!amclReviewWaiting(observed) || phase > AMCL_REVIEW_TERMINAL) return false;
        const auto next = phase == AMCL_REVIEW_TERMINAL ? static_cast<uint64_t>(AMCL_REVIEW_TERMINAL)
                                                       : advance(observed, phase);
        return replace(observed, next) && (phase == AMCL_REVIEW_TERMINAL || !terminal(next));
    }

    /** 登记在修改实际状态之前完成。每个异步工作只有一个归还槽，重复/过期归还无效。 */
    uint64_t begin() {
        auto value = read();
        while (!terminal(value)) {
            const auto count = holds(value);
            const auto target = count == kMaxHolds ? static_cast<uint64_t>(AMCL_REVIEW_TERMINAL)
                                                   : advance(value, count + AMCL_REVIEW_HOLD);
            if (!replace(value, target)) continue;
            if (terminal(target)) return 0;
            for (auto& slot : pending_) {
                uint64_t empty = 0;
                if (slot.compare_exchange_strong(empty, target, std::memory_order_acq_rel)) return target;
            }
            // 并发领取和归还可能越过一次遍历。没有安全位置时保持关闭，禁止伪造归还。
            state_.store(AMCL_REVIEW_TERMINAL, std::memory_order_release);
            return 0;
        }
        return 0;
    }

    bool end(uint64_t ticket) {
        if (!ticket) return false;
        for (auto& slot : pending_) {
            if (slot.load(std::memory_order_acquire) != ticket) continue;
            uint64_t expected = ticket;
            if (!slot.compare_exchange_strong(expected, 0, std::memory_order_acq_rel)) continue;
            auto value = read();
            while (!terminal(value) && holds(value)) {
                if (replace(value, value - AMCL_REVIEW_HOLD)) return true;
            }
            return false;
        }
        return false;
    }

    /** 宿主内部同步变更占用原资源锁，直接在提交前撤销即可。锁外异步变更才借用槽位。 */
    void retire() { state_.store(AMCL_REVIEW_TERMINAL, std::memory_order_release); }

private:
    static constexpr uint64_t kMaxHolds = AMCL_REVIEW_SERIAL - AMCL_REVIEW_HOLD;
    static bool terminal(uint64_t v) { return (v & AMCL_REVIEW_PHASE_MASK) == AMCL_REVIEW_TERMINAL; }
    static uint64_t holds(uint64_t v) { return v & kMaxHolds; }
    static uint64_t advance(uint64_t v, uint64_t low) {
        const uint64_t serial = v & ~uint64_t(AMCL_REVIEW_SERIAL - 1u);
        return serial > UINT64_MAX - AMCL_REVIEW_SERIAL ? uint64_t(AMCL_REVIEW_TERMINAL)
                                                        : serial + AMCL_REVIEW_SERIAL + low;
    }
    bool replace(uint64_t& old, uint64_t next) {
        return state_.compare_exchange_strong(old, next, std::memory_order_acq_rel, std::memory_order_acquire);
    }
    std::atomic<uint64_t> state_;
    std::array<std::atomic<uint64_t>, kMaxHolds / AMCL_REVIEW_HOLD> pending_{};
};

} // namespace amcl::window
