package com.mojang.renderpearl.api.commands;

/** 仅供客户端读取矩形，裁剪使能与坐标设置由实际方法负责。 */
public interface RenderPass { record RenderArea(int x, int y, int width, int height) { } }
