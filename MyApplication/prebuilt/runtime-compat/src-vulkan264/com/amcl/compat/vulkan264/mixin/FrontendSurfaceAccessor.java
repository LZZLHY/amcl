package com.amcl.compat.vulkan264.mixin;

import com.mojang.renderpearl.backend.api.GpuSurfaceBackend;
import com.mojang.renderpearl.frontend.FrontendGpuSurface;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Accessor;

/** 让窗口帧入口复核与本 GpuSurface 实例相连的后端，不使用进程级“最后一个窗口”。 */
@Mixin(value=FrontendGpuSurface.class, remap=false)
public interface FrontendSurfaceAccessor {
    @Accessor("backend") GpuSurfaceBackend amcl$getSurfaceBackend();
}