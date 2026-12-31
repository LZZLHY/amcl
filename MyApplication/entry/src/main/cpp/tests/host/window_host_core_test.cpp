#include "../../platform/window_host_core.h"
#include <chrono>
#include <future>
#include <iostream>
#include <map>
#include <string>
#include <vector>

using amcl::window::NativeReferenceDriver;
using amcl::window::WindowHostCore;
namespace {
int failures = 0;
void check(bool value, const char* message) { if (!value) { ++failures; std::cerr << message << '\n'; } }
struct NativeDriver {
    std::map<void*, int> references;
    std::vector<std::string> events;
    bool failReference = false;
    bool failUnreference = false;
    static int reference(void* window, void* context) {
        auto& self = *static_cast<NativeDriver*>(context);
        self.events.push_back("reference");
        if (self.failReference) return -1;
        ++self.references[window];
        return 0;
    }
    static int unreference(void* window, void* context) {
        auto& self = *static_cast<NativeDriver*>(context);
        self.events.push_back("unreference");
        if (self.failUnreference) return -1;
        check(self.references[window] > 0, "native unreference requires a live reference");
        --self.references[window];
        return 0;
    }
    // 驱动只剩引用/解引用两项：快照不再镜像到环境变量（I27-05），事件序列里也不再有 snapshot-env。
    NativeReferenceDriver api() { return {reference, unreference, this}; }
};
void lifetimeAndFailures() {
    NativeDriver driver;
    WindowHostCore core(driver.api());
    void* a = reinterpret_cast<void*>(0x1234);
    void* b = reinterpret_cast<void*>(0x5678);
    void* leased = nullptr;
    int width = 0, height = 0;
    uint64_t generation = 0;
    check(core.peekGeneration() == 0 && core.peekState() == AMCL_NATIVE_WINDOW_PUBLICATION_UNPUBLISHED, "initial state unpublished");
    check(core.publish(a, 640, 480) == 1 && driver.references[a] == 1, "publisher owns one real native reference");
    check(core.acquire(nullptr, 0, &leased, &width, &height, &generation) == 1, "render lease acquisition");
    check(leased == a && generation == 1 && width == 640 && height == 480 && driver.references[a] == 2, "coherent acquired snapshot");
    check(core.acquire(a, 1, &leased, &width, &height, &generation) == 2 && driver.references[a] == 2, "retained epoch does not add a native reference");
    uint64_t token = 0, competing = 0;
    check(core.claimPresentation(a, 1, 1, &token) == 1 && token != 0, "OpenGL presentation claim");
    check(core.claimPresentation(a, 1, 2, &competing) == 0 && competing == 0, "Vulkan cannot claim occupied presenter");
    check(core.updateSize(a, 1, 0, 0) == 2, "invalid size becomes suspended epoch");
    check(core.peekState() == AMCL_NATIVE_WINDOW_PUBLICATION_SUSPENDED && core.acquire(nullptr, 0, &leased, &width, &height, &generation) == 0,
        "suspended publication cannot lend a renderable native window");
    check(core.beginInputPublication(&width, &height, &generation) == 0, "suspended input publication fails closed");
    check(core.updateSize(a, 2, 800, 600) == 3 && core.movePresentation(token, a, 3) == 1, "same pointer revives under a new epoch");
    check(core.clear(a, 1) == 0 && driver.references[a] == 2, "stale callback cannot clear revived window");
    driver.failReference = true;
    check(core.publish(b, 900, 700) == 0 && core.peekGeneration() == 3 && core.snapshot().nativeWindow == a, "failed reference leaves prior publication untouched");
    driver.failReference = false;
    check(core.publish(b, 900, 700) == 4 && driver.references[a] == 1 && driver.references[b] == 1, "replacement retires only publisher's old reference");
    check(core.claimPresentation(b, 4, 2, &competing) == 0, "replacement does not steal outstanding presentation token");
    check(core.acquire(nullptr, 0, &leased, &width, &height, &generation) == 1 && leased == b, "new epoch render lease");
    check(core.movePresentation(token, b, 4) == 1, "old owner can atomically move after its resource retirement");
    check(core.releasePresentation(token) == 1 && core.releasePresentation(token) == 0, "stale token cannot release twice");
    driver.failUnreference = true;
    core.release(a);
    check(core.stats().pendingRetirements == 1 && driver.references[a] == 1, "failed driver release remains owned by retirement ledger");
    core.release(a);
    check(core.stats().rejectedReleases == 1 && core.stats().pendingRetirements == 1, "duplicate release cannot manufacture another unreference");
    check(core.clear(b, 4) == 5 && driver.references[b] == 2 && core.stats().pendingRetirements == 2, "failed cleared publication reference remains owned");
    core.release(b);
    check(core.stats().pendingRetirements == 3 && core.stats().liveLeases == 0, "all failed native releases have explicit owners");
    driver.failUnreference = false;
    check(core.retryRetiredReferences() && driver.references[a] == 0 && driver.references[b] == 0, "retirement retry releases every actual native reference exactly once");
    check(core.stats().pendingRetirements == 0 && core.stats().livePresentationToken == 0, "complete teardown leaves no pending ownership");
    NativeDriver exhaustedDriver;
    WindowHostCore exhausted(exhaustedDriver.api(), UINT64_MAX);
    check(exhausted.publish(a, 1, 1) == 0 && exhaustedDriver.events.empty(), "generation exhaustion has no driver side effects");
}
struct CommitContext {
    WindowHostCore* core;
    NativeDriver* driver;
    std::promise<void>* entered;
    std::shared_future<void>* release;
    static void beforeCommit(const AmclWindowHostSnapshot* snapshot, void* opaque) {
        auto& self = *static_cast<CommitContext*>(opaque);
        self.driver->events.push_back("input-commit");
        check(snapshot->generation == 2 && self.core->peekGeneration() == 1, "input publisher runs before generation commit");
        self.entered->set_value();
        self.release->wait();
    }
};
void inputTransactionOrder() {
    NativeDriver driver;
    WindowHostCore core(driver.api());
    void* a = reinterpret_cast<void*>(0x1234);
    void* b = reinterpret_cast<void*>(0x5678);
    check(core.publish(a, 640, 480) == 1, "input ordering initial publication");
    int width = 0, height = 0;
    uint64_t generation = 0;
    check(core.beginInputPublication(&width, &height, &generation) == 1, "input holds a shared publication lock");
    std::promise<void> writerStarted;
    auto writerStartedFuture = writerStarted.get_future();
    auto writer = std::async(std::launch::async, [&] {
        writerStarted.set_value();
        return core.updateSize(a, 1, 800, 600);
    });
    writerStartedFuture.wait();
    check(writer.wait_for(std::chrono::milliseconds(30)) == std::future_status::timeout, "host cannot publish a new epoch during old input callback");
    core.endInputPublication();
    check(writer.get() == 2, "queued metadata publication completes after input release");
    check(core.clear(a, 2) == 3, "first transaction cleanup");

    NativeDriver secondDriver;
    WindowHostCore second(secondDriver.api());
    check(second.publish(a, 640, 480) == 1, "callback ordering initial publication");
    secondDriver.events.clear();
    std::promise<void> callbackEntered, callbackRelease;
    auto entered = callbackEntered.get_future();
    auto release = callbackRelease.get_future().share();
    CommitContext context{&second, &secondDriver, &callbackEntered, &release};
    auto publisher = std::async(std::launch::async, [&] { return second.publish(b, 900, 700, CommitContext::beforeCommit, &context); });
    entered.wait();
    auto consumer = std::async(std::launch::async, [&] {
        const int acquired = second.beginInputPublication(&width, &height, &generation);
        if (acquired) second.endInputPublication();
        return acquired;
    });
    check(consumer.wait_for(std::chrono::milliseconds(30)) == std::future_status::timeout, "new input cannot pass the unfinished publisher callback");
    callbackRelease.set_value();
    check(publisher.get() == 2 && consumer.get() == 1 && generation == 2 && width == 900 && height == 700, "first admitted callback sees completed new epoch");
    check(secondDriver.events == std::vector<std::string>({"reference", "input-commit", "unreference"}),
        "publication preserves reference, input callback, old unreference order");
    check(second.clear(b, 2) == 3 && secondDriver.references[a] == 0 && secondDriver.references[b] == 0, "callback transaction references cleaned");
}
}
// 正例允许连续尺寸变化；同指针 clear→publish 和零尺寸暂停都必须改变资源身份。
void resourceEpochs() {
    NativeDriver driver; WindowHostCore core(driver.api());
    void* window = reinterpret_cast<void*>(0x9876);
    AmclNativeWindowIdentityV1 first{sizeof(first), 1u, nullptr, 0, 0, 0, 0, 0};
    check(core.publish(window, 640, 480) == 1, "identity initial publication");
    check(core.acquireIdentity(nullptr, 0, &first) == 1 && first.resourceEpoch == 1, "atomic identity acquisition");
    uint64_t token = 0;
    check(core.claimPresentation(window, 1, 1, &token) == 1, "identity presenter claim");
    check(core.updateSize(window, 1, 800, 600) == 2, "geometry publication");
    AmclNativeWindowIdentityV1 next{sizeof(next), 1u, nullptr, 0, 0, 0, 0, 0};
    check(core.acquireIdentity(nullptr, 0, &next) == 1 && next.resourceEpoch == first.resourceEpoch &&
        next.geometryEpoch == 2 && next.width == 800, "geometry does not replace resource epoch");
    check(core.movePresentationGeometry(token, window, 1, 2, first.resourceEpoch) == 1, "geometry token commit");
    core.release(window);
    check(core.clear(window, 2) == 3 && core.publish(window, 900, 600) == 4, "same pointer is republished");
    check(!core.movePresentationGeometry(token, window, 2, 4, first.resourceEpoch), "missed clear cannot preserve stale surface");
    check(core.acquireIdentity(nullptr, 0, &next) == 1 && next.resourceEpoch == 4, "replacement has independent identity");
    core.release(window);
    check(core.updateSize(window, 4, 0, 0) == 5 && core.updateSize(window, 5, 900, 600) == 6, "zero size pause resumes");
    check(!core.movePresentationGeometry(token, window, 2, 6, 4), "missed zero-size pause forces retirement");
    check(core.releasePresentation(token) == 1, "identity token retired");
    core.release(window);
    check(core.clear(window, 6) == 7 && driver.references[window] == 0, "identity test reference balance");
}

