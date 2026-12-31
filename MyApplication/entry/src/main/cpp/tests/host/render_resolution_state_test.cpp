// 验证生产几何事务的反例：旧请求/旧代次、实际尺寸不匹配、有限恢复、零面积与新资源。
// 不模拟GPU成功；configured与observe分别调用，保证请求数字不能自行获得图像资格。
#include "resolution_delivery.h"
#include "drawable_review.h"
#include "surface_input_gate_state.h"
#include <cstring>
#include <iostream>
#include <limits>

namespace {
int failures = 0;
void check(bool condition, const char* message) {
    if (!condition) { ++failures; std::cerr << "resolution state: " << message << '\n'; }
}
}

// 实际资格与实际分辨率策略交叉执行。故意在最终提交时撤销，检查旧观测不会扣新一轮额度。
static amcl::window::DrawableReview review;
static bool cancelDuringCommit = false;
static uint64_t readReview() { return review.read(); }
static int commitReview(uint64_t expected, uint32_t phase) {
    if (cancelDuringCommit) review.invalidate();
    return review.resolve(expected, phase) ? 1 : 0;
}
static void recheckSameSurface() {
    using namespace amcl::renderscale;
    AmclDrawableReviewV1 api{};
    api.read = readReview;
    api.resolve = commitReview;
    ResolutionState state;
    state.beginLaunch(1.0);
    state.displayChanged(2848, 1320);
    const auto rev = state.revision();
    check(state.configured(7, rev), "first logical target");
    const uint64_t before = review.read();
    check(CommitDrawable(state, api, before, 7, 2848, 1320, 1) == DeliveryResult::kConfirmed, "initial result");
    check(amclReviewOpen(review.read()), "first interactive mapping");
    check(review.invalidate() && state.recheck() && !state.recheck(), "repeated restore coalesces");
    check(state.revision() == rev && state.generation() == 7 && !state.hasConfirmedDrawable()
        && state.hasConfirmedDuringLaunch(), "same target, distinct current and historical evidence");
    check(CommitDrawable(state, api, before, 7, 2848, 1320, 1) == DeliveryResult::kIgnored, "old frame");
    check(CommitDrawable(state, api, review.read(), 7, 2848, 1320, 1) == DeliveryResult::kWaiting,
          "first transition cannot confirm earlier copy");
    const auto armed = review.read();
    check(CommitDrawable(state, api, armed, 7, 1320, 2848, 1) == DeliveryResult::kWaiting && state.attempts() == 1,
          "transposed drawable counted once");
    check(CommitDrawable(state, api, armed, 7, 1320, 2848, 1) == DeliveryResult::kIgnored && state.attempts() == 1,
          "duplicate result ignored");
    cancelDuringCommit = true;
    check(CommitDrawable(state, api, review.read(), 7, 2848, 1320, 1) == DeliveryResult::kIgnored
        && !state.hasConfirmedDrawable(), "withdraw during verification");
    cancelDuringCommit = false;
    check(CommitDrawable(state, api, review.read(), 7, 2848, 1320, 1) == DeliveryResult::kWaiting, "changes require redraw");
    check(CommitDrawable(state, api, review.read(), 7, 2848, 1320, 1) == DeliveryResult::kConfirmed,
          "fresh supported frame resumes");
    check(state.revision() == rev && !state.attempts(), "no synthetic resize or new player request");
    state.recheck();
    for (int i = 0; i < 30; ++i) state.observe(7, 0, 0, 0);
    check(state.needsEglRebuild() && state.configured(8, rev), "one permitted remedy");
    state.suspend();
    state.displayChanged(2848,1320);
    check(state.configured(9, state.revision()), "resume in same episode");
    for (int i = 0; i < 30; ++i) state.observe(9, 0, 0, 0);
    check(state.phase() == ResolutionPhase::kRestartRequired, "new surface cannot replenish already spent remedy");

    RecoveryDeadline limit;
    limit.observe(false, 100);
    check(!limit.elapsed(RecoveryDeadline::kTimeoutNs+100), "cold or background period excluded");
    limit.observe(true, 200);
    limit.observe(true, 2000);
    check(limit.elapsed(RecoveryDeadline::kTimeoutNs+200), "duplicate notifications never renew deadline");
    limit.observe(false, 3000);
    limit.observe(true, 5000);
    check(!limit.elapsed(RecoveryDeadline::kTimeoutNs+200), "real return gets a full time window");

    namespace gate = amcl::input::surface_gate;
    gate::State input;
    int component = 0, win = 0;
    check(gate::Activate(input, &component, &win, 11, 100), "input initialized");
    gate::SetGeometryPaused(input, true, 0);
    check(!gate::AcceptEventTimestamp(input, 11, 150), "closed during background");
    gate::SetGeometryPaused(input, false, 200);
    gate::SetGeometryPaused(input, false, 300);
    check(!gate::AcceptEventTimestamp(input, 11, 150) && !gate::AcceptEventTimestamp(input, 11, 200)
        && gate::AcceptEventTimestamp(input, 11, 201), "same generation rejects delayed input and admits first new tap");
}

