// xcomponent.cpp — XComponent 生命周期管理
// 职责：OnSurfaceCreated/Changed/Destroyed + NAPI 注册。NativeWindow、发布尺寸与输入前台位
// 都只经窗口宿主（租约快照 + broker 尾部）发布，本文件不写任何环境变量（I27-05）。
// 尺寸与身份都未变的真实 Changed 不推进代次（I27-04）。

#include "xcomponent.h"
#include "../utils/amcl_log.h"
#include "../input/platform_input_ingress.h"
#include "glfw/glfw_compat.h"
#include "cursor_lock.h"
#include "input_foreground_gate.h"
#include "window_host.h"
#include "ohos_frame_rate_hint.h"
#include "ohos_native_window_telemetry.h"
#include "render_scale.h"
#include "render_resolution_state.h"
#include "resolution_delivery.h"
#include "window_adoption.h"
#include "../jvm/game_gui_observation.h"
#include "surface_republish_policy.h"
#include "touch_input.h"
#if AMCL_INPUT_GATE0_TELEMETRY
#include "gate0_input_telemetry.h"
#endif
#include <ace/xcomponent/native_interface_xcomponent.h>
#include <deviceinfo.h>
#include <native_window/external_window.h>
#include <hilog/log.h>
#include <climits>
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <mutex>
#include <atomic>
#include <sstream>
#include <chrono>
#include <unistd.h>

#undef LOG_TAG
#define LOG_TAG "XCOMPONENT"

// Forward declaration — 触摸 / 鼠标处理在 touch_input.cpp
extern "C" void OnDispatchTouchEvent(OH_NativeXComponent* component, void* window);
extern "C" void OnDispatchMouseEvent(OH_NativeXComponent* component, void* window);
extern "C" void OnDispatchHoverEvent(OH_NativeXComponent* component, bool isHover);
extern "C" void OnDispatchAxisEvent(OH_NativeXComponent* component, ArkUI_UIInputEvent* event);

// 2026-05-29：UIInputEvent 回调适配器。RegisterUIInputEventCallback 的回调签名带
// ArkUI_UIInputEvent_Type，这里转调 OnDispatchAxisEvent（type=AXIS 时滚轮）。
static void OnUIInputEvent(OH_NativeXComponent* component, ArkUI_UIInputEvent* event,
                          ArkUI_UIInputEvent_Type type) {
    if (type == ARKUI_UIINPUTEVENT_TYPE_AXIS) {
        OnDispatchAxisEvent(component, event);
    }
}

// ==================== 全局状态 ====================
static OHNativeWindow* g_window = nullptr;
// g_width/g_height 是**发布尺寸**（渲染缩放生效时 = scaled buffer px）；
// real 尺寸另存于 g_realWidth/g_realHeight，供缩放重应用与比值映射发布使用。
static int g_width = 0;
static int g_height = 0;
static int g_realWidth = 0;
static int g_realHeight = 0;
// 供 amclRenderScaleReapplyForLaunch 重放 Changed 流程：surface gate 的
// update/accept 都要 component+window 成对身份，仅存 g_window 不够。
static OH_NativeXComponent* g_component = nullptr;
// 已应用显示几何与最新平台区域分开；UI只记录后者，活动生产者的修改交给owner安全点。
static int g_surfaceWidth = 0, g_surfaceHeight = 0;
static amcl::renderscale::ResolutionState g_resolution;
static std::atomic<uint32_t> g_resolutionWork{0};
static bool g_geometryClientRegistered = false;
static bool g_haveDrawableObservation = false;
// 只缓存由当前进程注册的宿主表。资格更新允许从帧率锁域撤销，不在那里反向获取 surface gate。
static std::atomic<const AmclDrawableReviewV1*> g_drawableReview{nullptr};
static std::atomic<bool> g_reviewForeground{false};
static std::atomic<bool> g_resumeBoundary{false};
// 无回调的 Home，或读取与换链交错时，下一次现有心跳查当前目标。多次边沿合并，不持有旧指针。
static std::atomic<bool> g_bufferReviewPending{false};
static bool g_surfaceVisible = false;
static amcl::renderscale::RecoveryDeadline g_recoveryDeadline;
// 只在现有 surface 锁内推进。图像确认不能替代游戏已消费的逻辑尺寸。
static amcl::window::WindowAdoption g_clientWindow;
static void InvalidateDrawable() {
    if (const auto* api = g_drawableReview.load(std::memory_order_acquire)) api->invalidate(0);
}
static void MaintainResolutionLocked();
static int64_t ResolutionNowNs() {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
}
static uint32_t ResolutionWorkFlags() { return g_resolutionWork.load(std::memory_order_acquire); }
static int ResolutionCheckpoint(void*, uint64_t, uint64_t);
static void ResolutionDrawableObserved(void*, uint64_t, uint64_t, int, int, uint32_t);
static int ResolutionPresented(void*, uint64_t, uint64_t, uint64_t, int, int, uint32_t);
static const AmclWindowGeometryReviewClientV1 g_geometryClient{
    {sizeof(AmclWindowGeometryReviewClientV1), 1, ResolutionWorkFlags, ResolutionCheckpoint, ResolutionDrawableObserved},
    ResolutionPresented};
static void PublishResolutionWork() {
    g_resolutionWork.store(g_resolution.flags(), std::memory_order_release);
}

namespace {

struct InputForegroundGateState {
    bool surfacePublished = false;
    uint32_t abilityForegroundMask = 0u;
    amcl::ohos::ComponentFocus focus =
        amcl::ohos::ComponentFocus::Unknown;
    bool legacyWouldBe = false;
    bool havePublishedValue = false;
    bool publishedValue = false;
    uint64_t flips = 0u;
    uint64_t publications = 0u;
};

std::mutex g_inputForegroundGateMutex;
InputForegroundGateState g_inputForegroundGate;

const char* ComponentFocusName(amcl::ohos::ComponentFocus focus) {
    switch (focus) {
        case amcl::ohos::ComponentFocus::Unknown:
            return "unknown";
        case amcl::ohos::ComponentFocus::Focused:
            return "focused";
        case amcl::ohos::ComponentFocus::Blurred:
            return "blurred";
    }
    return "invalid";
}

// 输入前台门禁的唯一发布者。状态变更与发布在同一把锁内，每条日志都是可计数的一致快照。
// 结果写进窗口宿主 broker 的前台尾部（owner 映像内一个原子量），SDL 经已缓存的 broker
// 无锁读取；不写环境变量，不存在读者持有的字符串被释放的问题（I27-05）。
// broker=1 表示 owner 已接受；0 表示窗口宿主描述符畸形、未发布，此时 value=unpublished。
void PublishInputForegroundGateLocked(const char* reason) {
    InputForegroundGateState& state = g_inputForegroundGate;
    const bool computed = amcl::ohos::ComputeInputForegroundGate(
        state.surfacePublished, state.abilityForegroundMask, state.focus);
    const int storeResult = amclWindowHostSetInputForeground(computed ? 1 : 0);
    const bool stored = storeResult == 1;

    state.publications += 1u;
    if (stored) {
        if (state.havePublishedValue && state.publishedValue != computed) {
            state.flips += 1u;
        }
        state.havePublishedValue = true;
        state.publishedValue = computed;
    }

    OH_LOG_INFO(
        LOG_APP,
        "event=input-gate reason=%{public}s pid=%{public}d "
        "value=%{public}s computed=%{public}d legacyWouldBe=%{public}d "
        "surface=%{public}d abilityMask=%{public}u focus=%{public}s "
        "flips=%{public}llu publications=%{public}llu broker=%{public}d",
        reason ? reason : "unknown", static_cast<int>(getpid()),
        stored ? (computed ? "1" : "0") : "unpublished", computed ? 1 : 0,
        state.legacyWouldBe ? 1 : 0, state.surfacePublished ? 1 : 0,
        state.abilityForegroundMask, ComponentFocusName(state.focus),
        static_cast<unsigned long long>(state.flips),
        static_cast<unsigned long long>(state.publications), storeResult);
}

void PublishInputForegroundSurfaceState(bool published, const char* reason) {
    std::lock_guard<std::mutex> lock(g_inputForegroundGateMutex);
    InputForegroundGateState& state = g_inputForegroundGate;
    state.surfacePublished = published;
    // Focus belongs to one surface identity. Carrying Blurred into a newly
    // published generation would make that generation wait for another edge.
    state.focus = amcl::ohos::ComponentFocus::Unknown;
    state.legacyWouldBe = false;
    PublishInputForegroundGateLocked(reason);
}

void PublishInputForegroundFocusState(amcl::ohos::ComponentFocus focus,
                                      const char* reason) {
    std::lock_guard<std::mutex> lock(g_inputForegroundGateMutex);
    InputForegroundGateState& state = g_inputForegroundGate;
    state.focus = focus;
    state.legacyWouldBe = focus == amcl::ohos::ComponentFocus::Focused;
    PublishInputForegroundGateLocked(reason);
}

}  // namespace

