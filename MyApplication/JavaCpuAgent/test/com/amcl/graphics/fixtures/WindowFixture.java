package com.mojang.renderpearl.backend.opengl;

import com.mojang.renderpearl.api.textures.GpuTextureView;
import com.mojang.renderpearl.api.commands.RenderPassDescriptor;
import com.mojang.renderpearl.api.pipeline.RenderPassLayout;
import org.lwjgl.opengl.GL33C;
import org.lwjgl.sdl.SDLVideo;
import org.lwjgl.sdl.SDLHints;

/** 保留字段与设备边界。原版状态管理器、清除、复制及两种 DSA 在独立加载器中由测试入口装入。 */
class GlCommandEncoder {
    GlStateManager stateManager = new GlStateManager();
    GlDevice device = new GlDevice(stateManager);
    int drawFbo = 7, readFbo = 17;
    java.util.List<FrameBufferAttachment> renderPassAttachments = new java.util.ArrayList<>();
    GlRenderPipeline lastPipeline;
    void beginSubpass(RenderPassLayout layout, int index) { throw new AssertionError("missing subpass"); }
}
class GlDevice {
    final GlStateManager state;
    DirectStateAccess access;
    GlDevice(GlStateManager manager) { state = manager; access = new DirectStateAccess.Core(manager); }
    final long glContext = 8L, initialWindowHandle = 7L;
    void ensureCurrent() { throw new AssertionError("missing device check"); }
    void makeCurrent(long window) { throw new AssertionError("missing device bind"); }
    DirectStateAccess directStateAccess() { return access; }
    GlDebugLabel debugLabels() { return new GlDebugLabel(); }
    FrameBufferCache frameBufferCache() { return new FrameBufferCache(); }
}
class GlStateManager {
    int readFbo = 11, writeFbo;
    void _enableScissorTest() { /* 由用例模拟缓存命中。 */ }
    void _disableScissorTest() { /* 游戏缓存认为裁剪已关闭，真实状态由 GL33C 记录。 */ }
    void _depthMask(boolean value) { }
    void _colorMask(int value) { }
    static void clearGlErrors() { /* 入口无挂起的 GL 错误。 */ }
    void _glBindFramebuffer(int target, int value) { throw new AssertionError("missing real bind"); }
    int getFrameBuffer(int target) { throw new AssertionError("missing real query"); }
}
class GlTexture implements com.mojang.renderpearl.api.textures.GpuTexture {
    int id = 123;
    int glId() { return id; }
    int levels = 1;
    public int getMipLevels() { return levels; }
}
// 描述符、调试组与 FBO 查找提供确定输入。附件选择、区域和子通道绑定执行官方方法。
interface FrameBufferAttachment { }
class GlBuffer implements com.mojang.renderpearl.api.buffers.GpuBuffer {
    void checkCanBeUsed() { }
    int handle() { return 23; }
}
class GlConst {
    static int toGlExternalId(com.mojang.renderpearl.api.GpuFormat format) {
        return format.hasColorAspect() ? 0x1908 : 0x1902;
    }
    static int toGlType(com.mojang.renderpearl.api.GpuFormat format) {
        return format.hasColorAspect() ? 0x1401 : 0x1406;
    }
}
class GlTextureView implements GpuTextureView, FrameBufferAttachment {
    private final boolean color;
    GlTextureView(boolean color) { this.color = color; }
    public int getWidth(int level) { return 160; }
    public int getHeight(int level) { return 92; }
    public GlTexture texture() {
        return new GlTexture() {
            public com.mojang.renderpearl.api.GpuFormat getFormat() {
                return new com.mojang.renderpearl.api.GpuFormat(color);
            }
        };
    }
}
class GlDebugLabel { void pushDebugGroup(java.util.function.Supplier<String> label) { } }
class GlRenderPipeline { }
class FrameBufferCache {
    int getFbo(DirectStateAccess api, java.util.List<?> colors, FrameBufferAttachment depth) {
        if (colors.size() != (depth == null ? 1 : 0)) throw new AssertionError("attachments");
        return 7;
    }
}
class GlRenderPass implements com.mojang.renderpearl.backend.api.RenderPassBackend {
    GlRenderPass(GlCommandEncoder encoder, GlDevice device, com.mojang.renderpearl.util.ScissorState state,
                 RenderPassLayout layout) {
        if (!state.correct) throw new AssertionError("area changed");
    }
}

