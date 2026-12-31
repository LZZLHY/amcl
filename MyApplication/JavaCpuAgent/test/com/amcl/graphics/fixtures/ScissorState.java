package com.mojang.renderpearl.util;

/** 记录游戏交给后续绘制的矩形，和实际 GL 调用独立对照。 */
public final class ScissorState {
    public boolean correct;
    public void enable(int x, int y, int width, int height) {
        correct = x == 11 && y == 13 && width == 61 && height == 37;
    }
}
