package com.amcl.compat.vulkan264;

/** 只携带由实际 VkResult 或 SDL 的换代拒绝产生的控制信号。 */
public final class LostSurface extends RuntimeException {
    public LostSurface(String operation) {
        super(operation, null, false, false);
    }
}