void amcl::ohos::PublishInputForegroundGateForAbility(
        uint32_t abilityForegroundMask, const char* reason) {
    std::lock_guard<std::mutex> lock(g_inputForegroundGateMutex);
    const bool foreground = abilityForegroundMask != 0u;
    if ((g_inputForegroundGate.abilityForegroundMask != 0u) != foreground) {
        // 离开先撤资格，回前台也要新证据。重复的来源投票不延长时限或停用正在进行的触点。
        g_reviewForeground.store(false, std::memory_order_release);
        InvalidateDrawable();
        g_resumeBoundary.store(true, std::memory_order_release);
        g_bufferReviewPending.store(foreground, std::memory_order_release);
        g_reviewForeground.store(foreground, std::memory_order_release);
    }
    g_inputForegroundGate.abilityForegroundMask = abilityForegroundMask;
    // 同一OR-mask同时驱动输入可见性和capture准入；只写原子位，不在frame-rate
    // 发布锁内调用窗口管理器。Unknown组件焦点在前台恢复后仍然有效。
    amcl_cursor_lock_set_foreground(abilityForegroundMask != 0u);
    PublishInputForegroundGateLocked(reason);
}

class SurfaceInputGateTransaction {
public:
    SurfaceInputGateTransaction() { ohos_surface_input_gate_lock(); }
    ~SurfaceInputGateTransaction() { ohos_surface_input_gate_unlock(); }
    SurfaceInputGateTransaction(const SurfaceInputGateTransaction&) = delete;
    SurfaceInputGateTransaction& operator=(const SurfaceInputGateTransaction&) = delete;
};

static int CheckedSurfaceDimension(uint64_t value, const char* axis) {
    if (value > static_cast<uint64_t>(INT_MAX)) {
        OH_LOG_WARN(LOG_APP, "Surface %{public}s dimension %{public}llu is out of range; suspending",
                    axis, (unsigned long long)value);
        return 0;
    }
    return static_cast<int>(value);
}

// ==================== XComponent 回调 ====================

struct SurfacePublicationMutationContext {
    void* window;
    int width;
    int height;
    // 仅同代真实 EGL owner 的有限恢复携带令牌。普通布局、暂停和 Vulkan 均为零。
    uint64_t renewEglToken = 0;
};

static uint64_t PublishSurfaceMutation(void* opaque,
                                       uint64_t /*previousGeneration*/) {
    auto* context = static_cast<SurfacePublicationMutationContext*>(opaque);
    return glfwOHOS_PublishNativeWindow(context->window, context->width,
                                        context->height);
}

static uint64_t UpdateSurfaceMutation(void* opaque,
                                      uint64_t expectedGeneration) {
    auto* context = static_cast<SurfacePublicationMutationContext*>(opaque);
    if (context->renewEglToken) {
        return amclWindowHostRenewEglSurface(context->window, expectedGeneration, context->renewEglToken,
                                             context->width, context->height);
    }
    return glfwOHOS_UpdateNativeWindowSize(
        context->window, expectedGeneration, context->width, context->height);
}

static uint64_t ClearSurfaceMutation(void* opaque,
                                     uint64_t expectedGeneration) {
    auto* context = static_cast<SurfacePublicationMutationContext*>(opaque);
    return glfwOHOS_ClearNativeWindow(context->window, expectedGeneration);
}

// ==================== 渲染分辨率缩放 ====================
// 仅在首次生产者出现前或真实呈现owner的安全点调用。两个平台操作均不具备跨线程
// 自动互斥保证；成功只是配置候选，映射要与后续broker/input发布一起提交。
static bool ApplyRenderScaleGeometry(void* window, const amcl::renderscale::ResolutionTarget& target, uint64_t revision) {
    if (!window || target.displayWidth <= 0 || target.displayHeight <= 0) return false;
    auto* native = static_cast<OHNativeWindow*>(window);
    // 原生尺寸不需要缩放能力；可选缩放模式失败不能阻断100%的原有基线。
    const bool scaled = target.width != target.displayWidth || target.height != target.displayHeight;
    const int32_t scaling = scaled ? OH_NativeWindow_NativeWindowSetScalingModeV2(native, OH_SCALING_MODE_SCALE_TO_WINDOW_V2) : 0;
    const int32_t geometry = scaling == 0 ? OH_NativeWindow_NativeWindowHandleOpt(
        native, SET_BUFFER_GEOMETRY, target.width, target.height) : scaling;
    if (scaling != 0 || geometry != 0) {
        AMCL_LOG_E(LOG_TAG, "[AMCL-RESOLUTION] configure-failed scaling=%{public}d geometry=%{public}d request=%{public}llu display=%{public}dx%{public}d logical=%{public}dx%{public}d",
            scaling, geometry, static_cast<unsigned long long>(revision), target.displayWidth, target.displayHeight,
            target.width, target.height);
        return false;
    }
    AMCL_LOG_I(LOG_TAG, "[AMCL-RESOLUTION] configured request=%{public}llu scale=%{public}.4f display=%{public}dx%{public}d logical=%{public}dx%{public}d actual=pending",
        static_cast<unsigned long long>(revision), target.scale, target.displayWidth, target.displayHeight, target.width, target.height);
    return true;
}

static void DisableCurrentInputSurfaceAfterLifecycleFailure(
        OH_NativeXComponent* component, const char* reason) {
    SurfacePublicationMutationContext clearContext{g_window, 0, 0};
    uint64_t expectedGeneration = 0u;
    const uint64_t clearedGeneration =
        ohos_surface_input_gate_clear_active_transaction(
            g_window ? ClearSurfaceMutation : nullptr, &clearContext,
            &expectedGeneration);
    if (expectedGeneration == 0u) return;

    OH_LOG_ERROR(LOG_APP,
                 "Disabling current input surface after %{public}s "
                 "expectedGeneration=%{public}llu clearGeneration=%{public}llu",
                 reason ? reason : "lifecycle-failure",
                 (unsigned long long)expectedGeneration,
                 (unsigned long long)clearedGeneration);
    // The surface gate is already invalid. Close the SDL-visible activation
    // snapshot before any other lifecycle work can block or dispatch.
    PublishInputForegroundSurfaceState(false, reason);
    if (component) {
        amcl::ohos::SetFrameRateSurfaceReady(component, false, reason);
    }
    amcl::input::PlatformInputSurfaceDestroyed(
        clearedGeneration != 0u ? clearedGeneration : expectedGeneration);
    ohos_cancel_all_input(AMCL_INPUT_CANCEL_SURFACE_LOST);
    g_window = nullptr;
    g_width = 0;
    g_height = 0;
    g_realWidth = 0;
    g_realHeight = 0;
    g_component = nullptr;
    // 输入映射快照与 surface 同生命周期：surface 失效后没有任何坐标可映射。
    amcl::renderscale::ResetSnapshot();
    g_resolution.suspend();
    g_surfaceWidth = g_surfaceHeight = 0;
    g_haveDrawableObservation = false;
    PublishResolutionWork();
    ohos_surface_input_gate_set_geometry_pending(false);
}

// 2 的幂节流：只在第 1、2、4、8… 次记录重复事件，计数本身仍逐次累加供诊断。
static bool FirstOrPowerOfTwo(uint64_t count) {
    return count != 0u && (count & (count - 1u)) == 0u;
}

