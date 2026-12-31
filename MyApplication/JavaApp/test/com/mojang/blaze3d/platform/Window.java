package com.mojang.blaze3d.platform;

/** 测试专用。逻辑尺寸落后于已经正确的绘制和 GUI 尺寸。 */
public final class Window {
    public int framebufferWidth=1920,framebufferHeight=1080,guiScaledWidth=480,guiScaledHeight=270;
    public int width=1280,height=720;
    public double guiScale=4;
    public long handle(){return 71L;}
    public int getScreenWidth(){return width;}
    public int getScreenHeight(){return height;}
}
