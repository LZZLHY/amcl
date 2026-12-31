package org.lwjgl.sdl;

import java.nio.IntBuffer;

/** 测试专用。可切换窗口 ID 和反查到的真实对象。 */
public final class SDLVideo {
    public static int SDL_GetWindowID(long handle){return handle==71L?(SDLEvents.mode==2?15:14):0;}
    public static long SDL_GetWindowFromID(int id){return SDLEvents.mode==3?72L:71L;}
    public static int SDL_GetWindowProperties(long handle){return handle==71L?43:0;}
    public static boolean SDL_GetWindowSize(long handle,IntBuffer w,IntBuffer h){
        w.put(0,SDLEvents.mode==4?1280:1920);h.put(0,1080);return handle==71L;
    }
}