// 发布尺寸只经窗口宿主快照/租约提供：SDL VideoInit 读 broker 快照，LWJGL2 读
// glfwGetFramebufferSize，打包的 HAP 中没有其他读者，所以这里不再维护尺寸环境槽位。
static void OnSurfaceCreated(OH_NativeXComponent* component, void* window) {
    SurfaceInputGateTransaction gateTransaction;
    AMCL_LOG_I(LOG_TAG, "OnSurfaceCreated");
    // 退休的旧组件和重复创建通知没有权限修改平台配置，更不能让正在显示的窗口退场。
    const char* refused = ohos_surface_input_gate_refusal(component, window);
    if (refused) {
        OH_LOG_WARN(LOG_APP, "SurfaceCreated ignored reason=%{public}s", refused);
        if (!g_window && g_geometryClientRegistered) {
            g_resolution.requireRestart(refused);
            PublishResolutionWork();
        }
        return;
    }
    AmclWindowHostStats createdOwner{};
    amclWindowHostGetStats(&createdOwner);
    if (window == g_window && createdOwner.livePresentationToken != 0) {
        // 另一组件试图使用尚有 producer 的同一窗口。只撤回本次申请，不冒领旧引用或覆盖原窗。
        OH_LOG_WARN(LOG_APP, "SurfaceCreated ignored reason=surface-create-occupied");
        return;
    }

    uint64_t w = 0, h = 0;
    OH_NativeXComponent_GetXComponentSize(component, window, &w, &h);
    const int createdWidth = CheckedSurfaceDimension(w, "width");
    const int createdHeight = CheckedSurfaceDimension(h, "height");
    amcl::ohos::LogNativeWindowSnapshot(
        static_cast<OHNativeWindow*>(window), createdWidth, createdHeight,
        "surface-created");

    // 渲染缩放必须先于发布：渲染侧一旦看到本次发布，尺寸与 buffer 几何就得一致。
    // （首个 surface 建立时 AMCL_RENDER_SCALE 通常还未写入 —— startMC 在其后 ——
    //  由 amclRenderScaleReapplyForLaunch 在 env 写入后重放，见 render_scale.h。）
    int publishWidth = createdWidth;
    int publishHeight = createdHeight;
    const auto* review = amclWindowReviewFor(amclWindowHostGetBroker());
    g_geometryClientRegistered = review && amclWindowHostRegisterGeometryClient(&g_geometryClient.base) == 1;
    if (g_geometryClientRegistered) {
        g_drawableReview.store(review, std::memory_order_release);
        ohos_surface_input_gate_bind_review(review);
    }
    if (!g_geometryClientRegistered) {
        DisableCurrentInputSurfaceAfterLifecycleFailure(component, "geometry-client-conflict");
        g_resolution.requireRestart("geometry-client-conflict");
        PublishResolutionWork();
        return;
    }
    // 新资源必须撤销旧actual证据；即使物理尺寸相同，也要重新配置和确认。
    g_resolution.suspend();
    g_resolution.displayChanged(createdWidth, createdHeight);
    if (createdWidth > 0 && createdHeight > 0 &&
        !ApplyRenderScaleGeometry(window, g_resolution.target(), g_resolution.revision())) {
        g_resolution.nativeFallback(createdWidth, createdHeight, "initial-geometry-rejected");
        if (!ApplyRenderScaleGeometry(window, g_resolution.target(), g_resolution.revision())) {
            DisableCurrentInputSurfaceAfterLifecycleFailure(component, "initial-geometry-failed");
            return;
        }
    }
    if (createdWidth > 0 && createdHeight > 0) {
        publishWidth = g_resolution.target().width;
        publishHeight = g_resolution.target().height;
    }

    SurfacePublicationMutationContext mutationContext{
        window, publishWidth, publishHeight};
    const uint64_t generation = ohos_surface_input_gate_publish_transaction(
        component, window, PublishSurfaceMutation, &mutationContext);
    if (generation == 0) {
        // 已实际执行过平台设置。若发布失败，旧输入不能再假设原绘制区域仍有效。
        OH_LOG_ERROR(LOG_APP,
                     "NativeWindow publication failed; disabling previous "
                     "input surface ptr=%{public}p",
                     window);
        DisableCurrentInputSurfaceAfterLifecycleFailure(
            component, "surface-create-failed");
        return;
    }

    // All parameters were validated before the callback. The gate transaction
    // installs this generation and its post-publication timestamp boundary
    // while still holding the lifecycle lock.
    g_window = static_cast<OHNativeWindow*>(window);
    g_width = publishWidth;
    g_height = publishHeight;
    g_realWidth = createdWidth;
    g_realHeight = createdHeight;
    g_component = component;
    g_surfaceVisible = true;
    g_surfaceWidth = createdWidth;
    g_surfaceHeight = createdHeight;
    g_haveDrawableObservation = false;
    if (createdWidth > 0 && createdHeight > 0) g_resolution.configured(generation, g_resolution.revision());
    amcl::renderscale::PublishSnapshot(createdWidth, createdHeight, publishWidth, publishHeight);
    PublishResolutionWork();
    // 创建成功只是发布了配置；首次 actual 之前同样停收游戏输入，避免低分辨率映射
    // 已更新而游戏 drawable 尚未建立。独立 ArkUI 护栏不经过这个游戏输入门。
    ohos_surface_input_gate_set_geometry_pending(true);
    AMCL_LOG_I(LOG_TAG, "Surface size: %{public}dx%{public}d generation=%{public}llu",
                g_width, g_height, (unsigned long long)generation);

    // 由当前 surface + Ability + 三值焦点重新计算。新 surface 从 Unknown（不是显式失焦）
    // 开始，激活不会永久依赖收到一次组件焦点边沿。窗口指针只经窗口宿主发布，没有环境镜像。
    PublishInputForegroundSurfaceState(true, "surface-created");
    AMCL_LOG_I(LOG_TAG, "NativeWindow published via window host: ptr=%{public}p %{public}dx%{public}d",
                window, g_width, g_height);
    amcl::input::PlatformInputSurfaceCreated(
        static_cast<uint32_t>(g_width), static_cast<uint32_t>(g_height),
        generation);
    amcl::ohos::SetFrameRateSurfaceReady(component, true, "surface-created");
}

// 刷新几何的触发者。两者都在“身份、真实尺寸、发布尺寸全都未变”时不推进 generation；
// 区别只在未变时是否仍重设帧率提示：真实回调要重设（语义同一次尺寸事件），重放不需要。
enum class SurfaceRefreshCause { kSurfaceChanged, kLaunchReplay };

// I27-04：身份与尺寸都未变的真实 OnSurfaceChanged 次数。只在 UI 线程、gate 锁内读写。
static uint64_t g_idempotentSurfaceChanges = 0u;

// 调用方持有 surface gate。先关闭新输入与重锁，再释放已持有的输入。
// 当前 drawable 确认后，同一 surface 和组件焦点仍可用于捕获。
static void SuspendInputForGeometry() {
    ohos_surface_input_gate_set_geometry_pending(true);
    ohos_cancel_all_input(AMCL_INPUT_CANCEL_GEOMETRY_CHANGED);
}

// 已出现平台副作用时不允许恢复旧资格。可恢复分支也要等 owner 重配、重新交付和确认。
static void RejectGeometryConfiguration(int displayWidth, int displayHeight) {
    g_resolution.rejected("geometry-configure-failed");
    if (g_realWidth != displayWidth || g_realHeight != displayHeight) {
        g_resolution.requireRestart("physical-geometry-unconfirmed");
    }
    const bool restartRequired = g_resolution.phase() == amcl::renderscale::ResolutionPhase::kRestartRequired;
    AMCL_LOG_W(LOG_TAG, "[AMCL-RESOLUTION] rejected request=%{public}llu generation=%{public}llu display=%{public}dx%{public}d reason=%{public}s",
        static_cast<unsigned long long>(g_resolution.revision()), static_cast<unsigned long long>(g_resolution.generation()),
        displayWidth, displayHeight, g_resolution.reason());
    if (restartRequired) amcl_cursor_lock_set_surface(false);
    ohos_surface_input_gate_set_geometry_pending(true);
    PublishResolutionWork();
}