// 生命周期没有排空凭据。重复/迟到/容量耗尽都不得触及正在使用的身份。
static void creationLifetime() {
    namespace gate = amcl::input::surface_gate;
    gate::State state;
    int win = 0, next = 0, component = 0;
    check(gate::Activate(state, &component, &win, 1, 1), "window one");
    check(gate::InspectCreation(state, &component, &win) == gate::Admission::Current, "duplicate create");
    check(gate::Activate(state, &component, &next, 2, 2), "different window");
    check(gate::InspectCreation(state, &component, &win) == gate::Admission::Retired &&
          gate::Accept(state, &component, &next, true) == 2 && !gate::AcceptComponentOnlyGeneration(state, 2),
          "stale target cannot retire a replacement or reopen tokenless events");
    gate::Invalidate(state);
    int identities[gate::State::kRetiredIdentityCapacity]{};
    for (size_t i = 2; i < gate::State::kRetiredIdentityCapacity; ++i) {
        check(gate::Activate(state, &component, identities+i, i+1, i+1), "new unique identity");
        if (i+1 == gate::State::kRetiredIdentityCapacity) {
            check(gate::InspectCreation(state, identities, &win) == gate::Admission::Exhausted &&
                  gate::Accept(state, &component, identities+i, true) == i+1, "reserve the final retirement");
        }
        gate::Invalidate(state);
    }
    check(!gate::RetiredCapacityRemaining(state) && !gate::CanActivate(state, identities, &next),
          "bounded history never evicts a live callback identity");
}