// 配置资格不代表GPU资源可沿用：正常尺寸变化/零面积恢复可到owner安全点，
// 但clear后同地址重发、其他owner token和其他window都不能修改当前窗口。
void geometryCheckpointIdentity() {
    NativeDriver driver;
    WindowHostCore core(driver.api());
    void* window = reinterpret_cast<void*>(0x4321);
    uint64_t token = 0;
    check(core.publish(window, 2688, 1216) == 1, "geometry checkpoint initial publication");
    check(core.claimPresentation(window, 1, 1, &token) == 1, "geometry checkpoint owner claim");
    check(core.matchesPresentation(window, 1, token), "current drawable observation identity accepted");
    check(core.geometryCheckpointGeneration(window, 1, token + 1) == 0, "foreign owner cannot configure geometry");
    check(core.updateSize(window, 1, 0, 0) == 2, "zero geometry suspends");
    check(core.geometryCheckpointGeneration(window, 1, token) == 0, "suspended publication is not ready for configure");
    check(core.updateSize(window, 2, 2688, 1216) == 3, "resume announces last configured size");
    check(core.geometryCheckpointGeneration(window, 1, token) == 3, "same native object permits owner-safe configure after zero size");
    check(!core.matchesPresentation(window, 1, token), "old drawable generation cannot confirm resumed resources");
    check(!core.movePresentationGeometry(token, window, 1, 3, 1), "configuration authorization does not prove GPU continuity");
    check(core.clear(window, 3) == 4 && core.publish(window, 2688, 1216) == 5, "same-address replacement");
    check(core.geometryCheckpointGeneration(window, 1, token) == 0, "missed clear cannot configure replacement");
    check(core.releasePresentation(token) == 1, "old owner retires");
    core.clear(window, 5);
}

