#pragma once
#include "render_scale.h"
#include <cmath>
#include <cstdint>

namespace amcl::renderscale {

/** 一次政策计算的候选；它不代表平台已分配图像。所有尺寸均为当前组件局部物理px。 */
struct ResolutionTarget {
    int displayWidth = 0, displayHeight = 0;
    int width = 0, height = 0;
    double scale = 1.0;
};

enum class ResolutionPhase { kIdle, kPending, kAwaitingDrawable, kConfirmed, kRejected, kRestoring, kRestartRequired, kSuspended };

/**
 * 无平台依赖的分辨率事务状态。由XComponent的surface gate串行调用；本类不拥有窗口、
 * 不设置环境变量、不调用游戏回调。generation绑定平台发布，revision绑定用户请求。
 * 每笔请求只补救一次。改变比例失败时恢复已确认比例，窗口变化或首次 EGL 尺寸
 * 不匹配时请求原 owner 重建表面。两种恢复都要重新观测，不能凭旧句柄放行。
 */
class ResolutionState {
public:
    static constexpr uint32_t kMaxObservationAttempts = 30;

    void beginLaunch(double scale) {
        *this = ResolutionState{};
        desiredScale_ = validScale(scale) ? scale : 1.0;
        virtualWindowManaged_ = desiredScale_ < 1.0;
    }

    bool request(double scale, int width, int height) {
        // ArkUI 已终止本局交互，旋转、缩放和重建 Surface 都不能在本局单独恢复 Native 准入。
        if (phase_ == ResolutionPhase::kRestartRequired || !validScale(scale) ||
            width <= 0 || height <= 0 || revision_ == UINT64_MAX) return false;
        if (phase_ == ResolutionPhase::kPending && target_.scale == scale &&
            target_.displayWidth == width && target_.displayHeight == height) return true;
        ++revision_;
        desiredScale_ = scale;
        // 游戏可能保存了进入全屏前的旧L尺寸；恢复100%也不能把旧L当物理窗口尺寸。
        // 本局一旦使用虚拟分辨率，显示区域始终由宿主/系统窗口管理，下一局重新判定。
        virtualWindowManaged_ = virtualWindowManaged_ || scale < 1.0;
        target_ = makeTarget(scale, width, height);
        correcting_ = false;
        restoring_ = false;
        rebuilding_ = false;
        reason_ = "";
        phase_ = ResolutionPhase::kPending;
        return true;
    }

    /** 平台尺寸变化重算同一用户政策；零尺寸只暂停，后续可恢复时重新计算。 */
    void displayChanged(int width, int height) {
        if (width <= 0 || height <= 0) { suspend(); return; }
        if (phase_ == ResolutionPhase::kRestartRequired) return;
        // 重复平台回调不能重试失败请求，也不取消正在确认的事务。
        if (target_.displayWidth == width && target_.displayHeight == height &&
            phase_ != ResolutionPhase::kIdle && phase_ != ResolutionPhase::kSuspended) return;
        request(desiredScale_, width, height);
    }

    /** 只撤销当前交付证明。Home、同尺寸转屏和内部换链不伪造请求，不换发布代次，
     * 也不刷新正在等待的失败次数、补救额度与上一次真实成功的政策。
     */
    bool recheck() {
        if (!generation_ || (phase_ != ResolutionPhase::kConfirmed && phase_ != ResolutionPhase::kRejected))
            return false;
        const bool rejected = phase_ == ResolutionPhase::kRejected;
        actualWidth_ = actualHeight_ = 0;
        observationSource_ = 0;
        restoring_ = rejected;
        rebuilding_ = false;
        phase_ = rejected ? ResolutionPhase::kRestoring : ResolutionPhase::kAwaitingDrawable;
        return true;
    }