abstract class DirectStateAccess {
    protected final GlStateManager stateManager;
    DirectStateAccess(GlStateManager state) { stateManager = state; }
    public abstract void bindFrameBufferTextures(int f,int[] color,int[] levels,int depth,int mip,int stencil,int stencilMip,int target);
    public abstract void blitFrameBuffers(int a,int b,int x,int y,int w,int h,int dx,int dy,int right,int bottom,int mask,int filter);
    static final class Core extends DirectStateAccess {
        Core(GlStateManager state) { super(state); }
        public void bindFrameBufferTextures(int f,int[] c,int[] l,int d,int m,int s,int i,int t) { throw new AssertionError(); }
        public void blitFrameBuffers(int a,int b,int x,int y,int w,int h,int dx,int dy,int r,int b0,int mask,int filter) { throw new AssertionError(); }
    }
    static final class Emulated extends DirectStateAccess {
        Emulated(GlStateManager state) { super(state); }
        public void bindFrameBufferTextures(int f,int[] c,int[] l,int d,int m,int s,int i,int t) { throw new AssertionError(); }
        public void blitFrameBuffers(int a,int b,int x,int y,int w,int h,int dx,int dy,int r,int b0,int mask,int filter) { throw new AssertionError(); }
    }
}

/** 在独立的窗口域执行原版方法，验证驱动失败不会毒化后续请求、旧图不反复出现、回读不污染状态。 */
public final class WindowFixture {
    /** 让游戏状态缓存保持命中，实际驱动分别残留裁剪、禁止写入或关闭颜色输出。
     * 只测试独立的完整纹理清除。上游方法自行选择层级，必须在每次真实写入时满足条件。 */
    private static void checkFullClears(int mode, GlCommandEncoder encoder) throws Exception {
        org.joml.Vector4fc tint = new org.joml.Vector4fc() {
            public float x() { return .25f; }
            public float y() { return .5f; }
            public float z() { return .75f; }
            public float w() { return 1f; }
        };
        var manager = encoder.stateManager;
        Class<?> texture = com.mojang.renderpearl.api.textures.GpuTexture.class;
        var methods = new java.lang.reflect.Method[] {
            encoder.getClass().getDeclaredMethod("clearColorTexture", texture, org.joml.Vector4fc.class),
            encoder.getClass().getDeclaredMethod("clearDepthTexture", texture, double.class),
            encoder.getClass().getDeclaredMethod("clearStencilTexture", texture, byte.class)
        };
        Object[] values = { tint, 1d, (byte)83 };
        var image = new GlTexture();
        image.levels = 3;
        int scenarios = 0;
        for (int kind = 0; kind < methods.length; kind++) {
            int masks = kind == 0 ? 8 : 4;
            for (int sample = 1; sample <= masks; sample++) {
                int fault = sample % masks;
                // 上轮末尾可能故意关了窗口写入或直接改绑。先重建与缓存一致的干净起点。
                manager._glBindFramebuffer(0x8d40, 0);
                GL33C.drawFbo = GL33C.readFbo = 0;
                GL33C.drawBack = true;
                manager._glBindFramebuffer(0x8d40, 7);
                GL33C.clipped = (fault & 1) != 0;
                GL33C.colorSelected = (fault & 4) == 0;
                GL33C.colorWritable = kind != 0 || (fault & 2) == 0;
                GL33C.depthWritable = kind != 1 || (fault & 2) == 0;
                GL33C.stencilWritable = kind != 2 || (fault & 2) == 0;
                GL33C.fullClears = GL33C.clearCalls = GL33C.damage = 0;
                GL33C.colorMasks = GL33C.depthMasks = GL33C.stencilMasks = 0;
                int disables = GL33C.disables;
                methods[kind].invoke(encoder, image, values[kind]);
                int expected = mode != 0 || fault == 0 ? image.levels : 0;
                if (GL33C.clearCalls != image.levels || GL33C.fullClears != expected || GL33C.damage != 0)
                    throw new AssertionError("incomplete texture clear kind=" + kind + " fault=" + fault);
                if (GL33C.readFbo != 0 || GL33C.drawFbo != 0 || !GL33C.drawBack)
                    throw new AssertionError("clear poisoned the next target kind=" + kind + " mode=" + mode);
                if (mode != 0 && (GL33C.disables-disables != 1
                        || GL33C.colorMasks != (kind == 0 ? 1 : 0)
                        || GL33C.depthMasks != (kind == 1 ? 1 : 0)
                        || GL33C.stencilMasks != (kind == 2 ? 1 : 0)))
                    throw new AssertionError("write state repeated per mip or escaped the requested aspect");
                ++scenarios;
            }
        }
        if (scenarios != 16) throw new AssertionError("clear cases");
        GL33C.clipped = false;
        GL33C.colorSelected = GL33C.colorWritable = GL33C.depthWritable = GL33C.stencilWritable = true;
    }