// 用真实发布账本验证SDL请求不能跨原生窗口资源身份，也不会被旧窗口Stop撤销。
void presentedTextInputDemand() {
    NativeDriver driver;
    WindowHostCore core(driver.api());
    void* window = reinterpret_cast<void*>(0x4321);
    void* foreign = reinterpret_cast<void*>(0x5678);
    bool changed = true;
    check(core.textInputDemandIdentity() == 0, "unpublished window has no demand");
    check(core.publish(window, 800, 600, nullptr, nullptr, &changed) == 1 && !changed, "initial empty publication");
    check(!core.setTextInputDemand(foreign, 1, 3, 1, &changed) && !changed, "foreign window refused without wake");
    check(core.setTextInputDemand(window, 1, 3, 1, &changed) && changed, "focused SDL A needs text");
    const auto first = core.textInputDemandIdentity();
    check(first != 0, "first demand receives an identity");
    check(core.setTextInputDemand(window, 1, 3, 1, &changed) && !changed &&
          core.textInputDemandIdentity() == first, "same generation's duplicate request is idempotent");
    check(core.updateSize(window, 1, 900, 600, &changed) == 2 && changed &&
          core.textInputDemandIdentity() == 0, "same-object resize retires A and requests a wake");
    check(!core.setTextInputDemand(window, 1, 3, 0, &changed) && !changed, "late A Stop rejected by original generation");
    check(core.setTextInputDemand(window, 2, 4, 0, &changed) && !changed &&
          core.textInputDemandIdentity() == 0, "focused B does not inherit A after resize");
    check(core.setTextInputDemand(window, 2, 4, 1, &changed) && changed, "new generation may request text");
    const auto second = core.textInputDemandIdentity();
    check(second > first && core.setTextInputDemand(window, 2, 3, 0, &changed) && !changed &&
          core.textInputDemandIdentity() == second, "other SDL window cannot clear current request");
    check(core.setTextInputDemand(window, 2, 4, 0, &changed) && changed && core.textInputDemandIdentity() == 0,
          "current SDL stop clears demand");
    check(core.setTextInputDemand(window, 2, 4, 1, &changed) && changed && core.textInputDemandIdentity() > second,
          "stop and restart in one event-loop turn still creates a new identity");
    check(core.setTextInputDemand(window, 2, 5, 1, &changed) && changed, "new SDL window rotates identity while active");
    check(core.clear(window, 2, &changed) == 3 && changed && core.textInputDemandIdentity() == 0,
          "native retirement clears projection and requests a wake");
    check(core.publish(window, 800, 600, nullptr, nullptr, &changed) == 4 && !changed &&
          core.textInputDemandIdentity() == 0, "same-address resource does not inherit demand");
    check(!core.setTextInputDemand(window, 2, 4, 1, &changed) && !changed, "late old SDL start rejected");
    core.clear(window, 4);
}

