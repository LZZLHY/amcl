package com.amcl.compat.vulkan264.mixin;

import java.util.concurrent.locks.LockSupport;
import com.amcl.compat.vulkan264.RecoveringSurface;
import com.mojang.renderpearl.api.device.GpuSurface;
import net.minecraft.client.Minecraft;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** 与原 renderFrame 的图像所有权约束一致；等待新资源时不阻塞宿主 UI 的发布线程。 */
@Mixin(value=Minecraft.class, remap=false)
abstract class MinecraftFrameMixin {
    @Shadow public abstract void stop();
    @Shadow @Final private GpuSurface windowSurface;
    @Shadow private boolean surfaceIsInvalid;
    @Shadow private boolean windowSurfaceNeedsReconfiguring;

    @Inject(method="renderFrame(Z)V", at=@At("HEAD"), cancellable=true, require=1)
    private void amcl$checkWindow(boolean renderLevel, CallbackInfo ci) {
        if (!(windowSurface instanceof FrontendSurfaceAccessor frontend) ||
                !(frontend.amcl$getSurfaceBackend() instanceof RecoveringSurface owner) || windowSurface.isAcquired()) return;
        switch (owner.beforeFrame()) {
            case WAIT -> {
                // 单次短暂让出线程，外层仍有机会处理退出、游戏 tick 与窗口事件。
                LockSupport.parkNanos(16_000_000L);
                ci.cancel();
            }
            case RECONFIGURE -> {
                surfaceIsInvalid = false;
                windowSurfaceNeedsReconfiguring = true;
            }
            case STOP -> {
                // 显示设备无法恢复，交由游戏自身的退出流程保存世界。
                stop();
                ci.cancel();
            }
            case READY -> { }
        }
    }
}