// OnSurfaceChanged 与启动时机重放（amclRenderScaleReapplyForLaunch）共用的核心。
// 调用方必须持有surface gate且accept已通过；expectedGeneration绑定无变更确认和错误。
// ownerCheckpoint仅使用已采样P；alreadyConfigured只能由同一revision完成SET后再次CAS的owner传入。
// 未变判定见 surface_republish_policy.h：新代次会让 input core 当作新 surface 复位
// （释放全部 held、清 capture/文本会话），而图形侧此时没有任何需要处理的变化。
static void RefreshPublishedSurfaceGeometry(OH_NativeXComponent* component,
                                            void* window,
                                            uint64_t expectedGeneration,
                                            SurfaceRefreshCause cause,
                                            const char* reason,
                                            int suppliedWidth = -1, int suppliedHeight = -1,
                                            bool ownerCheckpoint = false, bool alreadyConfigured = false,
                                            uint64_t renewEglToken = 0) {
    uint64_t w = 0, h = 0;
    // owner线程只消费UI已经采样的物理区域，不能跨线程调用XComponent尺寸接口。
    if (!ownerCheckpoint) OH_NativeXComponent_GetXComponentSize(component, window, &w, &h);
    const int newWidth = ownerCheckpoint ? suppliedWidth : CheckedSurfaceDimension(w, "width");
    const int newHeight = ownerCheckpoint ? suppliedHeight : CheckedSurfaceDimension(h, "height");
    g_surfaceWidth = newWidth;
    g_surfaceHeight = newHeight;
    const auto previousPhase = g_resolution.phase();
    const auto previousRequest = g_resolution.revision();
    g_resolution.displayChanged(newWidth, newHeight);
    if (previousRequest != g_resolution.revision() || previousPhase != g_resolution.phase()) InvalidateDrawable();
    if (newWidth <= 0 || newHeight <= 0) {
        SuspendInputForGeometry();
        g_haveDrawableObservation = false;
    }
    if (newWidth > 0 && newHeight > 0 && !(g_resolution.flags() & 1u)) {
        if (!ownerCheckpoint && cause == SurfaceRefreshCause::kSurfaceChanged)
            amcl::ohos::ApplyExpectedFrameRateHint(component, reason);
        return;
    }
    AmclWindowHostStats ownerStats{};
    amclWindowHostGetStats(&ownerStats);
    if (!ownerCheckpoint && cause == SurfaceRefreshCause::kSurfaceChanged &&
        newWidth > 0 && newHeight > 0 && ownerStats.livePresentationToken != 0) {
        // producer token 也会在首次 shader/资源加载前建立。只有本局曾确认目标 drawable
        // 才把系统尺寸变化视为有界运行事务；首帧前转向不能意外启用 30 秒终局。
        // 物理区域已变时先退休旧held并暂停新输入；producer在下一安全点配置和发布。
        if (g_realWidth != newWidth || g_realHeight != newHeight) {
            SuspendInputForGeometry();
        }
        // 零面积时owner可能已经停车，单纯等待swap会互等。先发布最后一次已配置的
        // 非零逻辑尺寸唤醒前端，保持输入暂停；不在UI线程改NativeWindow，也不宣称
        // 旧GPU资源仍可用。原resourceEpoch变化继续要求owner按既有流程退休/重建。
        const auto previous = g_resolution.applied();
        if ((g_width <= 0 || g_height <= 0) && previous.width > 0 && previous.height > 0) {
            SurfacePublicationMutationContext resume{window, previous.width, previous.height};
            const uint64_t resumed = ohos_surface_input_gate_update_transaction(component, window, UpdateSurfaceMutation, &resume);
            if (!resumed) {
                DisableCurrentInputSurfaceAfterLifecycleFailure(component, "resolution-resume-publication");
                return;
            }
            g_width = previous.width;
            g_height = previous.height;
            g_realWidth = newWidth;
            g_realHeight = newHeight;
            amcl::renderscale::PublishSnapshot(newWidth, newHeight, g_width, g_height);
            amcl::input::PlatformInputSurfaceChanged(static_cast<uint32_t>(g_width), static_cast<uint32_t>(g_height), resumed);
        }
        PublishResolutionWork();
        amcl::ohos::ApplyExpectedFrameRateHint(component, reason);
        return;
    }
    if (newWidth > 0 && newHeight > 0) {
        // prelaunch 重放和无 producer 的初始化也遵守“确认后恢复”规则。这里仍持 gate，
        // 先退休 held，再配置和发布。SET 失败分支保持关闭，等独立交付。
        SuspendInputForGeometry();
    }
    int publishWidth = newWidth;
    int publishHeight = newHeight;
    if (newWidth > 0 && newHeight > 0) {
        publishWidth = g_resolution.target().width;
        publishHeight = g_resolution.target().height;
    }
    bool geometryConfigured = alreadyConfigured || newWidth <= 0 || newHeight <= 0 ||
        ApplyRenderScaleGeometry(window, g_resolution.target(), g_resolution.revision());
    // 尚无生产者时可以明确尝试原生候选；它也必须成功SET并在首次呈现后确认。
    // 不把失败返回当作“系统应该仍是原生尺寸”。
    if (!geometryConfigured && ownerStats.livePresentationToken == 0 && g_resolution.target().scale != 1.0) {
        g_resolution.nativeFallback(newWidth, newHeight, "initial-geometry-rejected");
        publishWidth = g_resolution.target().width;
        publishHeight = g_resolution.target().height;
        geometryConfigured = ApplyRenderScaleGeometry(window, g_resolution.target(), g_resolution.revision());
    }
    if (!geometryConfigured) {
        RejectGeometryConfiguration(newWidth, newHeight);
        return;
    }

    const amcl::ohos::SurfacePublicationGeometry current{
        g_window, g_realWidth, g_realHeight, g_width, g_height};
    const amcl::ohos::SurfacePublicationGeometry next{
        window, newWidth, newHeight, publishWidth, publishHeight};
    if (!renewEglToken && amcl::ohos::SurfacePublicationUnchanged(current, next)) {
        if (newWidth > 0 && newHeight > 0) g_resolution.configured(expectedGeneration, g_resolution.revision());
        PublishResolutionWork();
        if (cause == SurfaceRefreshCause::kSurfaceChanged && !ownerCheckpoint) {
            const uint64_t count = ++g_idempotentSurfaceChanges;
            if (FirstOrPowerOfTwo(count)) {
                OH_LOG_INFO(LOG_APP,
                            "event=surface-changed-idempotent count=%{public}llu "
                            "generation=%{public}llu real=%{public}dx%{public}d "
                            "published=%{public}dx%{public}d",
                            (unsigned long long)count,
                            (unsigned long long)expectedGeneration, newWidth,
                            newHeight, publishWidth, publishHeight);
            }
            if (!ownerCheckpoint) amcl::ohos::ApplyExpectedFrameRateHint(component, reason);
        }
        return;
    }

    SurfacePublicationMutationContext mutationContext{
        window, publishWidth, publishHeight, renewEglToken};
    const uint64_t generation = ohos_surface_input_gate_update_transaction(
        component, window, UpdateSurfaceMutation, &mutationContext);
    if (generation == 0) {
        if (renewEglToken) {
            // 旧 owner 或失效令牌不能再申请换面。保持输入关闭，避免退回相同尺寸反复重试。
            g_resolution.requireRestart("egl-surface-renewal-rejected");
            AMCL_LOG_E(LOG_TAG, "[AMCL-RESOLUTION] reason=egl-surface-renewal-rejected generation=%{public}llu",
                static_cast<unsigned long long>(expectedGeneration));
            amcl_cursor_lock_set_surface(false);
            ohos_surface_input_gate_set_geometry_pending(true);
            PublishResolutionWork();
            return;
        }
        // This callback was already accepted as the current OS surface. Once
        // its geometry mutation fails, preserving the old gate would admit
        // later input under stale bounds/epoch. Reuse the authoritative clear
        // transaction: it invalidates the gate before its fallible broker
        // cleanup, so even generation exhaustion remains fail-closed.
        OH_LOG_ERROR(LOG_APP,
                     "SurfaceChanged mutation failed; input surface disabled "
                     "ptr=%{public}p expectedGeneration=%{public}llu "
                     "(%{public}dx%{public}d)",
                     window, (unsigned long long)expectedGeneration,
                     publishWidth, publishHeight);
        DisableCurrentInputSurfaceAfterLifecycleFailure(
            component, "surface-change-failed");
        return;
    }

    g_width = publishWidth;
    g_height = publishHeight;
    g_realWidth = newWidth;
    g_realHeight = newHeight;
    if (renewEglToken) {
        // 等下一张真实图像确认，不能沿用旧表面的手动调整资格。
        g_haveDrawableObservation = false;
        AMCL_LOG_I(LOG_TAG, "[AMCL-RESOLUTION] renew-egl request=%{public}llu oldGeneration=%{public}llu generation=%{public}llu logical=%{public}dx%{public}d",
            static_cast<unsigned long long>(g_resolution.revision()), static_cast<unsigned long long>(expectedGeneration),
            static_cast<unsigned long long>(generation), publishWidth, publishHeight);
    }
    amcl::renderscale::PublishSnapshot(newWidth, newHeight, publishWidth, publishHeight);
    if (newWidth > 0 && newHeight > 0) g_resolution.configured(generation, g_resolution.revision());
    PublishResolutionWork();
    OH_LOG_INFO(LOG_APP,
                "Surface changed: %{public}dx%{public}d generation=%{public}llu",
                g_width, g_height, (unsigned long long)generation);

    amcl::input::PlatformInputSurfaceChanged(
        static_cast<uint32_t>(g_width), static_cast<uint32_t>(g_height),
        generation);
    if (!ownerCheckpoint) amcl::ohos::ApplyExpectedFrameRateHint(component, reason);
}

/** 只由窗口变化和恢复边沿调用。GET 按平台约定先高后宽，使用实际窗口的独立强引用。
 * 不在 surface gate 或发布锁中查询平台。读取后同时核对资源、请求和当前活动组件。 */