// 真正的写入边缘与SDL切换串行；A出锁前完成原命令，B生效后再来就根本不调用原命令。
void scopedTextCommandInterleaving() {
    NativeDriver driver;
    WindowHostCore core(driver.api());
    void* window = reinterpret_cast<void*>(0xcafe);
    check(core.publish(window, 800, 600) == 1 && core.setTextInputDemand(window, 1, 10, 1) == 1,
          "A starts on the presented window");
    const uint64_t a = core.textInputDemandIdentity();
    struct Command {
        std::promise<void> entered;
        std::shared_future<void> release;
        static int execute(void* context) {
            auto* self = static_cast<Command*>(context);
            self->entered.set_value();
            self->release.wait();
            return 1;
        }
    } work;
    std::promise<void> release;
    work.release = release.get_future().share();
    auto entered = work.entered.get_future();
    auto submit = std::async(std::launch::async, [&] { return core.runTextInputCommand(a, Command::execute, &work); });
    entered.wait();
    std::promise<void> switching;
    auto switchingStarted = switching.get_future();
    auto rebind = std::async(std::launch::async, [&] {
        switching.set_value();
        return core.setTextInputDemand(window, 1, 10, 0) && core.setTextInputDemand(window, 1, 10, 1);
    });
    switchingStarted.wait();
    check(rebind.wait_for(std::chrono::milliseconds(30)) == std::future_status::timeout,
          "Stop/Start cannot cross a verified native write");
    release.set_value();
    check(submit.get() == 1 && rebind.get(), "A publishes before the new demand");
    const uint64_t b = core.textInputDemandIdentity();
    check(b > a && core.runTextInputCommand(a, Command::execute, &work) == 0,
          "old A write cannot run after same-window B starts");
    check(core.runTextInputCommand(b, +[](void*) -> int { return 1; }, nullptr) == 1,
          "current B can write");
    core.clear(window, 1);
}

