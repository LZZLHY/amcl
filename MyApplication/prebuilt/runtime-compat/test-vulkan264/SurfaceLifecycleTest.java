package com.amcl.compat.vulkan264;

import java.util.*;
import org.lwjgl.vulkan.KHRSwapchain;
import org.lwjgl.vulkan.VK10;
import com.mojang.renderpearl.api.device.GpuSurface;
import com.mojang.renderpearl.api.device.SurfaceException;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import com.mojang.renderpearl.backend.api.CommandEncoderBackend;
import com.mojang.renderpearl.backend.api.GpuSurfaceBackend;

/** 使用真实游戏接口与生产所有权状态机，控制宿主发布、构造中换代和 WSI 返回顺序。 */
public final class SurfaceLifecycleTest {
    static void check(boolean ok, String why) { if (!ok) throw new AssertionError(why); }
    static final class Device implements RecoveringSurface.Target {
        long current = 1, now;
        boolean foreground = true;
        public boolean foreground() { return foreground; }
        public long now() { return now; }
        void advance() { now += 4_000_000_000L; }
        long created, changeAfterBuild;
        int cancelled, attempts;
        final List<String> trace = new ArrayList<>();
        Raw last;
        public long epoch(boolean bound) { return bound ? created : current; }
        public GpuSurfaceBackend create() {
            attempts++;
            trace.add("create:" + current);
            if (cancelled > 0) { cancelled--; throw new LostSurface("creation rolled back"); }
            created = current;
            last = new Raw(trace, created);
            if (changeAfterBuild != 0) { current = changeAfterBuild; changeAfterBuild = 0; }
            return last;
        }
    }
    static final class Raw implements GpuSurfaceBackend, RecoveringSurface.Presentation {
        final long epoch;
        final List<String> trace;
        RuntimeException error;
        int presentResult = VK10.VK_SUCCESS;
        boolean closed;
        Raw(List<String> trace, long epoch) { this.trace = trace; this.epoch = epoch; }
        public void close() {
            check(!closed, "double retire"); closed = true; trace.add("retire:" + epoch);
        }
        void op() { check(!closed, "use after retire"); if (error != null) throw error; }
        public void configure(GpuSurface.Configuration c) { op(); }
        public boolean isSuboptimal() { return false; }
        public void acquireNextTexture() { op(); }
        public void blitFromTexture(CommandEncoderBackend commands, GpuTextureView texture) { op(); }
        public void present() { op(); }
        public int amcl$presentAndGetResult() { present(); return presentResult; }
        public Collection<GpuSurface.PresentMode> supportedPresentModes() { return List.of(); }
    }

    /** 过期时 present 正常返回，接下来的重配才报告失面。两次失败之间可以插入一次真实呈现。 */
    private static void checkMixedResults(int confirmingResult) throws SurfaceException {
        Device device = new Device();
        RecoveringSurface surface = new RecoveringSurface(device);
        for (int i = 0; i <= 4; i++) {
            device.last.presentResult = KHRSwapchain.VK_ERROR_OUT_OF_DATE_KHR;
            surface.present();
            device.last.error = new LostSurface("configure after OUT_OF_DATE");
            try { surface.configure(null); throw new AssertionError("configure loss missing"); }
            catch (SurfaceException expected) { check(expected.getCause() instanceof LostSurface, "configure loss"); }
            device.advance();
            if (i < 4) {
                check(surface.beforeFrame() == RecoveringSurface.Frame.RECONFIGURE, "retry after deferred loss");
            }
        }
        check(device.attempts == 5 && surface.beforeFrame() == RecoveringSurface.Frame.STOP,
                "no successful present: first creation plus four retries");
        device.current++;
        check(surface.beforeFrame() == RecoveringSurface.Frame.RECONFIGURE, "new epoch after exhausting retries");
        for (int i = 0; i < 6; i++) {
            device.last.error = new LostSurface("present");
            surface.present();
            device.advance();
            check(surface.beforeFrame() == RecoveringSurface.Frame.RECONFIGURE, "successful frame restores budget");
            device.last.presentResult = confirmingResult;
            surface.present();
        }
        surface.close();
    }