    /** 渲染通道与完整清除的契约相反。必须保留局部矩形，没有清除值则不得改写内容。 */
    private static void checkArea(int mode, GlCommandEncoder encoder) throws Exception {
        var start = encoder.getClass().getDeclaredMethod("createRenderPass", RenderPassDescriptor.class);
        var tint = new org.joml.Vector4fc() {
            public float x() { return .25f; }
            public float y() { return .5f; }
            public float z() { return .75f; }
            public float w() { return 1f; }
        };
        for (boolean color : new boolean[]{true, false}) {
            var layout = new RenderPassLayout(color);
            for (boolean clear : new boolean[]{true, false}) {
                var value = clear ? new RenderPassDescriptor.Attachment.ClearValue(tint, 1f, (byte)0) : null;
                var image = new RenderPassDescriptor.Attachment(new GlTextureView(color), value);
                encoder.stateManager._glBindFramebuffer(0x8d40, 7);
                GL33C.drawFbo = 97;
                GL33C.color = 123;
                GL33C.colorWritable = GL33C.depthWritable = false;
                GL33C.clipped = GL33C.area = GL33C.passClear = false;
                GL33C.clearCalls = GL33C.damage = 0;
                start.invoke(encoder, new RenderPassDescriptor(java.util.List.of(image), layout));
                if (GL33C.clearCalls != (clear ? 1 : 0) || !GL33C.area || GL33C.passTarget != 7)
                    throw new AssertionError("unexpected pass");
                if (mode == 0 && clear && GL33C.passClear) throw new AssertionError("negative control");
                if (mode != 0 && (!GL33C.clipped || GL33C.passClear != clear || GL33C.damage != 0
                        || !GL33C.colorWritable || !GL33C.depthWritable))
                    throw new AssertionError("incomplete area clear or incorrect pass state");
                // 同一子通道重选时缓存仍为 7，实际 DRAW 已被其他调用方改至 97。
                GL33C.drawFbo = 97;
                encoder.beginSubpass(layout, 0);
                if (GL33C.passTarget != (mode == 0 ? 97 : 7)) throw new AssertionError("subpass target");
                encoder.stateManager._glBindFramebuffer(0x8d40, 0);
            }
        }
        GL33C.clipped = GL33C.area = false;
        GL33C.colorWritable = GL33C.depthWritable = true;
    }