static void ReviewScaledBuffer() {
    uint64_t generation = 0, revision = 0, stamp = 0;
    const auto* review = g_drawableReview.load(std::memory_order_acquire);
    if (!review) return;
    {
        SurfaceInputGateTransaction gate;
        if (!g_window || !g_component || !g_surfaceVisible || !g_resolution.needsBufferCheck() ||
            !g_reviewForeground.load(std::memory_order_acquire)) return;
        generation = g_resolution.generation();
        revision = g_resolution.revision();
        stamp = review->read();
        if (!amclReviewOpen(stamp) && !amclReviewWaiting(stamp)) {
            // 实际配置或换链尚未交还。期间既不查询驱动，也不丢弃唯一一次窗口通知。
            if (stamp && (stamp & AMCL_REVIEW_PHASE_MASK) != AMCL_REVIEW_TERMINAL)
                g_bufferReviewPending.store(true, std::memory_order_release);
            return;
        }
    }
    const auto* broker = amclWindowHostGetBroker();
    void* held = nullptr;
    uint64_t acquired = 0;
    int width = 0, height = 0;
    const bool retained = broker && broker->acquire(nullptr, 0, &held, &width, &height, &acquired) == 1;
    int32_t configuredHeight = 0, configuredWidth = 0;
    const bool valid = retained && acquired == generation &&
        OH_NativeWindow_NativeWindowHandleOpt(static_cast<OHNativeWindow*>(held),
            GET_BUFFER_GEOMETRY, &configuredHeight, &configuredWidth) == 0 && configuredHeight > 0 && configuredWidth > 0;
    {
        SurfaceInputGateTransaction gate;
        // 引用失败与查询失败都是未知。只在原组件和请求仍然有效时撤销旧图，不能裸读或释放借来的指针。
        const bool current = g_component && g_window && g_surfaceVisible &&
            g_reviewForeground.load(std::memory_order_acquire) &&
            (!retained || (held == g_window && acquired == generation)) &&
            ohos_surface_input_gate_accept(g_component, g_window) == generation &&
            generation == g_resolution.generation() && revision == g_resolution.revision();
        if (current && stamp != review->read()) {
            // 状态在锁外查询中推进，读数不再生效。只登记新复查，不能把旧读数放到新一轮。
            g_bufferReviewPending.store(true, std::memory_order_release);
        } else if (current && g_resolution.inspectBuffer(valid ? configuredWidth : 0, valid ? configuredHeight : 0)) {
            InvalidateDrawable();
            SuspendInputForGeometry();
            PublishResolutionWork();
            AMCL_LOG_I(LOG_TAG, "[AMCL-RESOLUTION] buffer-check logical=%{public}dx%{public}d read=%{public}dx%{public}d reapply=%{public}u",
                width, height, valid ? configuredWidth : 0, valid ? configuredHeight : 0, g_resolution.flags() & 1u);
        }
    }
    if (retained) broker->release(held);
}

static void OnSurfaceChanged(OH_NativeXComponent* component, void* window) {
    {
        SurfaceInputGateTransaction gateTransaction;
        const uint64_t expectedGeneration = ohos_surface_input_gate_accept(component, window);
        if (expectedGeneration == 0) {
            OH_LOG_WARN(LOG_APP, "Ignoring stale SurfaceChanged gate identity component=%{public}p ptr=%{public}p",
                        component, window);
            return;
        }
        RefreshPublishedSurfaceGeometry(component, window, expectedGeneration,
                                        SurfaceRefreshCause::kSurfaceChanged, "surface-changed");
    }
    ReviewScaledBuffer();
}

// 启动时机补偿入口（mc_launcher 在写完 AMCL_RENDER_SCALE 后同步调用，见
// render_scale.h）。与 surface 回调同一 JS/UI 线程序列，锁序也与回调一致。
extern "C" void amclRenderScaleReapplyForLaunch(void) {
    SurfaceInputGateTransaction gateTransaction;
    bool valid = false;
    g_clientWindow.reset();
    ohos_set_menu_geometry_blocked(false);
    g_resolution.beginLaunch(amcl::renderscale::ParseScale(getenv("AMCL_RENDER_SCALE"), &valid));
    g_haveDrawableObservation = false;
    g_recoveryDeadline.reset();
    InvalidateDrawable();
    PublishResolutionWork();
    if (g_component == nullptr || g_window == nullptr) {
        // surface 尚未创建（或已销毁）：之后的 OnSurfaceCreated 会读到刚写的 env。
        return;
    }
    const uint64_t expectedGeneration =
        ohos_surface_input_gate_accept(g_component, g_window);
    if (expectedGeneration == 0) return;
    RefreshPublishedSurfaceGeometry(g_component, g_window, expectedGeneration,
                                    SurfaceRefreshCause::kLaunchReplay,
                                    "render-scale-launch");
}

/** 渲染安全点不运行游戏回调；旧token和旧surface在gate内复核后才允许改变几何。 */
static int ResolutionCheckpoint(void* window, uint64_t generation, uint64_t token) {
    amcl::renderscale::ResolutionTarget candidate{};
    uint64_t revision = 0;
    {
        SurfaceInputGateTransaction transaction;
        AmclWindowHostStats stats{};
        amclWindowHostGetStats(&stats);
        if (!g_component || window != g_window || token != stats.livePresentationToken ||
            ohos_surface_input_gate_accept(g_component, window) != generation || !(g_resolution.flags() & 1u)) return 0;
        candidate = g_resolution.target();
        revision = g_resolution.revision();
        SuspendInputForGeometry();
    }
    // 调用方仍持强引用和当前呈现资格。驱动操作不占surface/input gate，UI不会因
    // producer配置等待而被锁住。期间UI可合并新请求/退休窗口；下面必须重新CAS。
    // 工作持有期横跨锁外 SET 与后续提交。晚到的配置可能已写入生产者，必须由最新 owner 复核。
    const auto* api = g_drawableReview.load(std::memory_order_acquire);
    const auto change = api ? api->beginChange() : 0;
    if (!change) return -1;
    struct ChangeScope {
        const AmclDrawableReviewV1* api;
        uint64_t ticket;
        ~ChangeScope() { api->endChange(ticket); }
    } changeScope{api, change};
    const bool configured = ApplyRenderScaleGeometry(window, candidate, revision);
    SurfaceInputGateTransaction transaction;
    AmclWindowHostStats stats{};
    amclWindowHostGetStats(&stats);
    if (!g_component || window != g_window || token != stats.livePresentationToken ||
        ohos_surface_input_gate_accept(g_component, window) != generation ||
        revision != g_resolution.revision() || !(g_resolution.flags() & 1u)) return 0;
    if (!configured) {
        RejectGeometryConfiguration(candidate.displayWidth, candidate.displayHeight);
        return -1;
    }
    RefreshPublishedSurfaceGeometry(g_component, window, generation, SurfaceRefreshCause::kSurfaceChanged,
        "render-scale-owner", candidate.displayWidth, candidate.displayHeight, true, true,
        g_resolution.needsEglRebuild() ? token : 0);
    return g_resolution.phase() == amcl::renderscale::ResolutionPhase::kAwaitingDrawable ||
        g_resolution.phase() == amcl::renderscale::ResolutionPhase::kRestoring ? 1 : -1;
}

// V1 保留二进制前缀。缺少复查号的旧回报没有给本次受管会话放行的权限。
static void ResolutionDrawableObserved(void*, uint64_t, uint64_t, int, int, uint32_t) { }

/** 只有原窗口所有者带回的当次实际结果能提交。发布交互前还会核对最终复查值。 */
static int ResolutionPresented(void* window, uint64_t generation, uint64_t token, uint64_t stamp,
                               int width, int height, uint32_t source) {
    SurfaceInputGateTransaction transaction;
    const auto* api = g_drawableReview.load(std::memory_order_acquire);
    if (!api || !g_surfaceVisible || !g_reviewForeground.load(std::memory_order_acquire) ||
        !g_component || window != g_window || stamp != api->read() ||
        ohos_surface_input_gate_accept(g_component, window) != generation) return 0;
    AmclWindowHostStats stats{};
    amclWindowHostGetStats(&stats);
    if (!token || token != stats.livePresentationToken) return 0;
    MaintainResolutionLocked();
    const auto verdict = amcl::renderscale::CommitDrawable(g_resolution, *api, stamp, generation, width, height, source);
    using amcl::renderscale::DeliveryResult;
    if (verdict == DeliveryResult::kIgnored) return 0;
    const auto& target = g_resolution.applied();
    const uint64_t after = api->read();
    // 只有本次条件提交的直接后继可以续接已采用的帧。夹进来的撤销由下轮重新观察。
    if (after / AMCL_REVIEW_SERIAL == stamp / AMCL_REVIEW_SERIAL + 1 &&
        (verdict == DeliveryResult::kConfirmed || verdict == DeliveryResult::kWaiting)) {
        g_clientWindow.presented(stamp, after, generation, target.width, target.height);
        ohos_set_menu_geometry_blocked(g_clientWindow.blocked());
    }
    PublishResolutionWork();
    const auto phase = g_resolution.phase();
    if (verdict == DeliveryResult::kConfirmed) {
        g_haveDrawableObservation = true;
        g_recoveryDeadline.reset();
        ohos_surface_input_gate_set_geometry_pending(false);
    } else if (verdict == DeliveryResult::kFailed) {
        ohos_cancel_all_input(AMCL_INPUT_CANCEL_SURFACE_LOST);
        ohos_surface_input_gate_set_geometry_pending(true);
    }
    // 每轮只记录首次不匹配与状态变化。分享日志也要能区分目标、实际图像和恢复动作。
    if (g_resolution.attempts() == 1 || !(g_resolution.flags() & 2u)) {
        const auto& applied = g_resolution.applied();
        AMCL_LOG_I(LOG_TAG,
            "[AMCL-RESOLUTION] observed request=%{public}llu generation=%{public}llu source=%{public}u actual=%{public}dx%{public}d phase=%{public}d reason=%{public}s display=%{public}dx%{public}d logical=%{public}dx%{public}d failures=%{public}u action=%{public}s",
            static_cast<unsigned long long>(g_resolution.revision()), static_cast<unsigned long long>(generation),
            source, width, height, static_cast<int>(phase), g_resolution.reason(), applied.displayWidth, applied.displayHeight,
            applied.width, applied.height, g_resolution.attempts(),
            g_resolution.needsEglRebuild() ? "renew-egl" : (g_resolution.flags() & 1u) ? "restore-scale" : "none");
    }
    return verdict == DeliveryResult::kConfirmed && amclReviewOpen(api->read()) ? 1 : 0;
}

