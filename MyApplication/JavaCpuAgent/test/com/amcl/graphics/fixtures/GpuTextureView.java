package com.mojang.renderpearl.api.textures;
/** 仅提供官方窗口复制方法使用的纹理入口。 */
public interface GpuTextureView {
    int getWidth(int level);
    int getHeight(int level);
    GpuTexture texture();
}
