// 执行真实window_host分派，证明owner验证、回调锁边界和实际观测代次；Native引用仅用计数边界替身。
#include "../../platform/window_host.h"
#include <iostream>

namespace {
int failures = 0, references = 0, configured = 0, observed = 0;
uint32_t work = 1;
void check(bool value, const char* message) { if (!value) { ++failures; std::cerr << message << '\n'; } }
int retain(void*, void*) { ++references; return 0; }
int release(void*, void*) { --references; return 0; }
uint32_t flags() { return work; }
int configure(void* window, uint64_t generation, uint64_t) {
    ++configured;
    AmclWindowHostSnapshot snapshot{};
    // 如果分派仍持core锁，本测试会触发CTest超时；不能用只增计数的回调掩盖死锁。
    check(amclWindowHostReadSnapshot(&snapshot) == 1 && snapshot.generation == generation, "callback can read current owner");
    check(amclWindowHostUpdateSize(window, generation, 2016, 912) == 2, "callback can publish without a retained broker lock");
    work = 2;
    return 1;
}
void observe(void*, uint64_t generation, uint64_t, int width, int height, uint32_t source) {
    ++observed;
    AmclWindowHostSnapshot snapshot{};
    check(amclWindowHostReadSnapshot(&snapshot) == 1 && snapshot.generation == generation, "observation is outside owner lock");
    check(width == 2016 && height == 912 && source == 1, "observation carries supplied actual evidence");
    work = 0;
}
}
// 另起进程注册新表，避免旧版覆盖测试互相污染。先拒绝重复、迟到和未带证明的通知。
static int reviewCallback(void* window, uint64_t generation, uint64_t, uint64_t stamp,
                          int width, int height, uint32_t source) {
    ++observed;
    AmclWindowHostSnapshot snapshot{};
    check(amclWindowHostReadSnapshot(&snapshot) == 1 && snapshot.nativeWindow == window &&
          snapshot.generation == generation, "report never holds core mutex");
    const auto* review = amclWindowReviewFor(amclWindowHostGetBroker());
    return width == 2016 && height == 912 && source == 1 && review->resolve(stamp, AMCL_REVIEW_OPEN);
}
static int reviewMode() {
    check(amclWindowHostSetReferenceDriver(retain, release, nullptr) == 1, "reference boundary configured");
    check(amclWindowHostPublishOwner() == 1, "review owner");
    const AmclWindowGeometryReviewClientV1 registration{
        {sizeof(registration), 1, flags, configure, observe}, reviewCallback};
    check(amclWindowHostRegisterGeometryClient(&registration.base) == 1, "extended geometry registration");
    int fakeWindow = 0;
    const auto generation = amclWindowHostPublish(&fakeWindow, 2016, 912, nullptr, nullptr);
    const auto* broker = amclWindowHostGetBroker();
    const auto* api = amclWindowReviewFor(broker);
    uint64_t token = 0;
    check(api && broker->claimPresentation(&fakeWindow, generation, 1, &token), "live review target");
    if (!api) return 1;
    const auto old = api->read();
    work = 2;
    broker->observeDrawable(&fakeWindow, generation, token, 2016, 912, 1);
    check(!observed && api->read() == old, "V1 cannot confirm extension");
    const auto a = api->beginChange(), b = api->beginChange();
    api->endChange(b);
    api->endChange(b);
    check(!api->report(&fakeWindow, generation, token, api->read(), 2016, 912, 1), "pending source");
    api->endChange(a);
    const auto current = api->read();
    check(!api->report(&fakeWindow, generation, token, old, 2016, 912, 1) &&
          !api->report(&fakeWindow, generation, token + 1, current, 2016, 912, 1) &&
          !api->report(&fakeWindow, generation, token, current, -1, 912, 1) && !observed, "bad receipt");
    check(api->report(&fakeWindow, generation, token, current, 2016, 912, 1) && observed == 1, "report once");
    check(!api->report(&fakeWindow, generation, token, current, 2016, 912, 1) && observed == 1, "at most once");
    check(amclReviewOpen(api->read()) && broker->releasePresentation(token) && !amclReviewOpen(api->read()),
          "retirement revokes admission");
    amclWindowHostClear(&fakeWindow, generation);
    check(references == 0, "review references balanced");
    if (!failures) std::cout << "window_geometry_review_test: OK\n";
    return failures ? 1 : 0;
}
int main(int argc, char**) {
    if (argc > 1) return reviewMode();
    const AmclWindowGeometryClientV1 client{sizeof(client), 1, flags, configure, observe};
    check(amclWindowHostRegisterGeometryClient(&client) == 0, "unpublished image cannot retain a geometry client");
    check(amclWindowHostSetReferenceDriver(retain, release, nullptr) == 1, "reference boundary configured");
    check(amclWindowHostPublishOwner() == 1, "early owner published");
    check(amclWindowHostRegisterGeometryClient(&client) == 1 && amclWindowHostRegisterGeometryClient(&client) == 1, "same immutable client is idempotent");
    const AmclWindowGeometryClientV1 other = client;
    check(amclWindowHostRegisterGeometryClient(&other) == 0, "different client cannot replace the owner");
    void* window = reinterpret_cast<void*>(0x1234);
    check(amclWindowHostPublish(window, 2688, 1216, nullptr, nullptr) == 1, "window published");
    const auto* broker = amclWindowHostGetBroker();
    void* leased = nullptr; int width = 0, height = 0; uint64_t generation = 0;
    check(broker->acquire(nullptr, 0, &leased, &width, &height, &generation) == 1, "real lease retained");
    uint64_t token = 0;
    check(broker->claimPresentation(window, 1, 1, &token) == 1, "present owner claimed");
    check(broker->geometryCheckpoint(window, 1, token + 1) == 0 && configured == 0, "foreign token rejected before callback");
    check(broker->geometryCheckpoint(window, 1, token) == 1 && configured == 1, "current owner reaches checkpoint once");
    broker->observeDrawable(window, 1, token, 2016, 912, 1);
    check(observed == 0, "old generation cannot confirm new image");
    check(broker->movePresentationGeometry(token, window, 1, 2, 1) == 1, "frontend adopts new geometry");
    broker->observeDrawable(window, 2, token, 2016, 912, 1);
    check(observed == 1 && broker->geometryWorkFlags() == 0, "actual observation finishes pending work");
    check(amclWindowHostClear(window, 2) == 3 && amclWindowHostPublish(window, 1000, 500, nullptr, nullptr) == 4, "same-address replacement published");
    work = 1;
    check(broker->geometryCheckpoint(window, 2, token) == 0 && configured == 1, "retired owner cannot configure replacement");
    check(!amclWindowHostRenewEglSurface(window, 4, token, 1000, 500), "same-address replacement rejects old token");
    broker->releasePresentation(token);
    broker->release(leased);
    // 资源换代只允许真实 GL owner，对同一指针重新发布同一尺寸。旧回执不能确认新图像。
    check(broker->claimPresentation(window, 4, 2, &token) == 1, "Vulkan claim");
    check(!amclWindowHostRenewEglSurface(window, 4, token, 1000, 500), "Vulkan cannot enter EGL repair");
    broker->releasePresentation(token);
    check(broker->claimPresentation(window, 4, 1, &token) == 1, "new EGL owner");
    check(!amclWindowHostRenewEglSurface(window, 4, token + 1, 1000, 500) &&
          !amclWindowHostRenewEglSurface(window, 4, 0, 1000, 500) &&
          !amclWindowHostRenewEglSurface(window, 4, token, 500, 1000) &&
          !amclWindowHostRenewEglSurface(window, 3, token, 1000, 500), "reject foreign or stale rebuilds");
    check(amclWindowHostRenewEglSurface(window, 4, token, 1000, 500) == 5, "force a fresh drawable generation");
    AmclNativeWindowIdentityV1 renewed{};
    renewed.structSize = sizeof(renewed);
    renewed.abiVersion = 1;
    check(broker->acquireIdentity(nullptr, 0, &renewed) == 1 && renewed.generation == 5 &&
          renewed.resourceEpoch == 5 && renewed.geometryEpoch == 5 && renewed.width == 1000 &&
          renewed.height == 500 && renewed.nativeWindow == window, "identity carries new resource, same target");
    broker->release(renewed.nativeWindow);
    check(!broker->movePresentationGeometry(token, window, 4, 5, 4), "old resource cannot take the fast path");
    work = 2;
    broker->observeDrawable(window, 4, token, 1000, 500, 1);
    check(observed == 1, "old presentation no longer counts");
    check(broker->movePresentation(token, window, 5) == 1, "owner can commit the replacement");
    broker->releasePresentation(token);
    amclWindowHostClear(window, 5);
    check(references == 0, "all reference leases retired");
    if (!failures) std::cout << "window_geometry_callback_test: OK\n";
    return failures ? 1 : 0;
}