/** 电脑的比例在启动时冻结。只限制手动请求，窗口调整和 Surface 恢复仍走原事务。 */
static bool AllowsManualResolutionChange() {
    static const bool desktop = [] {
        const char* type = OH_GetDeviceType();
        return type != nullptr && std::strcmp(type, "2in1") == 0;
    }();
    return !desktop;
}

extern "C" bool amclResolutionRequestPercent(double percent) {
    if (!AllowsManualResolutionChange()) return false;
    SurfaceInputGateTransaction transaction;
    if (!g_geometryClientRegistered || !g_haveDrawableObservation || !g_component || !g_window ||
        g_resolution.phase() == amcl::renderscale::ResolutionPhase::kRestartRequired ||
        ohos_surface_input_gate_accept(g_component, g_window) == 0) return false;
    const bool accepted = g_resolution.request(percent / 100.0, g_surfaceWidth, g_surfaceHeight);
    if (accepted) {
        InvalidateDrawable();
        SuspendInputForGeometry();
    }
    PublishResolutionWork();
    return accepted;
}

// 只有显式维护工作推进时间和触发结束。UI 读取 JSON 没有状态机副作用。
// Ability 前台边沿来自帧率锁域，只允许原子撤销。此处拿到 surface gate 后再处理输入释放。
static void MaintainResolutionLocked() {
    const auto* api = g_drawableReview.load(std::memory_order_acquire);
    const uint64_t stamp = api ? api->read() : 0;
    const bool foreground = g_reviewForeground.load(std::memory_order_acquire);
    const bool visible = foreground && g_surfaceVisible && g_component && g_window &&
        g_surfaceWidth > 0 && g_surfaceHeight > 0;
    const int64_t now = ResolutionNowNs();
    if (g_resumeBoundary.exchange(false, std::memory_order_acq_rel)) g_recoveryDeadline.reset();
    if (stamp && !amclReviewOpen(stamp) && g_resolution.recheck()) {
        SuspendInputForGeometry();
        PublishResolutionWork();
    }
    g_recoveryDeadline.observe(visible && g_resolution.flags() && g_resolution.hasConfirmedDuringLaunch(), now);
    const bool exhausted = (stamp & AMCL_REVIEW_PHASE_MASK) == AMCL_REVIEW_TERMINAL;
    if (g_resolution.phase() == amcl::renderscale::ResolutionPhase::kRestartRequired) return;
    if (exhausted || g_recoveryDeadline.elapsed(now)) {
        g_resolution.requireRestart(exhausted ? "drawing-review-exhausted" : "geometry-confirmation-timeout");
        if (api) api->invalidate(0);
        SuspendInputForGeometry();
        amcl_cursor_lock_set_surface(false);
        g_recoveryDeadline.reset();
        PublishResolutionWork();
        AMCL_LOG_E(LOG_TAG, "[AMCL-RESOLUTION] reason=%{public}s request=%{public}llu generation=%{public}llu",
            g_resolution.reason(), static_cast<unsigned long long>(g_resolution.revision()),
            static_cast<unsigned long long>(g_resolution.generation()));
    }
}

extern "C" void amclResolutionMaintain(void) {
    if (g_bufferReviewPending.exchange(false, std::memory_order_acq_rel)) ReviewScaledBuffer();
    SurfaceInputGateTransaction transaction;
    MaintainResolutionLocked();
}

/** 在既有 Host 心跳中按需领取一次真实游戏读数。持锁期间只交换小型请求，不进 JNI 或等待游戏线程。 */
extern "C" void amclMaintainClientWindow(uint32_t scope) {
    if (!scope) return;
    SurfaceInputGateTransaction transaction;
    if (scope != amcl_game_gui_capture_session()) return;
    const auto* api = g_drawableReview.load(std::memory_order_acquire);
    const bool visible = api && g_window && g_component && g_surfaceVisible &&
        g_reviewForeground.load(std::memory_order_acquire) && g_surfaceWidth > 0 && g_surfaceHeight > 0;
    g_clientWindow.attach(scope);
    const auto before = g_clientWindow.phase();
    const auto pending = g_clientWindow.pendingId();
    g_clientWindow.maintain(visible, ResolutionNowNs());
    if (pending && !g_clientWindow.pendingId()) amcl::gui::CancelClientSize(pending);
    if (!visible || !g_resolution.hasConfirmedDrawable()) return;
    const uint64_t stamp = api->read();
    if (!amclReviewOpen(stamp)) return;
    const auto& target = g_resolution.applied();
    // 首次心跳可能晚于真实首帧，补登记当前已确认的目标。相同提交不会重复发起读取。
    g_clientWindow.presented(0, stamp, g_resolution.generation(), target.width, target.height);
    const auto job = g_clientWindow.request(api);
    amcl::window::ClientSizeSample sample{};
    const bool received = job.id && amcl::gui::PollClientSize(job, sample) && g_clientWindow.accept(job, sample);
    if (received || before != g_clientWindow.phase()) {
        const auto& actual = g_clientWindow.sample();
        AMCL_LOG_I(LOG_TAG, "[AMCL-RESOLUTION] client=%{public}s generation=%{public}llu window=%{public}u "
            "logical=%{public}dx%{public}d game=%{public}dx%{public}d framebuffer=%{public}dx%{public}d "
            "gui=%{public}dx%{public}d result=%{public}d",
            g_clientWindow.status(), static_cast<unsigned long long>(g_resolution.generation()), actual.windowId,
            target.width, target.height, actual.width, actual.height, actual.framebufferWidth, actual.framebufferHeight,
            actual.guiWidth, actual.guiHeight, actual.status);
    }
    ohos_set_menu_geometry_blocked(g_clientWindow.blocked());
    if (received && g_clientWindow.phase() == amcl::window::WindowAdoption::Phase::Redraw) {
        // 使用现有主目标复查及过渡图保护。绝不由 Java 回执直接解锁输入。
        MaintainResolutionLocked();
    }
}

/** 只申请复核本轮活动窗口，不改比例、分辨率、绑定或玩家设置。 */
extern "C" bool amclResolutionRecheck(void) {
    ReviewScaledBuffer();
    SurfaceInputGateTransaction transaction;
    const auto* api = g_drawableReview.load(std::memory_order_acquire);
    if (!api || !g_component || !g_window || !g_surfaceVisible ||
        !g_reviewForeground.load(std::memory_order_acquire) ||
        g_resolution.phase() == amcl::renderscale::ResolutionPhase::kRestartRequired) return false;
    // 重复复查不触发无依据的 SET，不重新授予故障额度或抢走在途帧。
    const auto stamp = api->read();
    if (amclReviewOpen(stamp) && !api->invalidate(stamp)) return false;
    g_clientWindow.retryFailed();
    MaintainResolutionLocked();
    return g_resolution.phase() != amcl::renderscale::ResolutionPhase::kRestartRequired;
}

