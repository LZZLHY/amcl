package com.amcl.compat.vulkan264;

import com.mojang.renderpearl.backend.vulkan.VulkanDevice;
import com.mojang.renderpearl.backend.vulkan.VulkanGpuSurface;

/** 构造器失败也可能已经拿到 VkSurface 和一部分信号量；只在构造期间登记原对象。 */
public final class SurfaceConstruction {
    public interface Partial { void amcl$discardPartialConstruction(); }
    private static final ThreadLocal<SurfaceConstruction> ACTIVE = new ThreadLocal<>();
    private Partial partial;

    public static void track(Partial value) {
        SurfaceConstruction transaction = ACTIVE.get();
        if (transaction != null) transaction.partial = value;
    }

    public static VulkanGpuSurface create(VulkanDevice device, long window) {
        if (ACTIVE.get() != null) throw new IllegalStateException("Nested Vulkan surface construction");
        SurfaceConstruction transaction = new SurfaceConstruction();
        ACTIVE.set(transaction);
        try {
            return new VulkanGpuSurface(device, window);
        } catch (RuntimeException | Error failure) {
            if (transaction.partial != null) transaction.partial.amcl$discardPartialConstruction();
            throw failure;
        } finally {
            ACTIVE.remove();
        }
    }
}