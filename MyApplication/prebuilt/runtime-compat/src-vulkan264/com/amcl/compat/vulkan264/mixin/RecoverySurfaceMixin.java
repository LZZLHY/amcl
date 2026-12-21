package com.amcl.compat.vulkan264.mixin;

import com.amcl.compat.vulkan264.LostSurface;
import com.amcl.compat.vulkan264.RecoveringSurface;
import com.amcl.compat.vulkan264.SurfaceConstruction;
import com.mojang.renderpearl.backend.vulkan.VulkanDevice;
import com.mojang.renderpearl.backend.vulkan.VulkanGpuSurface;
import com.mojang.renderpearl.backend.vulkan.VulkanUtils;
import org.lwjgl.sdl.SDLError;
import java.nio.IntBuffer;
import org.lwjgl.system.CustomBuffer;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import org.lwjgl.vulkan.KHRSurface;
import org.lwjgl.vulkan.VK10;
import org.lwjgl.vulkan.VkPhysicalDevice;
import org.lwjgl.vulkan.VkSurfaceFormatKHR;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.ModifyVariable;
import org.spongepowered.asm.mixin.injection.Redirect;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** 精确识别失面；设备丢失、显存不足等继续交由原游戏处理。 */
@Mixin(value=VulkanGpuSurface.class, remap=false)
abstract class RecoverySurfaceMixin implements SurfaceConstruction.Partial, RecoveringSurface.Presentation {
    @Shadow @Final private VulkanDevice device;
    @Shadow @Final private long surface;
    @Shadow @Final private long[] acquireSemaphores;

    @Shadow public abstract void present();
    @Unique private VkSurfaceFormatKHR.Buffer amcl$pendingFormats;
    @Unique private int amcl$presentResult;

    @Override public int amcl$presentAndGetResult() {
        // 跳过实际队列调用的帧也不能沿用上次的成功结果。
        amcl$presentResult = VK10.VK_NOT_READY;
        present();
        return amcl$presentResult;
    }

    // 此快照的 present 只存储一个 int，即 vkQueuePresentKHR 的返回值。原版继续处理该值。
    @ModifyVariable(method="present()V", at=@At("STORE"), ordinal=0, require=1, allow=1)
    private int amcl$recordPresentResult(int result) {
        amcl$presentResult = result;
        return result;
    }

    /** 原版在构造期间丢弃这两次查询的返回码；失面不能继续选择空表中的格式。 */
    @Redirect(method="<init>", at=@At(value="INVOKE", target="Lorg/lwjgl/vulkan/KHRSurface;vkGetPhysicalDeviceSurfaceFormatsKHR(Lorg/lwjgl/vulkan/VkPhysicalDevice;JLjava/nio/IntBuffer;Lorg/lwjgl/vulkan/VkSurfaceFormatKHR$Buffer;)I"), require=2)
    private int amcl$readFormats(VkPhysicalDevice gpu, long handle, IntBuffer count, VkSurfaceFormatKHR.Buffer formats) {
        amcl$pendingFormats = formats;
        int result = KHRSurface.vkGetPhysicalDeviceSurfaceFormatsKHR(gpu, handle, count, formats);
        if (result == KHRSurface.VK_ERROR_SURFACE_LOST_KHR) throw new LostSurface("enumerate surface formats");
        if (result < 0) VulkanUtils.crashIfFailure(device, result, "Failed to enumerate surface formats");
        return result;
    }

    @Redirect(method="<init>", at=@At(value="INVOKE", target="Lorg/lwjgl/system/MemoryUtil;memFree(Lorg/lwjgl/system/CustomBuffer;)V"), require=1)
    private void amcl$freeFormats(CustomBuffer<?> formats) {
        amcl$pendingFormats = null;
        MemoryUtil.memFree(formats);
    }

    @Redirect(method="<init>", at=@At(value="INVOKE", target="Lorg/lwjgl/system/MemoryStack;stackPush()Lorg/lwjgl/system/MemoryStack;"), require=1)
    private MemoryStack amcl$registerConstruction() {
        SurfaceConstruction.track(this);
        return MemoryStack.stackPush();
    }

    @Override public void amcl$discardPartialConstruction() {
        // 构造器尚未创建交换链；已成功创建的信号量和 VkSurface 都使用空 allocator。
        if (amcl$pendingFormats != null) MemoryUtil.memFree(amcl$pendingFormats);
        for (long semaphore : acquireSemaphores)
            if (semaphore != 0) VK10.vkDestroySemaphore(device.vkDevice(), semaphore, null);
        if (surface != 0) KHRSurface.vkDestroySurfaceKHR(device.instance().vkInstance(), surface, null);
    }

    @Redirect(method="<init>", at=@At(value="INVOKE", target="Lorg/lwjgl/sdl/SDLError;SDL_GetError()Ljava/lang/String;"), require=1)
    private String amcl$creationError() {
        String error = SDLError.SDL_GetError();
        if (error != null && error.contains("AMCL_VK_PUBLICATION_CHANGED")) throw new LostSurface(error);
        return error;
    }

    @Redirect(method={"<init>","acquireNextTexture()V","present()V"}, at=@At(value="INVOKE", target="Lcom/mojang/renderpearl/backend/vulkan/VulkanUtils;crashIfFailure(Lcom/mojang/renderpearl/backend/vulkan/VulkanDevice;ILjava/lang/String;)V"), require=5)
    private void amcl$checkResult(VulkanDevice owner, int result, String what) {
        if (result == KHRSurface.VK_ERROR_SURFACE_LOST_KHR) throw new LostSurface(what);
        VulkanUtils.crashIfFailure(owner, result, what);
    }

    @Inject(method="throwIfFailure(ILjava/lang/String;)V", at=@At("HEAD"), require=1)
    private static void amcl$checkConfigureResult(int result, String what, CallbackInfo ci) {
        if (result == KHRSurface.VK_ERROR_SURFACE_LOST_KHR) throw new LostSurface(what);
    }
}