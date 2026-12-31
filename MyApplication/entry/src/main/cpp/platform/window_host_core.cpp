#include "window_host_core.h"
#include <utility>

namespace amcl::window {
WindowHostCore::WindowHostCore(NativeReferenceDriver driver, uint64_t initialGeneration) : driver_(driver) {
    snapshot_.generation = initialGeneration;
    snapshot_.state = AMCL_NATIVE_WINDOW_PUBLICATION_UNPUBLISHED;
    peekGeneration_.store(initialGeneration, std::memory_order_relaxed);
}

bool WindowHostCore::setReferenceDriver(NativeReferenceDriver driver) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (publicationReference_ || counters_.liveLeases || !pendingRetirements_.empty() || presenter_.token()) return false;
    driver_ = driver;
    return driver_.reference && driver_.unreference;
}

bool WindowHostCore::ready() const {
    return publicationReference_ && snapshot_.nativeWindow && snapshot_.width > 0 && snapshot_.height > 0;
}

// 在独占发布锁内提交一次快照：先定状态，再运行调用方的 beforeCommit（输入绑定发布），
// 然后退休旧引用，最后以 release 顺序公开 generation/state 给无锁 peek 读者。
void WindowHostCore::commit(void* retiredPublication, AmclWindowHostCommitFn beforeCommit, void* context) {
    snapshot_.state = !snapshot_.nativeWindow ? AMCL_NATIVE_WINDOW_PUBLICATION_CLEARED :
        ready() ? AMCL_NATIVE_WINDOW_PUBLICATION_READY : AMCL_NATIVE_WINDOW_PUBLICATION_SUSPENDED;
    ++counters_.publications;
    if (beforeCommit) beforeCommit(&snapshot_, context);
    retire(retiredPublication);
    // 先使旧快照不可采纳。任一正文被读到时，后一次代次读取必能看到撤销或此后发布。
    targetGeneration_.store(0, std::memory_order_release);
    const uint64_t extent = ready() ? (static_cast<uint64_t>(snapshot_.width) << 32) |
        static_cast<uint32_t>(snapshot_.height) : 0;
    targetWindow_.store(snapshot_.nativeWindow, std::memory_order_release);
    targetExtent_.store(extent, std::memory_order_release);
    targetGeneration_.store(snapshot_.generation, std::memory_order_release);
    // Preserve the established generation/state/generation reader contract.
    peekGeneration_.store(snapshot_.generation, std::memory_order_release);
    peekState_.store(snapshot_.state, std::memory_order_release);
}

void WindowHostCore::retire(void* window) {
    if (!window) return;
    if (!driver_.unreference || driver_.unreference(window, driver_.context) != 0) {
        ++counters_.unreferenceFailures;
        pendingRetirements_.push_back(window);
    }
}

void WindowHostCore::retryRetiredReferencesLocked() {
    for (auto item = pendingRetirements_.begin(); item != pendingRetirements_.end();) {
        if (driver_.unreference && driver_.unreference(*item, driver_.context) == 0) item = pendingRetirements_.erase(item);
        else { ++counters_.unreferenceFailures; ++item; }
    }
}

uint64_t WindowHostCore::windowTarget(void* window, uint32_t* width, uint32_t* height) const {
    if (!window || !width || !height) return 0;
    *width = *height = 0;
    // 无循环等待。发布交错时只说明当前不可用，不能把两次采样拼在一起或回退到旧宽高。
    const auto generation = targetGeneration_.load(std::memory_order_acquire);
    const auto* active = targetWindow_.load(std::memory_order_acquire);
    const auto extent = targetExtent_.load(std::memory_order_acquire);
    if (!generation || generation != targetGeneration_.load(std::memory_order_acquire)) return UINT64_MAX;
    if (active != window) return 0;
    *width = static_cast<uint32_t>(extent >> 32);
    *height = static_cast<uint32_t>(extent);
    return generation;
}

uint64_t WindowHostCore::beginWindowChange(void* window, uint64_t generation) {
    // 只在内部重建时走短临界区，不能反向调用 entry、UI 或 EGL。旧资源的回调不影响新实例。
    std::lock_guard<std::mutex> lock(mutex_);
    if (!ready() || !generation || window != snapshot_.nativeWindow ||
        generation != snapshot_.generation || !presenter_.token() ||
        presenter_.generation() != generation || presentationObjectEpoch_ != objectEpoch_) return 0;
    return review_.begin();
}

