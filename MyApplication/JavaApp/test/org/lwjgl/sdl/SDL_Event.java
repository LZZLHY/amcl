package org.lwjgl.sdl;

/** 测试专用的 SDL 事件出口，同时校验临时结构的寿命。 */
public final class SDL_Event {
    int type,id,w,h;
    static int live;
    public static SDL_Event calloc(){if(++live!=1)throw new AssertionError("event leak");return new SDL_Event();}
    public SDL_Event window(){return this;}
    public SDL_Event type(int value){type=value;return this;}
    public SDL_Event windowID(int value){id=value;return this;}
    public SDL_Event data1(int value){w=value;return this;}
    public SDL_Event data2(int value){h=value;return this;}
    public void free(){if(--live!=0)throw new AssertionError("double free");}
}