    public static void main(String[] args) throws Exception {
        checkMixedResults(VK10.VK_SUCCESS);
        checkMixedResults(KHRSwapchain.VK_SUBOPTIMAL_KHR);
        Device device = new Device();
        RecoveringSurface surface = new RecoveringSurface(device);
        check(surface.beforeFrame() == RecoveringSurface.Frame.READY, "initial frame");
        device.current = 0;
        try { surface.acquireNextTexture(); throw new AssertionError("stale acquire"); }
        catch (SurfaceException expected) { /* 原游戏可以完成 tick，下一帧执行实际退休。 */ }
        check(surface.beforeFrame() == RecoveringSurface.Frame.WAIT, "cleared");
        check(surface.beforeFrame() == RecoveringSurface.Frame.WAIT && device.attempts == 1, "no build while absent");
        device.current = 3;
        check(surface.beforeFrame() == RecoveringSurface.Frame.RECONFIGURE, "new resource");
        check(device.trace.equals(List.of("create:1","retire:1","create:3")), "retire-before-create");
        Raw first = device.last;
        first.error = new LostSurface("present");
        surface.present();
        check(surface.beforeFrame() == RecoveringSurface.Frame.WAIT && first.closed, "race after acquire");
        check(surface.beforeFrame() == RecoveringSurface.Frame.WAIT && device.attempts == 2, "lost epoch fenced");
        device.current = 4;
        device.cancelled = 1;
        check(surface.beforeFrame() == RecoveringSurface.Frame.WAIT, "construct cancelled");
        device.advance();
        check(surface.beforeFrame() == RecoveringSurface.Frame.RECONFIGURE,
                "same resource retries after geometry-only construction cancellation");
        Raw fourth = device.last; fourth.error = new LostSurface("acquire");
        try { surface.acquireNextTexture(); throw new AssertionError("lost acquire"); }
        catch (SurfaceException expected) { check(expected.getCause() instanceof LostSurface, "checked loss"); }
        device.current = 5; device.changeAfterBuild = 6;
        check(surface.beforeFrame() == RecoveringSurface.Frame.WAIT && device.last.closed, "construct crossed resource");
        check(surface.beforeFrame() == RecoveringSurface.Frame.RECONFIGURE && device.last.epoch == 6, "fresh rebuild");
        RuntimeException deviceLost = new IllegalStateException("VK_ERROR_DEVICE_LOST");
        device.last.error = deviceLost;
        try { surface.present(); throw new AssertionError("unrelated failure swallowed"); }
        catch (IllegalStateException expected) { check(expected == deviceLost, "preserve actual unrelated error"); }
        check(surface.beforeFrame() == RecoveringSurface.Frame.READY, "no spurious invalidation");
        surface.close(); surface.close();
        check(Collections.frequency(device.trace,"retire:6") == 1, "close once");
        try { surface.beforeFrame(); throw new AssertionError("revived after shutdown"); }
        catch (IllegalStateException expected) { /* 已停止的 owner 无权复活。 */ }
        Device stable = new Device();
        RecoveringSurface owner = new RecoveringSurface(stable);
        stable.last.error = new LostSurface("same-epoch present");
        owner.present();
        stable.foreground = false;
        stable.advance();
        for (int i = 0; i < 1000; i++) check(owner.beforeFrame() == RecoveringSurface.Frame.WAIT, "background");
        check(stable.last.closed && stable.attempts == 1, "background never borrows retry budget");
        stable.foreground = true;
        check(owner.beforeFrame() == RecoveringSurface.Frame.RECONFIGURE, "foreground rebuild at same epoch");
        owner.present();
        stable.last.error = new LostSurface("permanent loss");
        owner.present();
        for (int i = 0; i < 4; i++) {
            check(owner.beforeFrame() == RecoveringSurface.Frame.WAIT, "scheduled backoff");
            stable.advance();
            check(owner.beforeFrame() == RecoveringSurface.Frame.RECONFIGURE, "bounded trial");
            stable.last.error = new LostSurface("no healthy present");
            owner.present();
        }
        stable.advance();
        check(owner.beforeFrame() == RecoveringSurface.Frame.STOP && stable.attempts == 6, "bounded clean exit");
        check(stable.trace.indexOf("retire:1") == 1 && stable.last.closed, "retired before retry and stop");
        stable.current++;
        check(owner.beforeFrame() == RecoveringSurface.Frame.RECONFIGURE, "new publication resets budget");
        owner.close();
        System.out.println("PASS retirement, generation fencing, acquire/present loss, " +
                "stable-epoch retry, creation race, real unrelated errors and final close");
    }
}