// 使用真实所有者。在读保护仍持有时转交呈现权，原版只比较发布代次会误认首图。
static void reviewPublication() {
    using amcl::window::DrawableReview;
    NativeDriver native;
    WindowHostCore core(native.api());
    int identity = 0;
    void* window = &identity;
    uint64_t generation = core.publish(window, 160, 90), token = 0;
    auto& gate = core.review();
    check(generation != 0 && core.claimPresentation(window, generation, 1, &token), "owner acquired");
    const auto first = gate.read();
    uint32_t logicalWidth = 0, logicalHeight = 0;
    check(core.windowTarget(window, &logicalWidth, &logicalHeight) == generation &&
          logicalWidth == 160 && logicalHeight == 90, "provider receives applied logical extent");
    check(!core.windowTarget(&generation, &logicalWidth, &logicalHeight) && !logicalWidth && !logicalHeight,
          "foreign window has no borrowed target");
    check(!core.beginWindowChange(window, generation + 1) && gate.read() == first, "stale rebuild is harmless");
    int width = 0, height = 0;
    uint64_t protectedGeneration = 0;
    check(core.beginInputPublication(&width, &height, &protectedGeneration) == 1, "metadata held");
    const auto retiredToken = token;
    auto transfer = std::async(std::launch::async, [&] {
        if (!core.releasePresentation(retiredToken)) return false;
        return core.claimPresentation(window, generation, 1, &token) == 1;
    });
    check(transfer.get() && token != retiredToken && core.peekGeneration() == protectedGeneration, "lease transfer");
    core.endInputPublication();
    check(!gate.resolve(first, AMCL_REVIEW_OPEN), "old result after same-window handoff refused");
    const auto next = gate.read();
    check(!core.releasePresentation(retiredToken) && gate.read() == next, "stale release cannot revoke replacement");
    check(gate.resolve(next, AMCL_REVIEW_OPEN) && amclReviewOpen(gate.read()), "new owner can confirm");
    uint64_t x = gate.begin(), y = gate.begin();
    check(x && y && x != y && !amclReviewWaiting(gate.read()), "overlapping changes registered");
    check(gate.end(y) && !gate.end(y) && !gate.resolve(gate.read(), AMCL_REVIEW_OPEN), "last change cannot finish first");
    check(gate.end(x) && amclReviewWaiting(gate.read()), "changes complete, revalidation pending");
    auto expected = gate.read();
    check(core.updateSize(window, generation, 240, 135) == 2, "resize");
    check(!gate.resolve(expected, AMCL_REVIEW_OPEN), "check and publish cannot straddle resize");
    check(core.movePresentationGeometry(token, window, 1, 2, 1) == 1, "geometry owner follows live resource");
    check(core.windowTarget(window, &logicalWidth, &logicalHeight) == 2 &&
          logicalWidth == 240 && logicalHeight == 135, "provider observes actual replacement");
    check(gate.resolve(gate.read(), AMCL_REVIEW_OPEN), "second review opened");
    const auto rebuild = core.beginWindowChange(window, 2);
    check(rebuild && !amclReviewOpen(gate.read()) && gate.end(rebuild) &&
          gate.resolve(gate.read(), AMCL_REVIEW_OPEN), "provider invalidates before changing its target");
    expected = gate.read();
    check(core.clear(window, 2) == 3 && !amclReviewOpen(gate.read()), "retirement closes input immediately");
    check(!gate.invalidate(expected), "late observer cannot invalidate subsequent review");
    check(core.releasePresentation(token) && native.references[window] == 0, "all references returned");
    DrawableReview ceiling(UINT64_MAX / AMCL_REVIEW_SERIAL);
    check(!ceiling.resolve(ceiling.read(), AMCL_REVIEW_OPEN) && ceiling.read() == AMCL_REVIEW_TERMINAL,
          "exhaustion cannot wrap back to an early review");
    DrawableReview slots;
    for (unsigned n = 0; n < 63; ++n) check(slots.begin() != 0, "work admitted");
    check(!slots.begin() && !slots.end(x) && slots.read() == AMCL_REVIEW_TERMINAL, "capacity exhaustion remains closed");
    AmclNativeWindowLeaseBrokerV2 prefix{};
    prefix.abiVersion = 2;
    prefix.structSize = offsetof(AmclNativeWindowLeaseBrokerV2, drawableReview);
    prefix.drawableReview = reinterpret_cast<const AmclDrawableReviewV1*>(1);
    check(!amclWindowReviewFor(&prefix), "short V2 does not inspect a nonexistent tail");
}

int main() {
    reviewPublication();
    scopedTextCommandInterleaving();
    presentedTextInputDemand();
    geometryCheckpointIdentity();
    lifetimeAndFailures();
    inputTransactionOrder();
    resourceEpochs();
    if (!failures) std::cout << "window_host_core_test PASS\n";
    return failures ? 1 : 0;
}