/** Show/Hide 只为当前组件与物理窗口登记。零面积和销毁仍由原发布流程负责。 */
static bool SurfaceVisibilityChanged(OH_NativeXComponent* component, void* window, bool visible) {
    SurfaceInputGateTransaction transaction;
    if (!component || !window || component != g_component || window != g_window ||
        !ohos_surface_input_gate_accept(component, window) || g_surfaceVisible == visible) return false;
    g_surfaceVisible = visible;
    InvalidateDrawable();
    MaintainResolutionLocked();
    if (visible) {
        // 仅在 UI 系统回调内重采实际显示区域，不能在呈现线程或 ArkTS 心跳中调用组件。
        RefreshPublishedSurfaceGeometry(component, window, ohos_surface_input_gate_accept(component, window),
            SurfaceRefreshCause::kSurfaceChanged, "surface-show");
    }
    return true;
}
static void OnSurfaceShown(OH_NativeXComponent* component, void* window) {
    if (SurfaceVisibilityChanged(component, window, true)) ReviewScaledBuffer();
}
static void OnSurfaceHidden(OH_NativeXComponent* component, void* window) {
    SurfaceVisibilityChanged(component, window, false);
}

extern "C" const char* amclResolutionStatusJson(void) {
    SurfaceInputGateTransaction transaction;
    const auto* review = g_drawableReview.load(std::memory_order_acquire);
    const uint64_t stamp = review ? review->read() : 0;
    const bool drawable = amclReviewOpen(stamp) && g_resolution.hasConfirmedDrawable();
    const bool valid = drawable && !g_clientWindow.blocked();
    // 旧窗口即使同尺寸也不可对外显示为本次已核实。
    const bool sameMapping = g_clientWindow.belongsTo(g_resolution.generation(), stamp);
    const auto sample = sameMapping ? g_clientWindow.sample() : amcl::window::ClientSizeSample{};
    const bool awaiting = !valid && (g_resolution.phase() == amcl::renderscale::ResolutionPhase::kConfirmed ||
        g_resolution.phase() == amcl::renderscale::ResolutionPhase::kRejected);
    static thread_local std::string result;
    const char* phaseNames[] = {"idle", "pending", "awaiting-drawable", "confirmed", "rejected", "restoring", "restart-required", "suspended"};
    const auto& applied = g_resolution.applied();
    std::ostringstream json;
    json << "{\"schema\":1,\"requestId\":\"" << g_resolution.revision() << "\",\"generation\":\"" << g_resolution.generation()
         << "\",\"phase\":\"" << (awaiting ? "awaiting-drawable" : phaseNames[static_cast<unsigned>(g_resolution.phase())])
         << "\",\"reviewId\":\"" << stamp << "\",\"everConfirmed\":" << (g_resolution.hasConfirmedDuringLaunch() ? "true" : "false")
         << ",\"interactive\":" << (valid ? "true" : "false")
         << ",\"drawableConfirmed\":" << (drawable ? "true" : "false")
         << ",\"coordinateState\":\"" << (sameMapping ? g_clientWindow.status() : "compatible") << "\""
         << ",\"gameWindowWidth\":" << sample.width
         << ",\"gameWindowHeight\":" << sample.height
         << ",\"requestedPercent\":" << g_resolution.desiredScale() * 100.0
         << ",\"configuredPercent\":" << applied.scale * 100.0
         << ",\"displayWidth\":" << g_surfaceWidth << ",\"displayHeight\":" << g_surfaceHeight
         << ",\"logicalWidth\":" << applied.width << ",\"logicalHeight\":" << applied.height
         << ",\"actualWidth\":" << (awaiting && !drawable ? 0 : g_resolution.actualWidth()) << ",\"actualHeight\":" << (awaiting && !drawable ? 0 : g_resolution.actualHeight())
         << ",\"actualSource\":" << (awaiting && !drawable ? 0 : g_resolution.observationSource())
         << ",\"canRequest\":" << (AllowsManualResolutionChange() && g_geometryClientRegistered &&
                                     g_haveDrawableObservation ? "true" : "false")
         << ",\"virtualWindowManaged\":" << (g_resolution.virtualWindowManaged() ? "true" : "false")
         << ",\"reason\":\"" << g_resolution.reason() << "\"}";
    result = json.str();
    return result.c_str();
}

static void OnSurfaceDestroyed(OH_NativeXComponent* component, void* window) {
    SurfaceInputGateTransaction gateTransaction;
    AMCL_LOG_I(LOG_TAG, "OnSurfaceDestroyed");

    // OHOS supplies no publication token to this callback. Matching destroy is
    // accepted only for the active identity; once retired, the exact pointer
    // pair is quarantined and can never activate a later surface. This trades a
    // rare same-address recreation for deterministic fail-closed behavior.
    const uint64_t expectedGeneration =
        ohos_surface_input_gate_accept(component, window);
    if (expectedGeneration == 0) {
        OH_LOG_WARN(LOG_APP,
                    "Ignoring stale SurfaceDestroyed gate identity "
                    "component=%{public}p ptr=%{public}p",
                    component, window);
        return;
    }

    g_surfaceVisible = false;
    InvalidateDrawable();
    SurfacePublicationMutationContext mutationContext{window, 0, 0};
    const uint64_t generation = ohos_surface_input_gate_clear_transaction(
        component, window, ClearSurfaceMutation, &mutationContext);
    if (generation == 0) {
        // Identity acceptance above proves this is the current OS destroy, not a
        // stale callback. GLFW publication cleanup may have failed (notably at
        // generation exhaustion), but restoring the gate would admit input to a
        // dead surface. Continue typed/legacy teardown and clear compatibility
        // snapshots; the native publication remains an observable fail-closed
        // cleanup failure rather than being treated as a live surface.
        OH_LOG_ERROR(LOG_APP,
                     "SurfaceDestroyed publication clear failed; input remains "
                     "permanently inactive ptr=%{public}p expectedGeneration=%{public}llu",
                     window, (unsigned long long)expectedGeneration);
    }
    // ClearCurrent invalidated the authoritative surface identity before its
    // fallible broker mutation. Publish inactive immediately, even when the
    // broker cleanup above returned zero.
    PublishInputForegroundSurfaceState(false, "surface-destroyed");
    amcl::ohos::SetFrameRateSurfaceReady(component, false,
                                         "surface-destroyed");

    // The matching destroy always closes typed and legacy state, regardless of
    // publication cleanup success. The clear transaction invalidated the gate
    // before mutation, so no new callback can race this zero-held boundary.
    amcl::input::PlatformInputSurfaceDestroyed(
        generation != 0u ? generation : expectedGeneration);
    ohos_cancel_all_input(AMCL_INPUT_CANCEL_SURFACE_LOST);
    g_window = nullptr;
    g_width = 0;
    g_height = 0;
    g_realWidth = 0;
    g_realHeight = 0;
    g_component = nullptr;
    // 映射快照随 surface 一起失效；下一个 surface 的 Created 会重新发布。
    // 销毁不触碰环境（I27-05）：窗口指针与尺寸都只在窗口宿主快照里，清除快照即可。
    amcl::renderscale::ResetSnapshot();
    g_resolution.suspend();
    g_surfaceWidth = g_surfaceHeight = 0;
    g_haveDrawableObservation = false;
    PublishResolutionWork();
    ohos_surface_input_gate_set_geometry_pending(false);
    AMCL_LOG_I(LOG_TAG, "Surface snapshot cleared generation=%{public}llu",
                (unsigned long long)generation);
}

static void OnFocus(OH_NativeXComponent* component, void* window) {
    SurfaceInputGateTransaction gateTransaction;
    ohos_surface_input_gate_log_focus_edge(true, component, window);
    if (ohos_surface_input_gate_accept(component, window) == 0) return;
    amcl_cursor_lock_set_focus(true);
    amcl::input::PlatformInputFocusChanged(true);
    PublishInputForegroundFocusState(amcl::ohos::ComponentFocus::Focused,
                                     "focus");
    amcl::ohos::SetFrameRateFocused(component, true, "focus");
}

static void OnBlur(OH_NativeXComponent* component, void* window) {
    SurfaceInputGateTransaction gateTransaction;
    ohos_surface_input_gate_log_focus_edge(false, component, window);
    if (ohos_surface_input_gate_accept(component, window) == 0) return;
    // 组件失焦先关闭原生capture准入；窗口仍获焦也不能被迟到的ArkTS心跳再次加锁。
    amcl_cursor_lock_set_focus(false);
    // Publish typed focus loss before releasing legacy owners while the same
    // surface gate transaction excludes new ingress. This ordering lets the
    // host synthesize typed releases/reset first, then cancelAll makes the
    // legacy ledger reach the same zero-held boundary before callbacks resume.
    amcl::input::PlatformInputFocusChanged(false);
    PublishInputForegroundFocusState(amcl::ohos::ComponentFocus::Blurred,
                                     "blur");
    ohos_cancel_all_input(AMCL_INPUT_CANCEL_FOCUS_LOST);
    // XComponent失焦并不证明系统窗口失焦；上面的主动解锁若失败，保留原窗口清理目标。
    // 只有真实窗口失焦通知才可确认平台自动释放，不能在这里把待办当成已经完成。
    amcl::ohos::SetFrameRateFocused(component, false, "blur");
}

