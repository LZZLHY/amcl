package org.lwjgl.sdl;

/** 模拟同线程诊断标记，正常帧不得写入，跳过交换后下一帧不得继承。 */
public final class SDLHints {
    public static int writes;
    public static long marker;
    public static boolean SDL_SetHint(CharSequence key, CharSequence value) {
        long tag = Long.parseUnsignedLong(value.toString());
        if ((tag >>> 32) != 1 || !"AMCL.frameProbe.copy".contentEquals(key)) throw new AssertionError();
        marker = tag & 0xffffffffL;
        ++writes;
        return true;
    }
}
