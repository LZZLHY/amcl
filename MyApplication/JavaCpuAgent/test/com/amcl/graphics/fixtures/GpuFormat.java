package com.mojang.renderpearl.api;

/** 单颜色与单深度分别走客户端的两条附件路径。 */
public record GpuFormat(boolean color) {
    public boolean hasColorAspect() { return color; }
    public boolean hasDepthAspect() { return !color; }
    public int byteAlignment() { return 4; }
    public boolean hasStencilAspect() { return false; }
}
