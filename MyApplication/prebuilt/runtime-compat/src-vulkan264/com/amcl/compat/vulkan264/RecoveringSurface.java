package com.amcl.compat.vulkan264;

import java.util.Collection;
import java.util.List;
import com.mojang.renderpearl.api.device.GpuSurface;
import com.mojang.renderpearl.api.device.SurfaceException;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import com.mojang.renderpearl.backend.api.CommandEncoderBackend;
import com.mojang.renderpearl.backend.api.GpuSurfaceBackend;
import com.mojang.renderpearl.backend.vulkan.VulkanDevice;
import org.lwjgl.sdl.SDL;
import org.lwjgl.system.JNI;
import org.lwjgl.vulkan.KHRSwapchain;
import org.lwjgl.vulkan.VK10;

/** 单个逻辑窗口的渲染线程所有者。物理窗口替换时保留前端对象和游戏设备。 */
public final class RecoveringSurface implements GpuSurfaceBackend {
    public enum Frame { READY, RECONFIGURE, WAIT, STOP }
    /** 同一次 present 调用的原始队列结果。由已核对指纹的 Vulkan 后端提供。 */
    public interface Presentation {
        int amcl$presentAndGetResult();
    }
    interface Target {
        long epoch(boolean created);
        boolean foreground();
        default long now() { return System.nanoTime(); }
        GpuSurfaceBackend create();
    }
    private static final class SdlTarget implements Target {
        static final long QUERY = SDL.getLibrary().getFunctionAddress("SDL_AMCL_VulkanResourceEpoch");
        final VulkanDevice device;
        final long window;
        SdlTarget(VulkanDevice device, long window) {
            this.device = device;
            this.window = window;
            if (QUERY == 0) throw new IllegalStateException("Missing AMCL Vulkan publication query");
        }
        public long epoch(boolean created) { return JNI.callPJ(window, created ? 1 : 0, QUERY); }
        public boolean foreground() { return JNI.callPJ(window, 2, QUERY) != 0; }
        public GpuSurfaceBackend create() { return SurfaceConstruction.create(device, window); }
    }

    private final Target target;
    private GpuSurfaceBackend live;
    private long liveEpoch;
    private static final int MAX_RETRIES = 4;
    private static final long RETRY_DELAY_NS = 125_000_000L;
    private long trackedEpoch, retryAt;
    private int retries;
    private boolean invalid, retryPending, exhausted;
    private boolean closed;

    public RecoveringSurface(VulkanDevice device, long window) {
        this(new SdlTarget(device, window));
    }
    RecoveringSurface(Target target) {
        this.target = target;
        beforeFrame();
    }

    /** 只在尚未取得本帧图像时切换；几何变化沿用同一 resourceEpoch。 */
    public Frame beforeFrame() {
        if (closed) throw new IllegalStateException("Vulkan surface already closed");
        long current = target.epoch(false);
        if (live != null && current == liveEpoch && !invalid) return Frame.READY;
        retire();
        if (current == 0) return Frame.WAIT;
        if (current != trackedEpoch) {
            trackedEpoch = current;
            resetRetries();
        }
        if (retryPending) {
            // 后台仍可能持有有效 nativeWindow；只有宿主回到前台才动用同代的重试额度。
            if (!target.foreground() || target.now() - retryAt < 0) return Frame.WAIT;
            if (retries == MAX_RETRIES) {
                if (!exhausted) System.err.println("[AMCL-VK-RECOVERY] foreground surface lost at epoch=" +
                        current + " after " + retries + " retries; stopping game");
                exhausted = true;
                return Frame.STOP;
            }
            retries++;
        }

        GpuSurfaceBackend next;
        try {
            next = target.create();
        } catch (LostSurface unavailable) {
            // 已回滚的创建也可能在同代持续失败，按同一预算处理。
            markLost();
            return Frame.WAIT;
        }
        // 创建完成后的 owner 身份来自实际创建事务；重新读取当前发布以围栏创建中的二次拆挂。
        long created = target.epoch(true);
        if (created == 0 || created != target.epoch(false)) {
            next.close();
            markLost();
            return Frame.WAIT;
        }
        live = next;
        liveEpoch = created;
        invalid = false;
        System.out.println("[AMCL-VK-RECOVERY] attached epoch=" + created);
        return Frame.RECONFIGURE;
    }

    private void resetRetries() {
        retries = 0;
        retryPending = false;
        exhausted = false;
    }

    private void markLost() {
        invalid = true;
        retryPending = true;
        retryAt = target.now() + (RETRY_DELAY_NS << retries);
    }

    /** 原 close 会先等 graphics queue idle，再销毁交换链、信号量及 VkSurface。 */
    private void retire() {
        if (live == null) return;
        GpuSurfaceBackend old = live;
        live = null;
        try {
            old.close();
        } catch (RuntimeException | Error failure) {
            closed = true; // 部分退休失败后不能再销毁同一对象或认领新窗口。
            throw failure;
        }
        System.out.println("[AMCL-VK-RECOVERY] retired epoch=" + liveEpoch);
        liveEpoch = 0;
    }

    private GpuSurfaceBackend drawable() throws SurfaceException {
        if (live == null || invalid || target.epoch(false) != liveEpoch)
            throw new SurfaceException("OHOS window publication changed");
        return live;
    }

    @Override public void configure(GpuSurface.Configuration config) throws SurfaceException {
        try { drawable().configure(config); }
        catch (LostSurface failure) { markLost(); throw new SurfaceException(failure); }
    }
    @Override public void acquireNextTexture() throws SurfaceException {
        try { drawable().acquireNextTexture(); }
        catch (LostSurface failure) { markLost(); throw new SurfaceException(failure); }
    }
    @Override public void blitFromTexture(CommandEncoderBackend encoder, GpuTextureView texture) {
        // 本帧已取得图像；不能在提交途中替换它的后端。
        live.blitFromTexture(encoder, texture);
    }
    @Override public void present() {
        try {
            int result = ((Presentation) live).amcl$presentAndGetResult();
            // SUBOPTIMAL 仍已提交本帧。OUT_OF_DATE 会被游戏延后处理，须保留同代重试额度。
            if (result == VK10.VK_SUCCESS || result == KHRSwapchain.VK_SUBOPTIMAL_KHR) resetRetries();
        } catch (LostSurface failure) {
            // 已尝试真实 present。让前端解除本帧 isAcquired，在下一帧退休整个失效后端。
            markLost();
            System.out.println("[AMCL-VK-RECOVERY] present lost epoch=" + liveEpoch);
        }
    }
    @Override public Collection<GpuSurface.PresentMode> supportedPresentModes() {
        return live == null ? List.of() : live.supportedPresentModes();
    }
    @Override public boolean isSuboptimal() { return live != null && live.isSuboptimal(); }
    @Override public void close() {
        closed = true;
        retire();
    }
}