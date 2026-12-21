#include "SDL_amclpresentation.h"
#include "amcl_presentation_owner.h"
#include "amcl_native_window_lease_broker_abi.h"
#include <cstdlib>
#include <iostream>
#include <string>
#include <vector>
#include <cstdint>

static_assert(sizeof(AMCL_NativeWindowLeaseBrokerV2) == sizeof(AmclNativeWindowLeaseBrokerV2),
    "SDL private broker size must match the host ABI");
static_assert(offsetof(AMCL_NativeWindowLeaseBrokerV2, acquire) == offsetof(AmclNativeWindowLeaseBrokerV2, acquire),
    "SDL acquire prefix must match the host ABI");
static_assert(offsetof(AMCL_NativeWindowLeaseBrokerV2, peekState) == offsetof(AmclNativeWindowLeaseBrokerV2, peekState),
    "SDL peek prefix must match the host ABI");
static_assert(offsetof(AMCL_NativeWindowLeaseBrokerV2, claimPresentation) == offsetof(AmclNativeWindowLeaseBrokerV2, claimPresentation),
    "SDL presentation tail must match the host ABI");
static_assert(offsetof(AMCL_NativeWindowLeaseBrokerV2, releasePresentation) == offsetof(AmclNativeWindowLeaseBrokerV2, releasePresentation),
    "SDL presentation release offset must match the host ABI");
// SDL 0022 起从 broker 读输入前台位：私有镜像的尾部偏移必须与宿主 ABI 完全一致，
// 否则 SDL 会把相邻函数指针当作前台 peek 调用。
static_assert(offsetof(AMCL_NativeWindowLeaseBrokerV2, peekInputForeground) == offsetof(AmclNativeWindowLeaseBrokerV2, peekInputForeground),
    "SDL input-foreground tail offset must match the host ABI");
static_assert(AMCL_INPUT_FOREGROUND_BROKER_SIZE == AMCL_NATIVE_WINDOW_LEASE_BROKER_V2_INPUT_FOREGROUND_SIZE,
    "SDL input-foreground size guard must match the host ABI");
// 0029的三个函数指针跨DSO使用，逐字段核验实际完整series生成头与宿主声明的偏移。
static_assert(offsetof(AMCL_NativeWindowLeaseBrokerV2, geometryWorkFlags) == offsetof(AmclNativeWindowLeaseBrokerV2, geometryWorkFlags));
static_assert(offsetof(AMCL_NativeWindowLeaseBrokerV2, geometryCheckpoint) == offsetof(AmclNativeWindowLeaseBrokerV2, geometryCheckpoint));
static_assert(offsetof(AMCL_NativeWindowLeaseBrokerV2, observeDrawable) == offsetof(AmclNativeWindowLeaseBrokerV2, observeDrawable));
static_assert(offsetof(AMCL_NativeWindowLeaseBrokerV2, matchesPresentationIdentity) == offsetof(AmclNativeWindowLeaseBrokerV2, matchesPresentationIdentity));