// ==================== XComponent 回调表 ====================
static OH_NativeXComponent_Callback g_xcomponentCallbacks = {
    .OnSurfaceCreated = OnSurfaceCreated,
    .OnSurfaceChanged = OnSurfaceChanged,
    .OnSurfaceDestroyed = OnSurfaceDestroyed,
    .DispatchTouchEvent = OnDispatchTouchEvent,
};

// Phase E.2（键鼠适配 2026-05-29）：鼠标事件走专门通道。
// 之前注释里假设鼠标会经 DispatchTouchEvent 上报，真机日志证实**鼠标左键根本不会**
// 触发 onMouse（ArkUI 把鼠标左键当触摸事件路径）；要保证左键能在 grabbed 模式下
// 正常发到 MC，必须直接注册 native DispatchMouseEvent 回调。
static OH_NativeXComponent_MouseEvent_Callback g_mouseCallbacks = {
    .DispatchMouseEvent = OnDispatchMouseEvent,
    .DispatchHoverEvent = OnDispatchHoverEvent,
};

// ==================== NAPI 注册 ====================
static napi_value MakeBoolean(napi_env env, bool value) {
    napi_value result = nullptr;
    if (napi_get_boolean(env, value, &result) != napi_ok) {
        return nullptr;
    }
    return result;
}

static napi_value SetOhosFrameRateForeground(napi_env env,
                                             napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2] = {nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok ||
        argc != 2) {
        return MakeBoolean(env, false);
    }

    int32_t source = 0;
    bool foreground = false;
    if (napi_get_value_int32(env, argv[0], &source) != napi_ok ||
        napi_get_value_bool(env, argv[1], &foreground) != napi_ok ||
        source <= 0) {
        return MakeBoolean(env, false);
    }
    return MakeBoolean(env, amcl::ohos::SetFrameRateForegroundSource(
                                static_cast<uint32_t>(source), foreground,
                                foreground ? "ability-foreground"
                                           : "ability-background"));
}

static napi_value SetOhosFrameRateCap(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok ||
        argc != 1) {
        return MakeBoolean(env, false);
    }

    int32_t cap = 0;
    if (napi_get_value_int32(env, argv[0], &cap) != napi_ok) {
        return MakeBoolean(env, false);
    }
    return MakeBoolean(
        env, amcl::ohos::SetRuntimeFrameRateCap(cap, "runtime-cap"));
}

static napi_value RefreshOhosFrameRateHint(napi_env env,
                                           napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2] = {nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok ||
        argc > 2) {
        return MakeBoolean(env, false);
    }
    int32_t displayRate = 0;
    if (argc >= 1 &&
        napi_get_value_int32(env, argv[0], &displayRate) != napi_ok) {
        return MakeBoolean(env, false);
    }
    // 兼容旧的无参/单参调用；第二值必须是精确档位，0用于当前窗口撤回投票。
    std::optional<int32_t> supportedFixedRate;
    if (argc == 2) {
        double rate = 0;
        if (napi_get_value_double(env, argv[1], &rate) != napi_ok ||
            !(rate >= 0 && rate <= amcl::ohos::kMaximumFixedRefreshRate) ||
            rate != static_cast<int32_t>(rate)) {
            return MakeBoolean(env, false);
        }
        supportedFixedRate = static_cast<int32_t>(rate);
    }
    return MakeBoolean(
        env, amcl::ohos::RefreshExpectedFrameRateHintForDisplayRate(
                 displayRate, "display-change", supportedFixedRate));
}

static constexpr napi_property_descriptor kOhosRuntimeDescriptors[] = {
    {"setOhosFrameRateForeground", nullptr, SetOhosFrameRateForeground,
     nullptr, nullptr, nullptr, napi_default, nullptr},
    {"setOhosFrameRateCap", nullptr, SetOhosFrameRateCap, nullptr, nullptr,
     nullptr, napi_default, nullptr},
    {"refreshOhosFrameRateHint", nullptr, RefreshOhosFrameRateHint, nullptr,
     nullptr, nullptr, napi_default, nullptr},
};

extern "C" void RegisterXComponent(napi_env env, napi_value exports) {
    // 进程级环境（重启标记槽位与各描述符）已由 napi_entry.cpp 的 Init 第一步发布（I27-05），
    // 早于下面注册的任何 surface 回调；这里只注册回调，不触碰进程环境的名字集合。
    const napi_status runtimeStatus = napi_define_properties(
        env, exports,
        sizeof(kOhosRuntimeDescriptors) / sizeof(kOhosRuntimeDescriptors[0]),
        kOhosRuntimeDescriptors);
    if (runtimeStatus != napi_ok) {
        OH_LOG_WARN(LOG_APP,
                    "OHOS runtime NAPI registration failed (status=%{public}d)",
                    static_cast<int>(runtimeStatus));
    }

    napi_value exportInstance = nullptr;
    OH_NativeXComponent* nativeXComponent = nullptr;

    napi_status status = napi_get_named_property(env, exports, OH_NATIVE_XCOMPONENT_OBJ, &exportInstance);
    if (status != napi_ok) {
        OH_LOG_WARN(LOG_APP, "No XComponent object found in exports, skipping registration (status=%{public}d)", (int)status);
        return;
    }

    napi_valuetype type = napi_undefined;
    napi_typeof(env, exportInstance, &type);
    if (type == napi_undefined || type == napi_null) {
        OH_LOG_WARN(LOG_APP, "XComponent export is undefined/null, skipping");
        return;
    }

    void* nativePtr = nullptr;
    status = napi_unwrap(env, exportInstance, &nativePtr);
    if (status != napi_ok || nativePtr == nullptr) {
        OH_LOG_WARN(LOG_APP, "napi_unwrap failed (status=%{public}d), skipping XComponent registration", (int)status);
        return;
    }
    nativeXComponent = (OH_NativeXComponent*)nativePtr;

    amcl::ohos::RegisterFrameRateComponent(nativeXComponent);
    OH_NativeXComponent_RegisterCallback(nativeXComponent, &g_xcomponentCallbacks);
    // API 12 起提供。即便注册失败，Ability 的真实前后台边沿仍能使旧交付失效。
    const int show = OH_NativeXComponent_RegisterSurfaceShowCallback(nativeXComponent, OnSurfaceShown);
    const int hide = OH_NativeXComponent_RegisterSurfaceHideCallback(nativeXComponent, OnSurfaceHidden);
    if (show || hide) {
        AMCL_LOG_W(LOG_TAG, "Surface visibility registration incomplete show=%{public}d hide=%{public}d", show, hide);
    }
    // Phase E.2：注册 native 鼠标 / 悬浮通道。部分 API 24 设备会注册成功却为按钮
    // 上报 NONE/NONE；按钮边沿因此还要与 ArkUI onMouse 做 first-valid-source 仲裁，
    // 不能再把 mr==0 当作 native 按钮一定可用。
    int32_t mr = OH_NativeXComponent_RegisterMouseEventCallback(nativeXComponent, &g_mouseCallbacks);
    // 2026-05-29：注册 UIInputEvent(AXIS) 回调收滚轮。鼠标滚轮不在 MouseEvent 结构体里
    // （它只有 x/y/action/button），必须走这条 axis 通道，否则滚轮的物理移动会被
    // DispatchTouchEvent 当触摸 MOVE → grabbed 模式转视角（"滚轮上下移动视角"的真凶）。
    int32_t ar = OH_NativeXComponent_RegisterUIInputEventCallback(
        nativeXComponent, OnUIInputEvent, ARKUI_UIINPUTEVENT_TYPE_AXIS);
#if AMCL_INPUT_GATE0_TELEMETRY
    // The API-23 SDK contract says RegisterUIInputEventCallback currently
    // supports AXIS only. Rich mouse fields therefore come from the exact
    // production ArkTS .onMouse callback through a read-only NAPI probe.
    amcl_gate0_trace_probe_ready();
#endif
    const int32_t focusResult =
        OH_NativeXComponent_RegisterFocusEventCallback(nativeXComponent, OnFocus);
    const int32_t blurResult =
        OH_NativeXComponent_RegisterBlurEventCallback(nativeXComponent, OnBlur);
    // No frame callback is registered: focus, Ability and surface transitions
    // update one scheduler hint around Minecraft's existing render loop.
    OH_LOG_INFO(LOG_APP,
                "XComponent callbacks registered (mouse=%{public}d, "
                "axis=%{public}d, focus=%{public}d, blur=%{public}d)",
                mr, ar, focusResult, blurResult);
}
