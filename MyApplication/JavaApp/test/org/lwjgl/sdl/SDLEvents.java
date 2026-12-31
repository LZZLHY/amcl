package org.lwjgl.sdl;

/** 仅代替宿主没有的鸿蒙 SDL 出口，禁止在投递时偷偷更新游戏对象。 */
public final class SDLEvents {
    public static int mode,pushes;
    public static boolean SDL_HasEvent(int type){return type==518 && mode==7;}
    public static boolean SDL_PushEvent(SDL_Event event){
        if(event.type!=518 || event.id!=14 || event.w!=1920 || event.h!=1080)throw new AssertionError("wrong target");
        ++pushes;return mode!=8;
    }
}