    /** 只在可能改变缓冲配置的事件后使用，GET 读到配置不等于看到了实际图像。
     * 缩放窗口的物理区域和逻辑尺寸已独立确认，平台把缓冲写回物理尺寸才申请重配。
     * 其它值包括合法的预旋转图像，不能据此设置新尺寸或直接触发 EGL 换面。 */
    bool inspectBuffer(int width, int height) {
        if (!needsBufferCheck() || (width == applied_.width && height == applied_.height)) return false;
        if (width != applied_.displayWidth || height != applied_.displayHeight) return recheck();
        if (remedyUsed_) return recheck();
        // 保留请求序号与本次恢复额度。复写原目标不发布新窗口，也不能沿用旧图放行。
        correcting_ = true;
        target_ = applied_;
        restoring_ = phase_ == ResolutionPhase::kRejected;
        actualWidth_ = actualHeight_ = 0;
        observationSource_ = 0;
        phase_ = ResolutionPhase::kPending;
        return true;
    }
    bool needsBufferCheck() const {
        return generation_ && !correcting_ && !restoring_ && !rebuilding_ &&
            (phase_ == ResolutionPhase::kConfirmed || phase_ == ResolutionPhase::kRejected ||
             phase_ == ResolutionPhase::kAwaitingDrawable) &&
            (applied_.width != applied_.displayWidth || applied_.height != applied_.displayHeight);
    }

    /** 首次配置失败时回到原生候选；实际原生图像确认前不声称已恢复。 */
    void nativeFallback(int width, int height, const char* reason) {
        if (phase_ == ResolutionPhase::kRestartRequired) return;
        target_ = makeTarget(1.0, width, height);
        restoring_ = true;
        reason_ = reason;
    }

    void requireRestart(const char* reason) {
        if (phase_ == ResolutionPhase::kRestartRequired) return;
        reason_ = reason;
        phase_ = ResolutionPhase::kRestartRequired;
    }

    /** SET成功且窗口/input同代发布后调用；实际图像资格清空，等待owner读回。 */
    bool configured(uint64_t generation, uint64_t revision) {
        if (generation == 0 || revision != revision_ || phase_ != ResolutionPhase::kPending) return false;
        // 原地重试相同尺寸不会改变旧 EGLSurface，必须看到新资源对应的发布代次。
        if (rebuilding_ && generation <= generation_) return false;
        // 只有实际进入一次补救才开始第二轮观测，重新发布同一候选不能反复领取预算。
        if ((restoring_ || rebuilding_ || correcting_) && !remedyUsed_) {
            remedyUsed_ = true;
            attempts_ = 0;
        }
        applied_ = target_;
        generation_ = generation;
        actualWidth_ = actualHeight_ = 0;
        observationSource_ = 0;
        phase_ = restoring_ || rebuilding_ ? ResolutionPhase::kRestoring : ResolutionPhase::kAwaitingDrawable;
        return true;
    }

    // SET 报错可能已有部分属性落地。只允许当前呈现者在下一安全点恢复一次此前
    // 确认过的政策。失去物理区域、恢复失败、换面失败或补救耗尽必须保持关闭。
    void rejected(const char* reason) {
        if (phase_ == ResolutionPhase::kRestartRequired) return;
        reason_ = reason;
        actualWidth_ = actualHeight_ = 0;
        observationSource_ = 0;
        if (!haveConfirmed_ || !generation_ || correcting_ || restoring_ || rebuilding_ || remedyUsed_ ||
            target_.displayWidth != confirmed_.displayWidth || target_.displayHeight != confirmed_.displayHeight) {
            requireRestart(reason);
            return;
        }
        target_ = confirmed_;
        restoring_ = true;
        phase_ = ResolutionPhase::kPending;
    }

    /** 尺寸证据与操作身份分开。运行时只由完成归属核验的 EGL/Vulkan 主目标交付调用。 */
    bool observe(uint64_t generation, int width, int height, uint32_t source) {
        const bool actual = (source == 1u || source == 2u) && width > 0 && height > 0;
        const bool queryFailed = source == 0u && width == 0 && height == 0;
        if (!(flags() & 2u) || generation != generation_ || (!actual && !queryFailed)) return false;
        if (actual) {
            actualWidth_ = width;
            actualHeight_ = height;
            observationSource_ = source;
        }
        if (actual && width == applied_.width && height == applied_.height) {
            confirmed_ = applied_;
            haveConfirmed_ = true;
            launchConfirmed_ = true;
            attempts_ = 0;
            remedyUsed_ = false;
            correcting_ = false;
            // 重建保留了目标比例。只有退回旧比例才是拒绝本次请求。
            if (rebuilding_) reason_ = "";
            phase_ = restoring_ ? ResolutionPhase::kRejected : ResolutionPhase::kConfirmed;
            return true;
        }
        if (++attempts_ < kMaxObservationAttempts) return true;
        reason_ = queryFailed ? "drawable-query-failed" : "drawable-size-mismatch";
        if (remedyUsed_ || restoring_ || rebuilding_) {
            phase_ = ResolutionPhase::kRestartRequired;
        } else if (source != 2u && (!haveConfirmed_ || confirmed_.scale == applied_.scale)) {
            // EGL 成功交换后仍反复给出旧画面或查询失败。同一比例乘以新窗口大小
            // 只会重复原目标，改由呈现线程换面。首次确认失败也不能借用旧资源。
            rebuilding_ = true;
            target_ = applied_;
            phase_ = ResolutionPhase::kPending;
        } else if (haveConfirmed_) {
            // 恢复遵守当前物理区域；重新申请旧比例，不重用已退休的GPU对象。
            target_ = makeTarget(confirmed_.scale, applied_.displayWidth, applied_.displayHeight);
            restoring_ = true;
            phase_ = ResolutionPhase::kPending;
        } else phase_ = ResolutionPhase::kRestartRequired;
        return true;
    }