int main() {
    creationLifetime();
    recheckSameSurface();
    using namespace amcl::renderscale;
    ResolutionState state;
    state.beginLaunch(1.0);
    check(!state.hasConfirmedDuringLaunch(), "cold load has no runtime timeout eligibility");
    check(!state.virtualWindowManaged(), "native-only session preserves normal game window sizing");
    check(state.request(1.0, 2688, 1216), "native policy accepted");
    check(state.flags() == 1 && state.actualWidth() == 0, "request is not actual image");
    const auto initial = state.revision();
    check(!state.configured(0, initial), "zero generation cannot be committed");
    check(state.configured(3, initial), "configured publication accepted");
    check(state.flags() == 2 && state.actualWidth() == 0, "SET does not prove a drawable");
    check(!state.hasConfirmedDuringLaunch(), "producer/configuration before first frame is still cold load");
    check(!state.observe(2, 2688, 1216, 1), "old observation cannot confirm current geometry");
    check(state.observe(3, 2688, 1216, 1) && state.phase() == ResolutionPhase::kConfirmed, "EGL confirms native image");
    check(state.hasConfirmedDuringLaunch(), "matching actual starts runtime recovery eligibility");
    check(state.request(0.75, 2688, 1216), "75 percent requested");
    check(state.virtualWindowManaged(), "scaled session separates game size and physical host window");
    const auto first = state.revision();
    check(state.target().width == 2016 && state.target().height == 912, "phone target computed");
    check(state.request(0.75, 2688, 1216) && state.revision() == first, "same pending request is coalesced");
    check(state.request(0.5, 2688, 1216), "newest request replaces pending request");
    check(!state.configured(4, first) && state.flags() == 1, "old owner ACK cannot commit a newer request");
    check(state.configured(4, state.revision()), "latest request commits");
    check(!state.observe(3, 1344, 608, 2), "even matching pixels with old generation are rejected");
    check(state.observe(4, 1344, 608, 2) && state.actualWidth() == 1344, "Vulkan creation confirms actual extent");
    check(state.request(0.75, 2688, 1216) && state.configured(5, state.revision()), "next live transaction starts");
    for (uint32_t n = 0; n < ResolutionState::kMaxObservationAttempts; ++n) state.observe(5, 2688, 1216, 1);
    check(state.flags() == 1 && state.restoring() && state.target().scale == 0.5, "mismatch schedules only confirmed previous policy");
    check(state.desiredScale() == 0.75, "failed user intent remains visible while restoring");
    check(state.configured(6, state.revision()), "restore creates a new publication");
    check(state.phase() == ResolutionPhase::kRestoring, "restore is not success before actual confirmation");
    state.observe(6, 1344, 608, 1);
    check(state.phase() == ResolutionPhase::kRejected && state.actualWidth() == 1344, "rejected target reports confirmed restored image");
    const auto rejectedRevision = state.revision();
    state.displayChanged(2688, 1216);
    check(state.revision() == rejectedRevision && state.phase() == ResolutionPhase::kRejected, "duplicate platform callback cannot retry failed policy");
    state.request(0.75, 2688, 1216);
    state.configured(7, state.revision());
    for (uint32_t n = 0; n < ResolutionState::kMaxObservationAttempts; ++n) state.observe(7, 0, 0, 0);
    state.configured(8, state.revision());
    for (uint32_t n = 0; n < ResolutionState::kMaxObservationAttempts; ++n) state.observe(8, 0, 0, 0);
    check(state.phase() == ResolutionPhase::kRestartRequired && state.flags() == 0, "failed restore is terminal and bounded");
    // 原反例会在新的显示区域直接重新进入 pending，甚至接受新的 configured/observe。
    const auto failedRevision = state.revision();
    state.displayChanged(1216, 2688);
    check(!state.request(1.0, 1216, 2688) && !state.configured(9, failedRevision) &&
          !state.observe(9, 1216, 2688, 1), "cannot revive a fatal resolution failure within the same launch");
    state.rejected("late");
    state.nativeFallback(1216, 2688, "late");
    state.displayChanged(0, 0);
    state.suspend();
    check(state.hasConfirmedDuringLaunch(), "Home/surface suspension preserves runtime timeout eligibility only");
    check(state.generation() == 0 && state.actualWidth() == 0 && state.flags() == 0, "surface loss retires actual evidence");
    state.displayChanged(1216, 2688);
    check(state.phase() == ResolutionPhase::kRestartRequired && state.revision() == failedRevision &&
          !state.hasConfirmedDrawable(), "suspend and resize preserve fatal state");
    // 同样的旋转和恢复在下一局继续受支持。
    state.beginLaunch(0.75);
    state.displayChanged(1216, 2688);
    check(state.target().width == 912 && state.target().height == 2016, "new physical region recalculates the user policy");
    state.configured(9, state.revision());
    for (uint32_t n = 0; n < ResolutionState::kMaxObservationAttempts; ++n) state.observe(9, 1216, 2688, 1);
    check(!state.restoring() && state.needsEglRebuild() && state.target().width == 912 && state.target().height == 2016,
          "a new resource cannot borrow the old scale or surface; rebuild only its own current target");
    check(!state.configured(9, state.revision()) && state.configured(10, state.revision()),
          "same generation cannot certify a new surface");
    check(!state.observe(9, 912, 2016, 1), "retired drawable cannot complete the replacement");
    for (uint32_t n = 0; n < ResolutionState::kMaxObservationAttempts; ++n) state.observe(10, 1216, 2688, 1);
    check(state.phase() == ResolutionPhase::kRestartRequired && !state.flags(), "one failed rebuild is terminal");
    const auto revision = state.revision();
    check(!state.request(std::numeric_limits<double>::quiet_NaN(), 1216, 2688) && state.revision() == revision, "invalid request cannot change policy identity");
    state.beginLaunch(0.75);
    check(!state.hasConfirmedDuringLaunch(), "new launch clears prior runtime timeout eligibility");
    state.displayChanged(2688, 1216);
    state.nativeFallback(2688, 1216, "initial-geometry-rejected");
    state.configured(10, state.revision());
    check(state.desiredScale() == 0.75 && state.phase() == ResolutionPhase::kRestoring, "initial fallback preserves requested policy");
    state.observe(10, 2688, 1216, 1);
    check(state.phase() == ResolutionPhase::kRejected, "initial fallback reports actual native image without claiming target success");
    state.request(1.0, 2688, 1216);
    check(state.virtualWindowManaged(), "100 percent does not reinterpret old saved windowed game dimensions as physical");
    state.beginLaunch(1.0);
    check(!state.virtualWindowManaged(), "fresh native-only session releases the virtual window policy");
    // 桌面窗口到全屏，保持 100% 和 75% 两种比例。瞬时落后只等待，持续旧尺寸才换面。
    for (const double scale : {1.0, 0.75}) {
        state.beginLaunch(scale);
        state.displayChanged(1600, 900);
        check(state.configured(1, state.revision()), "windowed publication");
        const auto old = state.applied();
        state.observe(1, old.width, old.height, 1);
        state.displayChanged(2560, 1600);
        check(state.configured(2, state.revision()), "fullscreen publication");
        const auto target = state.applied();
        for (uint32_t n = 1; n < ResolutionState::kMaxObservationAttempts; ++n)
            state.observe(2, old.width, old.height, 1);
        check(!state.needsEglRebuild() && state.flags() == 2 && state.attempts() == 29, "resize has a grace period");
        auto caughtUp = state;
        caughtUp.observe(2, target.width, target.height, 1);
        check(caughtUp.phase() == ResolutionPhase::kConfirmed && !caughtUp.flags(), "late resize avoids surgery");
        state.observe(2, old.width, old.height, 1);
        check(state.needsEglRebuild() && !state.restoring() && state.target().scale == scale &&
              state.target().width == target.width && state.target().height == target.height, "retry the actual new area");
        const auto pendingRevision = state.revision();
        state.displayChanged(2560, 1600);
        check(state.revision() == pendingRevision && state.needsEglRebuild(), "duplicate rect keeps one recovery");
        auto superseded = state;
        superseded.displayChanged(1920, 1080);
        check(!superseded.needsEglRebuild() && !superseded.configured(3, pendingRevision),
              "new geometry supersedes a pending rebuild");
        check(state.configured(3, pendingRevision) && !state.hasConfirmedDrawable(), "rebind alone is not success");
        check(!state.observe(2, target.width, target.height, 1), "old generation cannot unlock input");
        check(state.observe(3, target.width, target.height, 1) && state.phase() == ResolutionPhase::kConfirmed &&
              state.hasConfirmedDrawable() && !std::strlen(state.reason()), "new surface confirms the requested scale");
    }
    // 首次窗口直达全屏也可能遇到旧尺寸。查询失败和 Vulkan 创建事件分别处理。
    state.beginLaunch(1.0);
    state.displayChanged(2688, 1216);
    state.configured(1, state.revision());
    auto vk = state;
    for (uint32_t i = 0; i < ResolutionState::kMaxObservationAttempts; ++i) {
        state.observe(1, 0, 0, 0);
        vk.observe(1, 1216, 2688, 2);
    }
    check(state.needsEglRebuild() && !state.hasConfirmedDuringLaunch(), "cold EGL failure requests one new surface");
    check(!vk.needsEglRebuild() && vk.phase() == ResolutionPhase::kRestartRequired, "never replace a game Vulkan surface");
    state.rejected("renewal-denied");
    check(!state.flags() && state.phase() == ResolutionPhase::kRestartRequired, "rejected renewal cannot loop");
    if (!failures) std::cout << "render_resolution_state_test: OK\n";
    return failures ? 1 : 0;
}