    /** 读回保留原矩形、格式、行长及 PBO 偏移，深度分支不设置颜色读取源。 */
    private static void checkTransfer(int mode, GlCommandEncoder encoder) throws Exception {
        var copy = encoder.getClass().getDeclaredMethod("copyTextureToBuffer",
            com.mojang.renderpearl.api.textures.GpuTexture.class,
            com.mojang.renderpearl.api.buffers.GpuBuffer.class, long.class, int.class,
            int.class, int.class, int.class, int.class);
        for (boolean color : new boolean[]{true, false}) {
            encoder.stateManager._glBindFramebuffer(0x8ca8, 17);
            GL33C.seedTransfer();
            GL33C.damage = 0;
            GL33C.readFbo = 97;
            copy.invoke(encoder, new GlTextureView(color).texture(), new GlBuffer(), 28L, 0, 3, 5, 7, 5);
            if (GL33C.transferred != (mode != 0) || GL33C.errorCheck || GL33C.readFbo != 0)
                throw new AssertionError("unexpected texture copy");
            if (mode != 0 && (GL33C.damage != 0 || GL33C.transferSelections != (color ? 1 : 0)))
                throw new AssertionError("wrong read attachment");
            GL33C.readColor = true;
        }
    }

    /** 两种 DSA 分开注入缓存命中时的物理改绑，并在清除处而不是只在末次像素查错。 */
    private static void checkAttachments(int mode, GlCommandEncoder encoder, GpuTextureView view,
                                         java.lang.reflect.Method present) throws Exception {
        var states = encoder.stateManager;
        for (boolean core : new boolean[] {true, false}) {
            encoder.device.access = core ? new DirectStateAccess.Core(states) : new DirectStateAccess.Emulated(states);
            checkTransfer(mode, encoder);
            checkArea(mode, encoder);
            checkFullClears(mode, encoder);
            for (boolean stencil : new boolean[] {true, false}) {
                var clear = encoder.getClass().getDeclaredMethod(stencil ? "clearStencilTexture" : "clearDepthTexture",
                    com.mojang.renderpearl.api.textures.GpuTexture.class, stencil ? byte.class : double.class);
                for (int target : new int[] {0, 7, 97}) {
                    states._glBindFramebuffer(0x8d40, 7);
                    GL33C.drawFbo = target;
                    GL33C.damage = 0; GL33C.lastClear = -1; GL33C.drawBack = true;
                    if (stencil) clear.invoke(encoder, new GlTexture(), (byte)1);
                    else clear.invoke(encoder, new GlTexture(), 1d);
                    int expected = mode == 0 ? target : 7;
                    if (GL33C.lastClear != expected || (GL33C.damage > 0) != (expected == 97)
                            || GL33C.drawBack != (expected != 0)) throw new AssertionError("early mutation " + target);
                    if (GL33C.drawFbo != 0 || GL33C.readFbo != 0) throw new AssertionError("clear leaked binding");
                }
            }
            // 清除路径与最终复制各自独立。仅关闭读选择、仅关闭窗口输出、二者都关，另加实际绑定偏移。
            for (int mask = 1; mask <= 7; ++mask) {
                states._glBindFramebuffer(0x8ca8, 7);
                states._glBindFramebuffer(0x8ca9, 0);
                GL33C.readColor = (mask & 1) == 0; GL33C.drawBack = (mask & 2) == 0;
                if ((mask & 4) != 0) { GL33C.drawFbo = 97; GL33C.readFbo = 97; }
                GL33C.damage = 0; GL33C.frame = 1000 + mask; GL33C.clipped = false;
                present.invoke(encoder, 42L, view, 160, 96);
                boolean delivered = GL33C.back[GL33C.frame%5] == GL33C.frame;
                if (mode != 0 && (!delivered || GL33C.damage != 0 || GL33C.drawFbo != 0 || GL33C.readFbo != 7))
                    throw new AssertionError("lost route " + mask + " core=" + core);
                if (mode == 0 && (mask & 3) != 0 && delivered) throw new AssertionError("unprotected route");
            }
            if (mode == 0) continue;
            states._glBindFramebuffer(0x8ca8, 11);
            states._glBindFramebuffer(0x8ca9, 97);
            GL33C.failBlit = true;
            try {
                present.invoke(encoder, 42L, view, 160, 96);
                throw new AssertionError("injected blit passed");
            } catch (java.lang.reflect.InvocationTargetException failure) {
                if (!(failure.getCause() instanceof IllegalStateException)) throw failure;
            } finally { GL33C.failBlit = false; }
            if (GL33C.drawFbo != 97 || GL33C.readFbo != 11
                    || states.getFrameBuffer(0x8ca9) != 97 || states.getFrameBuffer(0x8ca8) != 11)
                throw new AssertionError("exception leaked binding");
        }
        if (mode != 2 && (GL33C.reads != 0 || GL33C.queries != 0)) throw new AssertionError("unexpected readback");
        System.out.println("ATTACHMENT_GUARD_PASS mode=" + mode);
    }