bool WindowHostCore::retryRetiredReferences() {
    std::lock_guard<std::mutex> lock(mutex_);
    retryRetiredReferencesLocked();
    return pendingRetirements_.empty();
}

uint64_t WindowHostCore::publish(void* window, int width, int height, AmclWindowHostCommitFn beforeCommit,
                                 void* context, bool* textDemandWithdrawn) {
    if (textDemandWithdrawn) *textDemandWithdrawn = false;
    std::unique_lock<std::shared_mutex> inputLock(inputPublicationMutex_);
    std::lock_guard<std::mutex> lock(mutex_);
    if (snapshot_.generation == UINT64_MAX) return 0;
    if (window && (!driver_.reference || driver_.reference(window, driver_.context) != 0)) {
        ++counters_.referenceFailures;
        return 0;
    }
    // 新引用已获准。撤销必须早于原对象退休和任何可见发布。
    review_.invalidate();
    retryRetiredReferencesLocked();
    withdrawTextInputDemand(textDemandWithdrawn);
    void* previous = publicationReference_ ? snapshot_.nativeWindow : nullptr;
    snapshot_.nativeWindow = window;
    snapshot_.width = window ? width : 0;
    snapshot_.height = window ? height : 0;
    ++snapshot_.generation;
    publicationReference_ = window != nullptr;
    resourceEpoch_ = snapshot_.generation;
    geometryEpoch_ = snapshot_.generation;
    objectEpoch_ = snapshot_.generation;
    commit(previous, beforeCommit, context);
    return snapshot_.generation;
}

uint64_t WindowHostCore::updateSize(void* expected, uint64_t generation, int width, int height,
                                    bool* textDemandWithdrawn, uint64_t renewEglToken) {
    if (textDemandWithdrawn) *textDemandWithdrawn = false;
    std::unique_lock<std::shared_mutex> inputLock(inputPublicationMutex_);
    std::lock_guard<std::mutex> lock(mutex_);
    if (!expected || !generation || expected != snapshot_.nativeWindow || generation != snapshot_.generation || generation == UINT64_MAX) return 0;
    // 换面与窗口身份、尺寸和呈现令牌在同一个临界区核对。只退休图形资源，
    // NativeWindow 对象和现有强引用保持，直到原 owner 按既有协议提交新表面。
    if (renewEglToken && (!ready() || objectEpoch_ != presentationObjectEpoch_ ||
        presenter_.api() != 1u || presenter_.token() != renewEglToken || presenter_.generation() != generation ||
        width != snapshot_.width || height != snapshot_.height)) return 0;
    review_.invalidate();
    const bool continuous = !renewEglToken && ready() && width > 0 && height > 0;
    withdrawTextInputDemand(textDemandWithdrawn);
    snapshot_.width = width;
    snapshot_.height = height;
    ++snapshot_.generation;
    geometryEpoch_ = snapshot_.generation;
    // 零尺寸暂停和恢复、EGL 换面都不得走同指针的几何更新捷径。
    if (!continuous) resourceEpoch_ = snapshot_.generation;
    commit();
    return snapshot_.generation;
}

uint64_t WindowHostCore::clear(void* expected, uint64_t generation, bool* textDemandWithdrawn) {
    if (textDemandWithdrawn) *textDemandWithdrawn = false;
    std::unique_lock<std::shared_mutex> inputLock(inputPublicationMutex_);
    std::lock_guard<std::mutex> lock(mutex_);
    if (!expected || !generation || expected != snapshot_.nativeWindow || generation != snapshot_.generation || generation == UINT64_MAX) return 0;
    review_.invalidate();
    withdrawTextInputDemand(textDemandWithdrawn);
    void* previous = publicationReference_ ? snapshot_.nativeWindow : nullptr;
    snapshot_.nativeWindow = nullptr;
    snapshot_.width = 0;
    snapshot_.height = 0;
    ++snapshot_.generation;
    publicationReference_ = false;
    resourceEpoch_ = snapshot_.generation;
    geometryEpoch_ = snapshot_.generation;
    commit(previous);
    return snapshot_.generation;
}

