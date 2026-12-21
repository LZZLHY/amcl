package com.amcl.compat.vulkan264.mixin;

import java.util.function.BooleanSupplier;
import com.amcl.compat.vulkan264.RecoveringSurface;
import com.mojang.renderpearl.backend.api.GpuSurfaceBackend;
import com.mojang.renderpearl.backend.vulkan.VulkanDevice;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/** 替换经指纹核对的原工厂；每次具体 surface 仍由原版 VulkanGpuSurface 构造器创建。 */
@Mixin(value=VulkanDevice.class, remap=false)
abstract class RecoveryDeviceMixin {
    @Inject(method="createSurface(JLjava/util/function/BooleanSupplier;)Lcom/mojang/renderpearl/backend/api/GpuSurfaceBackend;", at=@At("HEAD"), cancellable=true, require=1)
    private void amcl$create(long window, BooleanSupplier vsync, CallbackInfoReturnable<GpuSurfaceBackend> ci) {
        ci.setReturnValue(new RecoveringSurface((VulkanDevice)(Object)this, window));
    }
}