    /** 真实设备方法读取的是调用线程的 SDL 绑定。交换失败不归还旧缓存的写权限。 */
    public static void context(int mode) throws Exception {
        GlCommandEncoder encoder = new GlCommandEncoder();
        GlDevice device = encoder.device;
        SDLVideo.success = true;
        device.makeCurrent(0);
        int initial = SDLVideo.calls;
        for (int i=0; i<1000; ++i) device.ensureCurrent();
        if (SDLVideo.calls != initial) throw new AssertionError("stable context rebound");
        SDLVideo.lose();
        device.ensureCurrent();
        if (mode == 0) {
            if (SDLVideo.SDL_GL_GetCurrentContext() != 0) throw new AssertionError("lost negative control");
            return;
        }
        if (SDLVideo.SDL_GL_GetCurrentContext() != 8 || SDLVideo.actual != 7 || SDLVideo.calls != initial + 1)
            throw new AssertionError("park after lost swap");
        // 合法辅助面仍持有同一上下文。离屏命令不能切换到另一窗口。
        device.makeCurrent(77);
        int stable = SDLVideo.calls;
        device.ensureCurrent();
        if (SDLVideo.actual != 77 || SDLVideo.calls != stable) throw new AssertionError("stole auxiliary");
        // 线程迁移时 Java 的静态缓存可能仍指向原线程。真实新线程本身须有一次绑定。
        SDLVideo.lose();
        var error = new java.util.concurrent.atomic.AtomicReference<Throwable>();
        Thread next = new Thread(() -> {
            try {
                device.ensureCurrent();
                if (SDLVideo.SDL_GL_GetCurrentContext() != 8) throw new AssertionError("thread-local");
                SDLVideo.lose();
            } catch (Throwable t) { error.set(t); }
        });
        next.start(); next.join();
        if (error.get()!=null) throw new AssertionError(error.get());
        device.ensureCurrent();
        if (SDLVideo.SDL_GL_GetCurrentContext()!=8 || SDLVideo.actual!=7) throw new AssertionError("return");
        // 两个目标都不可用时，最先到达的真实清除操作必须在变更附件之前失败，不能误写。
        SDLVideo.lose();
        SDLVideo.success=false;
        GL33C.drawFbo=97; GL33C.damage=0; GL33C.lastClear=-1;
        int failedAt = SDLVideo.calls;
        try {
            var clear = encoder.getClass().getDeclaredMethod("clearDepthTexture",
                com.mojang.renderpearl.api.textures.GpuTexture.class, double.class);
            clear.invoke(encoder, new GlTexture(), 1d);
            throw new AssertionError("no context for clear");
        } catch (java.lang.reflect.InvocationTargetException e) {
            if (!e.getCause().getClass().getSimpleName().equals("GpuDeviceLossException")) throw e;
        }
        if (GL33C.damage!=0 || GL33C.lastClear!=-1 || SDLVideo.calls!=failedAt+1)
            throw new AssertionError("unsafe mutation or repeated bind");
        SDLVideo.success=true;
        device.ensureCurrent();
        if (SDLVideo.SDL_GL_GetCurrentContext()!=8) throw new AssertionError("next legal bind");
        System.out.println("CONTEXT_GUARD_PASS mode="+mode);
    }