int WindowHostCore::acquire(void* retained, uint64_t generation, void** window, int* width, int* height, uint64_t* publishedGeneration) {
    std::lock_guard<std::mutex> lock(mutex_);
    return acquireLocked(retained, generation, window, width, height, publishedGeneration);
}

int WindowHostCore::acquireIdentity(void* retained, uint64_t generation, AmclNativeWindowIdentityV1* identity) {
    if (!identity || identity->abiVersion != 1 || identity->structSize < sizeof(*identity)) return 0;
    std::lock_guard<std::mutex> lock(mutex_);
    identity->resourceEpoch = resourceEpoch_;
    identity->geometryEpoch = geometryEpoch_;
    return acquireLocked(retained, generation, &identity->nativeWindow, &identity->width,
        &identity->height, &identity->generation);
}

// 由两个 ABI 入口共同调用，引用、尺寸、发布和 identity 必须处于同一锁事务。
int WindowHostCore::acquireLocked(void* retained, uint64_t generation, void** window, int* width, int* height, uint64_t* publishedGeneration) {
    if (window) *window = nullptr;
    if (width) *width = 0;
    if (height) *height = 0;
    if (publishedGeneration) *publishedGeneration = snapshot_.generation;
    if (!ready() || !window) return 0;
    int result = 1;
    if (retained == snapshot_.nativeWindow && generation == snapshot_.generation && leases_.count(retained) != 0) {
        ++counters_.reused;
        result = 2;
    } else {
        if (!driver_.reference || driver_.reference(snapshot_.nativeWindow, driver_.context) != 0) {
            ++counters_.referenceFailures;
            return 0;
        }
        leases_.granted(snapshot_.nativeWindow);
        ++counters_.acquired;
        ++counters_.liveLeases;
    }
    *window = snapshot_.nativeWindow;
    if (width) *width = snapshot_.width;
    if (height) *height = snapshot_.height;
    return result;
}

void WindowHostCore::release(void* window) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!leases_.consume(window)) { ++counters_.rejectedReleases; return; }
    --counters_.liveLeases;
    ++counters_.released;
    retire(window);
}

int WindowHostCore::claimPresentation(void* window, uint64_t generation, uint32_t api, uint64_t* token) {
    if (token) *token = 0;
    std::lock_guard<std::mutex> lock(mutex_);
    uint64_t result = 0;
    if (!token || !ready() || window != snapshot_.nativeWindow || generation != snapshot_.generation ||
        !presenter_.canClaim(window, generation, api)) {
        ++counters_.rejectedPresentations;
        return 0;
    }
    review_.invalidate();
    if (!presenter_.claim(window, generation, api, result)) return 0;
    *token = result;
    presentationObjectEpoch_ = objectEpoch_;
    return 1;
}

int WindowHostCore::movePresentation(uint64_t token, void* window, uint64_t generation) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!ready() || window != snapshot_.nativeWindow || generation != snapshot_.generation ||
        !token || token != presenter_.token()) {
        ++counters_.rejectedPresentations;
        return 0;
    }
    if (generation != presenter_.generation() || presentationObjectEpoch_ != objectEpoch_) review_.invalidate();
    if (!presenter_.move(token, window, generation)) return 0;
    presentationObjectEpoch_ = objectEpoch_;
    return 1;
}

int WindowHostCore::releasePresentation(uint64_t token) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!token || token != presenter_.token()) { ++counters_.rejectedPresentations; return 0; }
    review_.invalidate();
    if (!presenter_.release(token)) return 0;
    presentationObjectEpoch_ = 0;
    return 1;
}

bool WindowHostCore::matchesPresentation(void* window, uint64_t generation, uint64_t token) const {
    std::lock_guard<std::mutex> lock(mutex_);
    return ready() && objectEpoch_ == presentationObjectEpoch_ && token != 0 && token == presenter_.token() &&
        window == snapshot_.nativeWindow && generation == snapshot_.generation &&
        generation == presenter_.generation();
}

