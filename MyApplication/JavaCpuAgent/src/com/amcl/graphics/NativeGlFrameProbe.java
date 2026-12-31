package com.amcl.graphics;

import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.util.zip.CRC32;

/** 仅显式 -Damcl.graphics.frameProbe=1 进入。方法原样放在已审核的编码器里，
 * 必须只引用 JDK 和当前游戏自己装载的 LWJGL。无用户插件依赖，不在启动阶段查询 GL。 */
final class NativeGlFrameProbe {
    private NativeGlFrameProbe() { }

    /** 每 256 次窗口复制对照一次源和目标的同一小块，或在首次几次裁剪泄漏时取样。
     * 回读可能等待 GPU，普通路径完全没有这个方法。只报告相等关系，不输出像素和地址。
     * 不改打包布局、不读写用户 PBO、不消耗游戏的 glGetError，读绑定总在返回前恢复。 */
    static long[] compare(int frame, int source, int y, int width, int height, boolean clipped,
                          long window, long[] history) {
        // 仅记当前窗口、累计泄漏数、两处上次摘要、有效样本号、尺寸和上次发出的标记。
        // 首次泄漏可能在运行很久后发生。不会因为一连几百帧都在泄漏而逐帧回读。
        if (history == null || history[0] != window) {
            history = new long[7];
            history[0] = window;
        }
        if (clipped) history[1]++;
        boolean sample = (frame & 255) == 1 || (clipped && history[1] <= 3);
        if (!sample && history[6] == 0) return history;
        boolean tagged = false;
        try {
            // 通过 SDL 同步提示回调传递公开窗口 ID 和序号。下一次复制清除未消费的旧标记，
            // 因而没有紧随的交换时，后续正常复制不会冒领这个序号。
            Class<?> video = Class.forName("org.lwjgl.sdl.SDLVideo");
            if (window != 0 && (Long)video.getMethod("SDL_GL_GetCurrentWindow").invoke(null) == window) {
                int id = (Integer)video.getMethod("SDL_GetWindowID", long.class).invoke(null, window);
                long tag = ((long)id << 32) | (sample ? frame & 0xffffffffL : 0L);
                tagged = id != 0 && (Boolean)Class.forName("org.lwjgl.sdl.SDLHints")
                    .getMethod("SDL_SetHint", CharSequence.class, CharSequence.class)
                    .invoke(null, "AMCL.frameProbe.copy", Long.toUnsignedString(tag));
            }
        } catch (ReflectiveOperationException | RuntimeException | LinkageError ignored) {
            // 无法关联时如实报告，不能导致正常呈现失败。
        }
        if (tagged) history[6] = sample ? frame : 0;
        if (!sample) return history;
        String result = "skipped", change = "history=unavailable";
        try {
            // 仅在采样帧查找，避免给隔离加载器新增 Agent 可见性要求。GL33C 继承原版使用的 GL11C/GL30C。
            Class<?> gl = Class.forName("org.lwjgl.opengl.GL33C");
            Method get = gl.getMethod("glGetInteger", int.class);
            if (source != 0 && width >= 2 && height >= 2 && y >= 0
                    && (Integer)get.invoke(null, 0x88ED) == 0    // GL_PIXEL_PACK_BUFFER_BINDING
                    && (Integer)get.invoke(null, 0x0D02) == 0    // GL_PACK_ROW_LENGTH
                    && (Integer)get.invoke(null, 0x0D03) == 0    // GL_PACK_SKIP_ROWS
                    && (Integer)get.invoke(null, 0x0D04) == 0) { // GL_PACK_SKIP_PIXELS
                Method bind = gl.getMethod("glBindFramebuffer", int.class, int.class);
                Method read = gl.getMethod("glReadPixels", int.class, int.class, int.class, int.class,
                                           int.class, int.class, ByteBuffer.class);
                int previous = (Integer)get.invoke(null, 0x8CAA); // GL_READ_FRAMEBUFFER_BINDING
                int x = width / 2 - 1, row = height / 2 - 1;
                ByteBuffer from = ByteBuffer.allocateDirect(16), to = ByteBuffer.allocateDirect(16);
                // 不同初值避免两次回读均未写入时误报一致。2 × 4 字节一行符合所有合法 pack alignment。
                for (int i = 0; i < 16; ++i) to.put(i, (byte)0x5a);
                try {
                    bind.invoke(null, 0x8CA8, source);
                    if ((Integer)get.invoke(null, 0x0C02) == 0x8CE0) { // GL_COLOR_ATTACHMENT0
                        read.invoke(null, x, row, 2, 2, 0x1908, 0x1401, from);
                        bind.invoke(null, 0x8CA8, 0);
                        int buffer = (Integer)get.invoke(null, 0x0C02);
                        // 单缓冲仅在确认没有 back buffer 时读取 front，双缓冲永远不以已显示的旧图替代目标。
                        boolean single = (buffer == 0x0404 || buffer == 0x0400)
                            && (Integer)get.invoke(null, 0x0C32) == 0; // GL_DOUBLEBUFFER
                        if (buffer == 0x0405 || buffer == 0x0402 || single) { // GL_BACK / GL_BACK_LEFT
                            read.invoke(null, x, row + y, 2, 2, 0x1908, 0x1401, to);
                            boolean equal = true;
                            CRC32 src = new CRC32(), dst = new CRC32();
                            for (int i = 0; i < 16; ++i) {
                                if ((i & 3) == 3) continue;
                                src.update(from.get(i));
                                dst.update(to.get(i));
                                if (from.get(i) != to.get(i)) equal = false;
                            }
                            result = equal ? "rgb-match" : "rgb-different";
                            long size = ((long)width << 32) | (height & 0xffffffffL);
                            if (history[4] != 0 && history[5] == size) {
                                change = "prev=" + history[4] + " srcChanged=" + (src.getValue() != history[2])
                                    + " dstChanged=" + (dst.getValue() != history[3]);
                            } else change = "history=initial";
                            history[2] = src.getValue();
                            history[3] = dst.getValue();
                            history[4] = frame;
                            history[5] = size;
                        }
                    }
                } finally {
                    bind.invoke(null, 0x8CA8, previous);
                }
            }
        } catch (ReflectiveOperationException | RuntimeException | LinkageError failure) {
            result = "unavailable";
        }
        System.err.println("[AMCL-FRAME] copy=" + frame + " size=" + width + "x" + height
            + " dstY=" + y + " residualScissor=" + clipped + " residualCount=" + history[1]
            + " tagged=" + tagged + " center2x2=" + result + " " + change);
        return history;
    }
}
