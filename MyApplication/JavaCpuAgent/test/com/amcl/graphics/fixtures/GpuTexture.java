package com.mojang.renderpearl.api.textures;
/** 与客户端清除方法一致的纹理接口。 */
public interface GpuTexture {
    int getMipLevels();
    default String getLabel() { return "observed"; }
    default com.mojang.renderpearl.api.GpuFormat getFormat() {
        return new com.mojang.renderpearl.api.GpuFormat(true);
    }
}