bool WindowHostCore::matchesPresentationIdentity(void* window,uint64_t generation,uint64_t token,uint64_t resourceEpoch) const {
    // 不拼接两次getter的快照；当前资源和presenter身份必须在同一临界区成立。
    std::lock_guard<std::mutex> lock(mutex_);
    return ready() && resourceEpoch && resourceEpoch==resourceEpoch_ &&
        objectEpoch_==presentationObjectEpoch_ && token && token==presenter_.token() &&
        window==snapshot_.nativeWindow && generation==snapshot_.generation && generation==presenter_.generation();
}

uint64_t WindowHostCore::geometryCheckpointGeneration(void* window, uint64_t generation, uint64_t token) const {
    std::lock_guard<std::mutex> lock(mutex_);
    return ready() && objectEpoch_ == presentationObjectEpoch_ && token != 0 && token == presenter_.token() &&
        generation == presenter_.generation() && window == snapshot_.nativeWindow ? snapshot_.generation : 0;
}

int WindowHostCore::movePresentationGeometry(uint64_t token, void* window, uint64_t previous,
                                             uint64_t generation, uint64_t resourceEpoch) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!ready() || !resourceEpoch || resourceEpoch != resourceEpoch_ ||
        window != snapshot_.nativeWindow || generation != snapshot_.generation ||
        presenter_.generation() != previous || !token || token != presenter_.token()) {
        ++counters_.rejectedPresentations;
        return 0;
    }
    if (previous != generation) review_.invalidate();
    return presenter_.move(token, window, generation) ? 1 : 0;
}

int WindowHostCore::setTextInputDemand(void* window, uint64_t generation, uint32_t sdlWindowId,
                                       uint32_t wanted, bool* changed) {
    if (changed) *changed = false;
    std::lock_guard<std::mutex> lock(mutex_);
    if (!ready() || !sdlWindowId || window != snapshot_.nativeWindow || generation != snapshot_.generation) return 0;
    const bool alreadyCurrent = textInputPublicationGeneration_ == generation && textInputSdlWindowId_ == sdlWindowId;
    // 重投同一需求不换身份；新窗口或关后重开，即使合并成一次唤醒也换序号。
    if (wanted && !alreadyCurrent) {
        if (textInputDemandSerial_ == UINT64_MAX) {
            withdrawTextInputDemand(changed);
            return 0;
        }
        ++textInputDemandSerial_;
        textInputPublicationGeneration_ = generation;
        textInputSdlWindowId_ = sdlWindowId;
        activeTextInputDemand_.store(textInputDemandSerial_, std::memory_order_release);
        if (changed) *changed = true;
    } else if (!wanted && alreadyCurrent) {
        withdrawTextInputDemand(changed);
    }
    return 1;
}

void WindowHostCore::withdrawTextInputDemand(bool* wasActive) {
    if (wasActive) *wasActive = textInputSdlWindowId_ != 0;
    textInputPublicationGeneration_ = 0;
    textInputSdlWindowId_ = 0;
    activeTextInputDemand_.store(0, std::memory_order_release);
}

int WindowHostCore::runTextInputCommand(uint64_t demand, AmclWindowTextInputCommandFn command, void* context) {
    if (!demand || !command) return 0;
    std::lock_guard<std::mutex> lock(mutex_);
    return activeTextInputDemand_.load(std::memory_order_relaxed) == demand ? command(context) : 0;
}

int WindowHostCore::beginInputPublication(int* width, int* height, uint64_t* generation) {
    if (width) *width = 0;
    if (height) *height = 0;
    if (generation) *generation = 0;
    inputPublicationMutex_.lock_shared();
    std::lock_guard<std::mutex> lock(mutex_);
    if (!ready()) { inputPublicationMutex_.unlock_shared(); return 0; }
    if (width) *width = snapshot_.width;
    if (height) *height = snapshot_.height;
    if (generation) *generation = snapshot_.generation;
    return 1;
}

void WindowHostCore::endInputPublication() { inputPublicationMutex_.unlock_shared(); }

AmclWindowHostSnapshot WindowHostCore::snapshot() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return snapshot_;
}

AmclWindowHostStats WindowHostCore::stats() const {
    std::lock_guard<std::mutex> lock(mutex_);
    auto result = counters_;
    result.generation = snapshot_.generation;
    result.state = snapshot_.state;
    result.publicationReference = publicationReference_ ? 1u : 0u;
    result.livePresentationToken = presenter_.token();
    result.pendingRetirements = pendingRetirements_.size();
    return result;
}
}