    public static void exercise(int mode) throws Exception {
        Class<?> state = Class.forName("com.mojang.renderpearl.backend.opengl.GlGlobalState");
        var bind = state.getDeclaredMethod("makeCurrent", long.class, long.class);
        var window = state.getDeclaredMethod("isWindowCurrent",long.class);
        var context = state.getDeclaredMethod("isContextCurrent",long.class);
        SDLVideo.success = false;
        bind.invoke(null,42L,8L);
        if ((Boolean)window.invoke(null,42L) != (mode == 0) || (Boolean)context.invoke(null,8L) != (mode == 0))
            throw new AssertionError("failed bind cached");
        SDLVideo.success = true;
        bind.invoke(null,42L,8L);
        bind.invoke(null,42L,8L);
        if (SDLVideo.calls != (mode == 0 ? 1 : 3) || !(Boolean)window.invoke(null,42L)) throw new AssertionError("retry");
        var encoder = new GlCommandEncoder();
        var present = encoder.getClass().getDeclaredMethod("presentTexture", long.class, GpuTextureView.class, int.class, int.class);
        GpuTextureView view = new GpuTextureView() {
            public int getHeight(int level) { return 92; }
            public int getWidth(int level) { return 160; }
            public GlTexture texture() { return new GlTexture(); }
        };
        // 窗口绑定失败时不应误写辅助表面。恢复后的第一帧需要再次尝试同一请求。
        if (mode != 0) {
            SDLVideo.success=false;
            bind.invoke(null,77L,8L);
            present.invoke(encoder,77L,view,160,96);
            if (GL33C.disables != 0) throw new AssertionError("unbound copy");
            SDLVideo.success=true;
            bind.invoke(null,42L,8L);
        }
        // 外部调用成功切到辅助窗口，当前游戏缓存仍指向主窗。旧路径会一直跳过相同请求。
        SDLVideo.actual = 77L;
        int stale = 0;
        for (int i=0; i<770; ++i) {
            GL33C.frame=i;
            GL33C.clipped=i>=5;
            GL33C.pack=i==256;
            GL33C.failRead=i==512;
            present.invoke(encoder,42L,view,160,96);
            if (SDLVideo.actual != (mode == 0 ? 77L : 42L)) throw new AssertionError("stale Java window");
            boolean sampled = (i % 256 == 0) || (i >= 5 && i < 8);
            if (SDLHints.marker != (mode == 2 && sampled ? i+1 : 0)) throw new AssertionError("copy tag=" + i);
            if (GL33C.readFbo != 11) throw new AssertionError("read binding leaked");
            if (GL33C.back[i%5] != i) stale++;
        }
        if (stale != (mode == 0 ? 765 : 0)) throw new AssertionError("stale="+stale);
        if (GL33C.disables != (mode == 0 ? 0 : 770)) throw new AssertionError("scissor");
        if (mode != 2 && (GL33C.reads != 0 || GL33C.queries != 0 || SDLHints.writes != 0)) throw new AssertionError("normal path queried driver");
        if (mode == 2 && (GL33C.reads != 11 || !GL33C.failReached)) throw new AssertionError("probe="+GL33C.reads);
        checkAttachments(mode, encoder, view, present);
        System.out.println("mode=" + mode + " stale=" + stale + " reads=" + GL33C.reads);
    }
}
