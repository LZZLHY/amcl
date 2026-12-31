package org.lwjgl.sdl;

/** 测试专用的线程身份。非 SDL 主线程不得读取窗口或补事件。 */
public final class SDLInit {
    public static boolean SDL_IsMainThread(){return SDLEvents.mode!=1;}
}
