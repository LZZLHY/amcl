package com.amcl.graphics;

import java.io.InputStream;
import java.lang.instrument.ClassFileTransformer;
import java.lang.instrument.Instrumentation;
import java.lang.reflect.Proxy;
import java.net.URL;
import java.net.URLClassLoader;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.jar.JarFile;
import org.objectweb.asm.ClassReader;
import org.objectweb.asm.ClassVisitor;
import org.objectweb.asm.ClassWriter;
import org.objectweb.asm.MethodVisitor;
import org.objectweb.asm.Opcodes;

/** 用正式 Agent 变换官方类。隔离加载器只拿到原方法、变换结果及 GL/SDL 窗口替身，不可见 Agent。 */
public final class NativeGlFrameGuardTest implements Opcodes {
    private static final String BASE = "com/mojang/renderpearl/backend/opengl/";
    private static final String ENCODER = BASE + "GlCommandEncoder";
    private static final String STATE = BASE + "GlGlobalState";

    private static void check(boolean ok) { if (!ok) throw new AssertionError(); }

    /** 用 Instrumentation 的登记入口取得实际转化器，拒绝非目标平台、窗口和后端。 */
    private static ClassFileTransformer guard(String platform, String profile, String window, String probe) {
        System.setProperty("amcl.platform.ohos", platform);
        System.setProperty("amcl.graphics.profile", profile);
        System.setProperty("amcl.sdl3", window);
        System.setProperty("amcl.graphics.frameProbe", probe);
        ClassFileTransformer[] registered = new ClassFileTransformer[1];
        Instrumentation inst = (Instrumentation)Proxy.newProxyInstance(NativeGlFrameGuardTest.class.getClassLoader(),
            new Class<?>[]{Instrumentation.class}, (self, method, arguments) -> {
                check(method.getName().equals("addTransformer") && Boolean.FALSE.equals(arguments[1]));
                registered[0] = (ClassFileTransformer)arguments[0];
                return null;
            });
        NativeGlFrameGuard.install(inst);
        return registered[0];
    }

    // 只保留被测调用的布局。真正的缓存更新、附件设置、清除、复制与两条 DSA 都从客户端读取。
    private static java.util.Set<String> methods(String key) {
        switch (key.substring(BASE.length())) {
        case "GlDevice":
            return java.util.Set.of("ensureCurrent", "makeCurrent");
        case "GlCommandEncoder":
            return java.util.Set.of("presentTexture", "clearDepthTexture", "clearStencilTexture", "clearColorTexture",
                "createRenderPass", "beginSubpass", "copyTextureToBuffer");
        case "GlStateManager":
            return java.util.Set.of("_glBindFramebuffer", "getFrameBuffer", "_clear");
        case "DirectStateAccess":
            return java.util.Set.of("bindFrameBufferTextures");
        case "DirectStateAccess$Core":
        case "DirectStateAccess$Emulated":
            return java.util.Set.of("bindFrameBufferTextures", "blitFrameBuffers");
        default:
            return java.util.Set.of();
        }
    }

    /** 不修改任何被测方法。临时装入同名夹具时，留下测试构造器和字段，移出所有同名占位实现。 */
    private static byte[] slice(String key, byte[] source, Path fixture) throws Exception {
        ClassWriter writer = new ClassWriter(0);
        var required = methods(key);
        var found = new java.util.HashSet<String>();
        new ClassReader(Files.readAllBytes(fixture)).accept(new ClassVisitor(ASM9, writer) {
            @Override public void visitEnd() { }
            @Override public MethodVisitor visitMethod(int flags, String name, String desc, String sig, String[] exceptions) {
                if (required.contains(name) && (flags & ACC_ABSTRACT) == 0) return null;
                return super.visitMethod(flags, name, desc, sig, exceptions);
            }
        }, 0);
        new ClassReader(source).accept(new ClassVisitor(ASM9) {
            @Override public MethodVisitor visitMethod(int flags, String name, String desc, String sig, String[] exceptions) {
                if ((flags & ACC_ABSTRACT) != 0 || !required.contains(name) && !name.startsWith("amcl$")) return null;
                if (required.contains(name)) check(found.add(name));
                return writer.visitMethod(flags, name, desc, sig, exceptions);
            }
            @Override public org.objectweb.asm.FieldVisitor visitField(int flags, String name, String desc, String sig, Object value) {
                return name.startsWith("amcl$") ? writer.visitField(flags, name, desc, sig, value) : null;
            }
        }, 0);
        check(found.equals(required));
        writer.visitEnd();
        return writer.toByteArray();
    }

    /** 三轮共享完全相同的原版输入。对照组必须复现错误缓存与五帧旧图，不能只检查注入字段存在。 */
    public static void main(String[] args) throws Exception {
        check(guard("false", "nativegl", "1", "1") == null);
        check(guard("true", "mobilegl", "1", "1") == null);
        check(guard("true", "mobileglues", "1", "1") == null);
        check(guard("true", "minecraft-vulkan", "1", "1") == null);
        check(guard("true", "nativegl", "0", "1") == null);
        Path fixture = Path.of(args[1]);
        try (JarFile jar = new JarFile(args[0])) {
            for (int mode = 0; mode < 4; ++mode) {
                ClassFileTransformer transform = guard("true", "nativegl", "1", mode == 2 ? "1" : "0");
                final int run = mode;
                try (URLClassLoader loader = new URLClassLoader(new URL[]{fixture.toUri().toURL()}, ClassLoader.getPlatformClassLoader()) {
                    @Override protected Class<?> findClass(String name) throws ClassNotFoundException {
                        String key = name.replace('.', '/');
                        if (key.equals("com/mojang/renderpearl/api/device/GpuDeviceLossException")) {
                            try (InputStream in = jar.getInputStream(jar.getJarEntry(key + ".class"))) {
                                byte[] original = in.readAllBytes();
                                return defineClass(name, original, 0, original.length);
                            } catch (Exception failure) { throw new ClassNotFoundException(name, failure); }
                        }
                        boolean device = key.equals(BASE + "GlDevice");
                        boolean patched = key.equals(STATE) || key.equals(ENCODER) || device;
                        if (!patched && (!key.startsWith(BASE) || methods(key).isEmpty())) return super.findClass(name);
                        try (InputStream input = jar.getInputStream(jar.getJarEntry(key + ".class"))) {
                            byte[] bytes = input.readAllBytes();
                            byte[] altered = bytes.clone();
                            altered[altered.length-1] ^= 1;
                            check(transform.transform(this, key, null, null, altered) == null);
                            check(transform.transform(this, key, getClass(), null, bytes) == null);
                            if (patched && run != 0 && (run != 3 || device)) {
                                bytes = transform.transform(this, key, null, null, bytes);
                                check(bytes != null);
                            }
                            if (!key.equals(STATE)) bytes = slice(key, bytes, fixture.resolve(key + ".class"));
                            return defineClass(name, bytes, 0, bytes.length);
                        } catch (Exception failure) { throw new ClassNotFoundException(name, failure); }
                    }
                }) {
                    Class<?> fixtureClass = loader.loadClass((BASE + "WindowFixture").replace('/', '.'));
                    if (mode != 3) fixtureClass.getMethod("exercise",int.class).invoke(null, mode);
                    fixtureClass.getMethod("context",int.class).invoke(null, mode);
                }
            }
        }
        System.out.println("NATIVEGL_FRAME_GUARD_PASS");
    }
}