    /** 表面消失后撤销图像证据与待执行事务；保留用户政策供新资源恢复，不保留旧确认。 */
    void suspend() {
        // 资源失效仍要撤销证据，但只有 beginLaunch 可以清除不可恢复的终态。
        if (phase_ != ResolutionPhase::kRestartRequired) phase_ = ResolutionPhase::kSuspended;
        generation_ = 0;
        actualWidth_ = actualHeight_ = 0;
        observationSource_ = 0;
        haveConfirmed_ = restoring_ = rebuilding_ = correcting_ = false;
        // 保留最后一次SET接受的尺寸，仅供同一NativeWindow从零面积恢复时唤醒前端；
        // generation/actual均已撤销，不能把这份配置当成恢复后的图像或回滚资格。
    }

    uint32_t flags() const {
        if (phase_ == ResolutionPhase::kPending) return 1u;
        if (phase_ == ResolutionPhase::kAwaitingDrawable || phase_ == ResolutionPhase::kRestoring) return 2u;
        return 0u;
    }
    double desiredScale() const { return desiredScale_; }
    uint64_t revision() const { return revision_; }
    uint64_t generation() const { return generation_; }
    ResolutionPhase phase() const { return phase_; }
    const ResolutionTarget& target() const { return target_; }
    const ResolutionTarget& applied() const { return applied_; }
    const char* reason() const { return reason_; }
    int actualWidth() const { return actualWidth_; }
    int actualHeight() const { return actualHeight_; }
    uint32_t observationSource() const { return observationSource_; }
    bool hasConfirmedDrawable() const {
        return phase_ != ResolutionPhase::kRestartRequired && generation_ != 0 && observationSource_ != 0 &&
            actualWidth_ > 0 && actualHeight_ > 0 &&
            actualWidth_ == applied_.width && actualHeight_ == applied_.height;
    }
    bool restoring() const { return restoring_; }
    bool needsEglRebuild() const { return rebuilding_ && phase_ == ResolutionPhase::kPending; }
    uint32_t attempts() const { return attempts_; }
    /** 本局曾按目标尺寸完成 actual 确认；surface 暂停不重置，下一局 beginLaunch 才重置。
     * 用于区分首帧前的长加载与运行期恢复，不表示当前资源仍有效，也不能用于恢复输入。
     */
    bool hasConfirmedDuringLaunch() const { return launchConfirmed_; }
    bool virtualWindowManaged() const { return virtualWindowManaged_; }

    static bool validScale(double scale) { return std::isfinite(scale) && scale >= kMinScale && scale <= 1.0; }
    static ResolutionTarget makeTarget(double scale, int width, int height) {
        return {width, height, ScaledDimension(width, scale), ScaledDimension(height, scale), scale};
    }
private:
    double desiredScale_ = 1.0;
    uint64_t revision_ = 0, generation_ = 0;
    ResolutionPhase phase_ = ResolutionPhase::kIdle;
    ResolutionTarget target_{}, applied_{}, confirmed_{};
    bool haveConfirmed_ = false, restoring_ = false, rebuilding_ = false;
    bool launchConfirmed_ = false;
    bool remedyUsed_ = false, correcting_ = false;
    bool virtualWindowManaged_ = false;
    int actualWidth_ = 0, actualHeight_ = 0;
    uint32_t observationSource_ = 0, attempts_ = 0;
    const char* reason_ = "";
};
}