namespace {
AmclPresentationOwner hostOwner;
void* publishedWindow = nullptr;
uint64_t publishedGeneration = 1;
uint64_t resourceEpoch = 1;
int identityReferences = 0;
uint32_t publishedState = 1;
bool failCreate = false;
bool failDestroy = false;
bool failMove = false;
uintptr_t nextSurface = 100;
std::vector<std::string> events;
unsigned createCalls = 0;
unsigned destroyCalls = 0;
uint32_t geometryFlags = 0;
unsigned geometryCalls = 0, observationCalls = 0;
int failures = 0;
void check(bool condition, const char* message) {
    if (!condition) { ++failures; std::cerr << "FAIL " << message << '\n'; }
}
// 仅替换宿主回调，SDL资格检查及参数转发执行完整有序补丁生成的生产函数。
uint32_t workFlags() { return geometryFlags; }
int checkpoint(void* window, uint64_t generation, uint64_t token) {
    check(window == publishedWindow && generation == publishedGeneration && token == hostOwner.token(), "checkpoint forwards original owner");
    ++geometryCalls;
    return 1;
}
void observe(void* window, uint64_t generation, uint64_t token, int width, int height, uint32_t source) {
    check(window == publishedWindow && generation == publishedGeneration && token == hostOwner.token(), "observation forwards original owner");
    check(width == 600 && height == 450 && source == 1u, "observation forwards actual dimensions and source");
    ++observationCalls;
}
uint64_t peekGeneration() { return publishedGeneration; }
uint32_t peekState() { return publishedState; }
int claim(void* window, uint64_t generation, uint32_t api, uint64_t* token) {
    events.push_back("claim");
    *token = 0;
    if (window != publishedWindow || generation != publishedGeneration || publishedState != 1) return 0;
    return hostOwner.claim(window, generation, api, *token) ? 1 : 0;
}
int move(uint64_t token, void* window, uint64_t generation) {
    events.push_back("move");
    if (failMove || window != publishedWindow || generation != publishedGeneration) return 0;
    return hostOwner.move(token, window, generation) ? 1 : 0;
}
int release(uint64_t token) {
    events.push_back("release");
    return hostOwner.release(token) ? 1 : 0;
}
// 只模拟宿主系统边界；SDL 的 identity 校验和 token 决策由真实生成 header 执行。
int acquireIdentity(void*, uint64_t, AMCL_NativeWindowIdentityV1* out) {
    if (publishedState != 1) return 0;
    out->nativeWindow = publishedWindow; out->generation = publishedGeneration;
    out->resourceEpoch = resourceEpoch; out->geometryEpoch = publishedGeneration;
    out->width = 800; out->height = 600; ++identityReferences; return 1;
}
void releaseIdentity(void*) { --identityReferences; }
int moveGeometry(uint64_t token, void* window, uint64_t previous, uint64_t next, uint64_t resource) {
    if (!resource || resource != resourceEpoch || previous != hostOwner.generation()) return 0;
    return move(token, window, next);
}
void* create(void*, void*) {
    events.push_back("create");
    ++createCalls;
    return failCreate ? nullptr : reinterpret_cast<void*>(++nextSurface);
}
bool destroy(void*, void*) {
    events.push_back("destroy");
    ++destroyCalls;
    return !failDestroy;
}
AMCL_NativeWindowLeaseBrokerV2 broker{
    2, sizeof(AMCL_NativeWindowLeaseBrokerV2), nullptr, releaseIdentity, nullptr, nullptr,
    peekGeneration, peekState, claim, move, release, acquireIdentity, moveGeometry
};
int windows[4]{};
void reset() {
    hostOwner = AmclPresentationOwner{};
    publishedWindow = &windows[0]; publishedGeneration = 1; publishedState = 1;
    resourceEpoch = 1; check(identityReferences == 0, "identity query references balanced");
    failCreate = failDestroy = failMove = false;
    events.clear(); createCalls = destroyCalls = 0;
}
void publish(unsigned index, uint64_t generation) {
    publishedWindow = &windows[index]; publishedGeneration = generation; resourceEpoch = generation;
}
void* make(AMCL_PresentationOwner& owner) {
    return AMCL_PresentationCreate(&owner, &broker, publishedWindow, publishedGeneration, nullptr, create);
}
bool retire(AMCL_PresentationOwner& owner, void* surface) {
    return AMCL_PresentationRetire(&owner, surface, nullptr, destroy);
}
}
int main() {
    reset();
    // 缺尾部/空owner/稳态均不能调用；只有明确工作位才转发一次原token与真实观测。
    broker.geometryWorkFlags = workFlags;
    broker.geometryCheckpoint = checkpoint;
    broker.observeDrawable = observe;
    AMCL_PresentationOwner geometryOwner{};
    auto* geometrySurface = make(geometryOwner);
    check(geometrySurface != nullptr, "geometry fixture has a real tracked resource");
    check(AMCL_PresentationGeometryFlags(nullptr) == 0, "empty owner refuses geometry");
    geometryFlags = 3u;
    const auto fullSize = broker.structSize;
    broker.structSize = AMCL_INPUT_FOREGROUND_BROKER_SIZE;
    check(AMCL_PresentationGeometryFlags(&geometryOwner) == 0, "legacy descriptor refuses new tail");
    AMCL_PresentationGeometryCheckpoint(&geometryOwner);
    AMCL_PresentationObserveDrawable(&geometryOwner, 600, 450, 1u);
    check(geometryCalls == 0 && observationCalls == 0, "legacy tail never invokes callbacks");
    broker.structSize = fullSize;
    geometryFlags = 0;
    AMCL_PresentationGeometryCheckpoint(&geometryOwner);
    AMCL_PresentationObserveDrawable(&geometryOwner, 600, 450, 1u);
    check(geometryCalls == 0 && observationCalls == 0, "steady frames perform no geometry callbacks");
    geometryFlags = 1u;
    AMCL_PresentationGeometryCheckpoint(&geometryOwner);
    AMCL_PresentationObserveDrawable(&geometryOwner, 600, 450, 1u);
    check(geometryCalls == 1 && observationCalls == 0, "pending configuration does not fabricate observation");
    geometryFlags = 2u;
    AMCL_PresentationGeometryCheckpoint(&geometryOwner);
    AMCL_PresentationObserveDrawable(&geometryOwner, 600, 450, 1u);
    check(geometryCalls == 1 && observationCalls == 1, "awaiting drawable forwards only real observation");
    check(retire(geometryOwner, geometrySurface) && AMCL_PresentationRelease(&geometryOwner), "geometry fixture balances references");
    geometryFlags = 0;
    reset();
    AMCL_PresentationOwner first{};
    auto* firstSurface = make(first);
    check(firstSurface && first.token && AMCL_PresentationLive(&first) == 1, "first resource is claimed before creation");
    check(events == std::vector<std::string>({"claim", "create"}), "claim precedes driver create");
    uint64_t contender = 0;
    check(!claim(publishedWindow, publishedGeneration, 2, &contender), "Vulkan cannot overlap a live GL session");
    check(!make(first) && createCalls == 1, "same native window cannot own a second EGL window surface");
    check(!AMCL_PresentationRelease(&first), "live resource prevents token release");
    check(retire(first, firstSurface), "driver retirement succeeds");
    check(!retire(first, firstSurface) && destroyCalls == 1, "duplicate retirement cannot call the driver twice");
    check(AMCL_PresentationRelease(&first), "empty session releases token");
    check(claim(publishedWindow, publishedGeneration, 2, &contender), "Vulkan can claim only after GL teardown");
    check(release(contender), "clean up contender");

    // 全屏恢复不是新窗口。相同指针和同一尺寸也要先销毁失配表面，再绑定新资源。
    reset();
    AMCL_PresentationOwner resized{};
    auto* mismatched = make(resized);
    const auto retained = resized.token;
    publish(0, 2);
    check(!AMCL_PresentationCanPreserve(&resized, publishedWindow, 2) &&
          !AMCL_PresentationMove(&resized, publishedWindow, 2), "renewal rejects reuse of the stale drawable");
    check(!make(resized) && createCalls == 1, "one native window cannot hold both EGL surfaces");
    check(retire(resized, mismatched), "retire old surface before replacing it");
    auto* repaired = make(resized);
    check(repaired && repaired != mismatched && AMCL_PresentationMove(&resized, publishedWindow, 2) &&
          resized.token == retained && resized.generation == 2 && identityReferences == 0,
          "same owner commits the new surface without leaking the identity reference");
    check(retire(resized, repaired) && AMCL_PresentationRelease(&resized) && destroyCalls == 2,
          "repaired surface retires once");

    reset();
    AMCL_PresentationOwner missingTail{};
    auto legacy = broker;
    legacy.structSize = static_cast<uint32_t>(offsetof(AMCL_NativeWindowLeaseBrokerV2, claimPresentation));
    check(!AMCL_PresentationCreate(&missingTail, &legacy, publishedWindow, 1, nullptr, create), "short descriptor rejects before reading tail");
    check(events.empty(), "short broker cannot call driver or ownership functions");
    failCreate = true;
    check(!make(missingTail), "first driver create failure propagates");
    check(events == std::vector<std::string>({"claim", "create", "release"}), "first create failure rolls claim back");
    check(!missingTail.token && hostOwner.token() == 0, "failed first create leaves no owner");

    reset();
    AMCL_PresentationOwner recovery{};
    auto* oldSurface = make(recovery);
    const auto token = recovery.token;
    publish(1, 2);
    failCreate = true;
    check(!make(recovery), "candidate driver create failure propagates");
    check(recovery.token == token && AMCL_PresentationLive(&recovery) == 1, "failed candidate keeps old session token and resource");
    failCreate = false;
    auto* newSurface = make(recovery);
    check(newSurface && AMCL_PresentationLive(&recovery) == 2, "transaction tracks old and candidate driver resources");
    check(!AMCL_PresentationMove(&recovery, publishedWindow, 2), "moving with old-native-window resource still live is forbidden");
    check(retire(recovery, oldSurface), "old surface is really retired before move");
    check(AMCL_PresentationMove(&recovery, publishedWindow, 2), "atomic generation transfer after old retirement");
    check(events[events.size() - 2] == "destroy" && events.back() == "move", "actual driver destroy precedes broker move");
    check(recovery.token == token && hostOwner.generation() == 2, "move retains the same exclusive owner");
    check(!AMCL_PresentationRelease(&recovery), "new live surface blocks release");
    check(retire(recovery, newSurface) && AMCL_PresentationRelease(&recovery), "normal recovery teardown balances");
    check(recovery.created == 2 && recovery.destroyed == 2, "all successful real resources balance");

    reset();
    AMCL_PresentationOwner samePointer{};
    auto* sameSurface = make(samePointer);
    publishedGeneration = 2; // 只有几何变化；真实宿主的 resource epoch 保持为 1。
    check(AMCL_PresentationMove(&samePointer, publishedWindow, 2), "same-pointer geometry update may move without destroying resource");
    check(destroyCalls == 0 && createCalls == 1, "geometry-only publication causes no EGL surgery");
    publish(0, 4); // 消费者漏看 clear 后同一指针重发。
    check(!AMCL_PresentationMove(&samePointer, publishedWindow, 4), "same pointer with new resource epoch cannot preserve surface");
    check(retire(samePointer, sameSurface) && AMCL_PresentationRelease(&samePointer), "geometry-only session cleans up");

    reset();
    AMCL_PresentationOwner failedRetirement{};
    oldSurface = make(failedRetirement);
    publish(1, 2);
    newSurface = make(failedRetirement);
    failDestroy = true;
    check(!retire(failedRetirement, oldSurface), "driver retirement error propagates");
    check(AMCL_PresentationLive(&failedRetirement) == 2 && failedRetirement.destroyed == 0, "failed real retirement cannot erase resource records");
    check(!AMCL_PresentationMove(&failedRetirement, publishedWindow, 2), "tainted old resources prevent transfer");
    check(!AMCL_PresentationRelease(&failedRetirement), "tainted resources keep token until real cleanup");
    check(!claim(publishedWindow, 2, 2, &contender), "a Vulkan owner cannot steal a tainted GL session");
    failDestroy = false;
    check(retire(failedRetirement, oldSurface) && retire(failedRetirement, newSurface), "controlled cleanup can retry real retirement");
    check(AMCL_PresentationRelease(&failedRetirement), "token can be released after every real resource eventually retired");

    reset();
    AMCL_PresentationOwner stalePublication{};
    oldSurface = make(stalePublication);
    publish(1, 2);
    newSurface = make(stalePublication);
    check(retire(stalePublication, oldSurface), "prepare a complete old-resource retirement");
    failMove = true;
    check(!AMCL_PresentationMove(&stalePublication, publishedWindow, 2), "broker transfer failure is not hidden");
    check(stalePublication.generation == 1 && stalePublication.token != 0, "refused move preserves old owner identity");
    check(retire(stalePublication, newSurface), "unpublished candidate rolls back through real driver");
    check(stalePublication.token != 0 && hostOwner.token() != 0, "suspended session retains its token after candidate rollback");
    check(AMCL_PresentationRelease(&stalePublication), "explicit session teardown releases the final owner");

    reset();
    AMCL_PresentationOwner original{};
    oldSurface = make(original);
    check(retire(original, oldSurface), "prepare stale-token sample");
    auto stale = original;
    check(AMCL_PresentationRelease(&original), "release original");
    AMCL_PresentationOwner replacement{};
    newSurface = make(replacement);
    check(!AMCL_PresentationRelease(&stale), "stale session token cannot release a newer owner");
    check(hostOwner.token() == replacement.token, "stale release leaves replacement ownership intact");
    check(retire(replacement, newSurface) && AMCL_PresentationRelease(&replacement), "replacement cleans up");

    reset();
    AMCL_PresentationOwner overflow{};
    oldSurface = make(overflow); publish(1, 2); newSurface = make(overflow); publish(2, 3);
    const auto callsBefore = createCalls;
    check(!make(overflow) && createCalls == callsBefore, "bounded transaction rejects a third resource before driver allocation");
    check(retire(overflow, oldSurface) && retire(overflow, newSurface) && AMCL_PresentationRelease(&overflow), "bounded transaction cleanup");
    if (failures) return EXIT_FAILURE;
    std::cout << "SDL presentation real callback ordering and failure scenarios PASS\n";
    return EXIT_SUCCESS;
}
