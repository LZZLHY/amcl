package org.lwjgl.sdl;
/** 仅模拟 SDL 返回成功与失败，缓存命中和失败重试由实际 GlGlobalState 执行。 */
public final class SDLVideo {
    public static int calls;
    public static long actual;
    private static final ThreadLocal<Long> current = ThreadLocal.withInitial(() -> 0L);
    public static long SDL_GL_GetCurrentContext() { return current.get(); }
    public static void lose() { current.remove(); actual = 0; }
    public static long SDL_GL_GetCurrentWindow() { return actual; }
    public static int SDL_GetWindowID(long window) {
        if (window != 42) throw new AssertionError("wrong window");
        return 1;
    }
    public static boolean success;
    public static boolean SDL_GL_MakeCurrent(long window, long context) {
        ++calls;
        if (success) { actual = window; current.set(context); }
        return success;
    }
}
