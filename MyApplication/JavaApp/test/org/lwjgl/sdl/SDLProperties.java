package org.lwjgl.sdl;

/** 测试专用。辅助窗口、旧代次或未知属性皆不能代表当前目标。 */
public final class SDLProperties {
    public static long SDL_GetNumberProperty(int p,CharSequence key,long fallback){
        if(p!=43)return fallback;
        if("SDL.openharmony.window_role".contentEquals(key))return SDLEvents.mode==5?1:0;
        if("SDL.openharmony.amcl_generation".contentEquals(key))return SDLEvents.mode==6?6:7;
        return fallback;
    }
}
