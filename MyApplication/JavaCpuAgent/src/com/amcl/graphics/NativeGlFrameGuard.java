package com.amcl.graphics;

import java.io.InputStream;
import java.util.concurrent.atomic.AtomicInteger;
import java.lang.instrument.ClassFileTransformer;
import java.lang.instrument.Instrumentation;
import java.security.MessageDigest;
import java.security.ProtectionDomain;
import org.objectweb.asm.ClassReader;
import org.objectweb.asm.ClassVisitor;
import org.objectweb.asm.ClassWriter;
import org.objectweb.asm.Label;
import org.objectweb.asm.MethodVisitor;
import org.objectweb.asm.Opcodes;

/**
 * 只在鸿蒙 SDL3 系统 OpenGL 下修正经校验的 RenderPearl 呈现边界。Fabric 由 Knot 定义游戏类，
 * 因此复用启动前的首次定义入口，不替换类加载器、不改游戏 JAR。注入代码仅引用原类、JDK 与
 * 该版本已用的 LWJGL 类。各处修正可独立生效，未知或已被其它模组改写的类原样交还。
 */
public final class NativeGlFrameGuard implements ClassFileTransformer, Opcodes {
    private static final String GL = FrameBinding.GL;
    private static final String STATE = GL + "GlGlobalState";
    private static final String ENCODER = GL + "GlCommandEncoder";
    private static final String DEVICE = GL + "GlDevice";
    private static final String DEVICE_SHA = "576ac41e37dd00a41a8f0489afa2704ca00a73ac2520061b4a23c061ee55e4dc";
    // 官方 26.4.1 客户端 c51ee711a01fe08367403248f57ab6be85b372ac，核实际定义字节，不按实例名称猜测。
    private static final String STATE_SHA = "d4b459b8c225515e2d0945a63f14457934ebfcb4cd50cc1954b578917ebe3e8f";
    private static final String ENCODER_SHA = "589bef62a13e76e36fd24bc147017a885beb9b5e205067523c7f2539102bfc0e";
    private static final String PROBE = "amcl$compareFrame";
    private static final String SEQUENCE = "amcl$frameNumber";
    private static final String HISTORY = "amcl$probeHistory";
    private static final String PROBE_DESC = "(IIIIIZJ[J)[J";
    private final boolean probe;
    private final AtomicInteger reports = new AtomicInteger();

    private NativeGlFrameGuard(boolean probe) { this.probe = probe; }

    /** 只认 JVM 启动前冻结的后端与窗口组合。内容对照另需显式开启，普通游戏不生成采样指令。 */
    public static void install(Instrumentation instrumentation) {
        if ("true".equals(System.getProperty("amcl.platform.ohos"))
                && "nativegl".equals(System.getProperty("amcl.graphics.profile"))
                && "1".equals(System.getProperty("amcl.sdl3"))) {
            instrumentation.addTransformer(new NativeGlFrameGuard(
                "1".equals(System.getProperty("amcl.graphics.frameProbe"))), false);
        }
    }

    /** 针对多加载器限制启动日志，拒绝时不输出玩家路径和任意类正文。 */
    private void report(String detail) {
        if (reports.getAndIncrement() < 8) System.err.println("[AMCL-FRAME] " + detail);
    }

    /** 每个目标仅在首次定义时核对指令所在类；结构或摘要不符则整个类不改。 */
    @Override
    public byte[] transform(ClassLoader loader, String owner, Class<?> redefining,
                            ProtectionDomain domain, byte[] bytes) {
        if (loader == null || redefining != null || (!STATE.equals(owner) && !ENCODER.equals(owner) && !DEVICE.equals(owner))) return null;
        try {
            boolean state = STATE.equals(owner);
            boolean device = DEVICE.equals(owner);
            String hash = new java.math.BigInteger(1, MessageDigest.getInstance("SHA-256").digest(bytes)).toString(16);
            if (!(device ? DEVICE_SHA : state ? STATE_SHA : ENCODER_SHA).equals(hash)) {
                report("skipped target=" + owner + " reason=unrecognized-class sha256=" + hash);
                return null;
            }
            ClassReader reader = new ClassReader(bytes);
            ClassWriter writer = new ClassWriter(reader, ClassWriter.COMPUTE_MAXS);
            if (device) {
                FrameContext context = new FrameContext(writer);
                reader.accept(context, 0);
                if (!context.complete()) {
                    report("skipped target=" + owner + " reason=context-sites");
                    return null;
                }
                byte[] result = writer.toByteArray();
                report("active target=" + owner + " check=sdl-thread");
                return result;
            }
            Boundary visitor = new Boundary(writer, state, probe);
            reader.accept(visitor, 0);
            if (visitor.edits != 1 || visitor.earlyHits != (state ? 1 : 0) || visitor.cacheWrites != (state ? 2 : 0)
                    || visitor.windowChecks != (state ? 0 : 1)) {
                report("skipped target=" + owner + " reason=binding-sites");
                return null;
            }
            if (!state) {
                // 先核齐全部依赖的调用点，拒绝只改最后一笔颜色、漏掉清除与附件的半套转换。
                if (visitor.attachmentMask != (FrameBinding.ALL_CLEARS | FrameBinding.COPY_READ)
                        || visitor.attachments != 4 || visitor.clearMask != FrameBinding.ALL_CLEARS
                        || visitor.clears != 3 || visitor.colorOutputs != 1
                        || visitor.passStarts != 1 || visitor.passBinds != 3 || visitor.subpassBinds != 1
                        || visitor.sources != 1 || visitor.blits != 1) {
                    report("skipped target=" + owner + " reason=framebuffer-sites");
                    return null;
                }
                FrameBinding.addSelector(writer);
                if (probe) addProbe(writer);
            }
            byte[] result = writer.toByteArray();
            report("active target=" + owner + " probe=" + (!state && probe));
            return result;
        } catch (Exception | LinkageError failure) {
            report("skipped target=" + owner + " reason=" + failure.getClass().getName());
            return null;
        }
    }

    /** 目标类使用自己的加载器解析 LWJGL。只在显式诊断时嵌入无外部依赖的采样方法。 */
    private static void addProbe(ClassWriter writer) throws Exception {
        writer.visitField(ACC_PRIVATE | ACC_STATIC | ACC_SYNTHETIC, SEQUENCE, "I", null, null).visitEnd();
        writer.visitField(ACC_PRIVATE | ACC_STATIC | ACC_SYNTHETIC, HISTORY, "[J", null, null).visitEnd();
        try (InputStream input = NativeGlFrameGuard.class.getResourceAsStream("NativeGlFrameProbe.class")) {
            if (input == null) throw new IllegalStateException("missing-probe");
            final boolean[] found = {false};
            new ClassReader(input).accept(new ClassVisitor(ASM9) {
                @Override public MethodVisitor visitMethod(int access, String name, String desc,
                                                          String signature, String[] exceptions) {
                    if (!"compare".equals(name) || !PROBE_DESC.equals(desc)) return null;
                    found[0] = true;
                    return writer.visitMethod(ACC_PRIVATE | ACC_STATIC | ACC_SYNTHETIC, PROBE, desc, null, null);
                }
            }, ClassReader.SKIP_DEBUG);
            if (!found[0]) throw new IllegalStateException("missing-compare");
        }
    }

    /** 完整类摘要锁定调用顺序及局部变量。在原版缓存状态更新之后、末次窗口复制之前落实真实裁剪状态。 */
    private static final class Boundary extends ClassVisitor {
        private final boolean state, probe;
        int edits, earlyHits, cacheWrites, windowChecks, attachmentMask, attachments, sources, blits;
        int clearMask, clears, colorOutputs, passStarts, passBinds, subpassBinds;
        Boundary(ClassWriter writer, boolean state, boolean probe) {
            super(ASM9, writer);
            this.state = state;
            this.probe = probe;
        }

        @Override public MethodVisitor visitMethod(int access, String name, String desc, String sig, String[] exceptions) {
            MethodVisitor next = super.visitMethod(access, name, desc, sig, exceptions);
            if (state && "makeCurrent".equals(name) && "(JJ)V".equals(desc)) return binding(next);
            if (!state && "presentTexture".equals(name)
                    && "(JLcom/mojang/renderpearl/api/textures/GpuTextureView;II)V".equals(desc)) return present(next);
            if (!state) {
                if ("createRenderPass".equals(name) && ("(Lcom/mojang/renderpearl/api/commands/RenderPassDescriptor;)"
                        + "Lcom/mojang/renderpearl/backend/api/RenderPassBackend;").equals(desc)) return renderPass(next, true);
                if ("beginSubpass".equals(name)
                        && "(Lcom/mojang/renderpearl/api/pipeline/RenderPassLayout;I)V".equals(desc)) return renderPass(next, false);
                String texture = "(Lcom/mojang/renderpearl/api/textures/GpuTexture;";
                if ("clearDepthTexture".equals(name) && (texture + "D)V").equals(desc)) return attachment(next, FrameBinding.CLEAR_DEPTH);
                if ("clearStencilTexture".equals(name) && (texture + "B)V").equals(desc)) return attachment(next, FrameBinding.CLEAR_STENCIL);
                if ("clearColorTexture".equals(name) && (texture + "Lorg/joml/Vector4fc;)V").equals(desc)) return attachment(next, FrameBinding.CLEAR_COLOR);
                if ("copyTextureToBuffer".equals(name)
                        && (texture + "Lcom/mojang/renderpearl/api/buffers/GpuBuffer;JIIIII)V").equals(desc))
                    return attachment(next, FrameBinding.COPY_READ);
            }
            return next;
        }

        /** 正常颜色、深度清除和子通道可能命中同一缓存。通道尾部的第三次绑定是归零，
         * 没有后续写入，沿用原方法。注册点数量由外层整体核对。 */
        private MethodVisitor renderPass(MethodVisitor next, final boolean starting) {
            return new MethodVisitor(ASM9, next) {
                @Override public void visitMethodInsn(int op, String owner, String call, String desc, boolean iface) {
                    if (op == INVOKEVIRTUAL && (GL + "GlStateManager").equals(owner)) {
                        if ("_glBindFramebuffer".equals(call) && "(II)V".equals(desc)) {
                            if (starting) passBinds++;
                            else subpassBinds++;
                            if (!starting || passBinds <= 2) {
                                FrameBinding.selectPassTarget(mv);
                                return;
                            }
                        }
                        if (starting && "_enableScissorTest".equals(call) && "()V".equals(desc)) {
                            super.visitMethodInsn(op, owner, call, desc, iface);
                            FrameBinding.passStart(mv);
                            passStarts++;
                            return;
                        }
                    }
                    super.visitMethodInsn(op, owner, call, desc, iface);
                }
            };
        }

        /** 这些方法把临时附件挂到明确的读或写目标。清深度/模板的 GL_NONE 仍按游戏语义临时使用。 */
        private MethodVisitor attachment(MethodVisitor next, final int site) {
            return new MethodVisitor(ASM9, next) {
                @Override public void visitMethodInsn(int op, String owner, String call, String descriptor, boolean iface) {
                    boolean read = site == FrameBinding.COPY_READ;
                    boolean attach = FrameBinding.attachment(op, owner, call, descriptor);
                    if (attach) {
                        FrameBinding.select(mv, read ? FrameBinding.READ : FrameBinding.DRAW,
                            read ? "readFbo" : "drawFbo");
                        attachmentMask |= site;
                        attachments++;
                    }
                    super.visitMethodInsn(op, owner, call, descriptor, iface);
                    // 缓存仍由原方法更新。切换到读回路径或普通渲染通道时不注入完整清除语义。
                    if (!read && op == INVOKEVIRTUAL && (GL + "GlStateManager").equals(owner)
                            && "_disableScissorTest".equals(call) && "()V".equals(descriptor)) {
                        FrameBinding.fullClear(mv, site);
                        clearMask |= site;
                        clears++;
                    }
                    if (attach && read) FrameBinding.textureRead(mv);
                    if (attach && site == FrameBinding.CLEAR_COLOR) {
                        FrameBinding.colorOutput(mv);
                        colorOutputs++;
                    }
                }
            };
        }

        /** 当前 Java 窗口和上下文相同也要让 SDL 确认真实绘制目标，不能跳过复制前的检查。
         * 命中时 SDL 在当前线程直接返回，不调用 eglMakeCurrent。失败不发布成功缓存，下一帧仍能重试。 */
        private MethodVisitor binding(MethodVisitor next) {
            return new MethodVisitor(ASM9, next) {
                boolean check;
                @Override public void visitFieldInsn(int op, String owner, String field, String descriptor) {
                    if (op == PUTSTATIC && STATE.equals(owner) && "J".equals(descriptor)
                            && ("currentWindow".equals(field) || "currentContext".equals(field))) {
                        mv.visitInsn(POP2);
                        cacheWrites++;
                    } else super.visitFieldInsn(op, owner, field, descriptor);
                }
                @Override public void visitMethodInsn(int op, String owner, String call, String descriptor, boolean iface) {
                    super.visitMethodInsn(op, owner, call, descriptor, iface);
                    check = op == INVOKESTATIC && "org/lwjgl/sdl/SDLVideo".equals(owner)
                        && "SDL_GL_MakeCurrent".equals(call) && "(JJ)Z".equals(descriptor);
                }
                @Override public void visitInsn(int op) {
                    // 原版第一个 RETURN 是纯 Java 缓存命中。落入紧接着的同一 SDL 调用，保留原分支和栈帧。
                    if (op == RETURN && edits == 0) { earlyHits++; return; }
                    if (!check || op != POP) { super.visitInsn(op); return; }
                    check = false;
                    Label commit = new Label();
                    mv.visitJumpInsn(IFNE, commit);
                    mv.visitInsn(LCONST_0);
                    mv.visitVarInsn(LSTORE, 0);
                    mv.visitInsn(LCONST_0);
                    mv.visitVarInsn(LSTORE, 2);
                    mv.visitLabel(commit);
                    mv.visitFrame(F_SAME, 0, null, 0, null);
                    mv.visitVarInsn(LLOAD, 0);
                    mv.visitFieldInsn(PUTSTATIC, STATE, "currentWindow", "J");
                    mv.visitVarInsn(LLOAD, 2);
                    mv.visitFieldInsn(PUTSTATIC, STATE, "currentContext", "J");
                    edits++;
                }
            };
        }

        /** 原版在此明确要求整帧复制。状态缓存可能跳过 glDisable，留下模组或外部代码设置的真实裁剪框。
         * 不触碰世界/GUI 内部合法裁剪，不禁用 DSA，不插入等待。诊断开关在变换期消解。 */
        private MethodVisitor present(MethodVisitor next) {
            return new MethodVisitor(ASM9, next) {
                final FrameBinding.Copy copy = new FrameBinding.Copy();

                @Override public void visitMaxs(int stack, int locals) {
                    copy.handler(mv);
                    super.visitMaxs(stack, locals);
                }

                @Override public void visitMethodInsn(int op, String owner, String call, String descriptor, boolean iface) {
                    boolean blit = FrameBinding.blit(op, owner, call, descriptor);
                    if (FrameBinding.attachment(op, owner, call, descriptor)) {
                        copy.prepare(mv);
                        sources++;
                    }
                    if (blit) copy.route(mv);
                    super.visitMethodInsn(op, owner, call, descriptor, iface);
                    if (blit) {
                        copy.finish(mv);
                        blits++;
                    }
                    if (op == INVOKEVIRTUAL && (GL + "GlDevice").equals(owner)
                            && "makeCurrent".equals(call) && "(J)V".equals(descriptor)) {
                        // 主面暂不可用时禁止把最后的窗口复制发往仍为 current 的辅助面。
                        Label bound = new Label();
                        mv.visitVarInsn(LLOAD, 1);
                        mv.visitMethodInsn(INVOKESTATIC, STATE, "isWindowCurrent", "(J)Z", false);
                        mv.visitJumpInsn(IFNE, bound);
                        mv.visitInsn(RETURN);
                        mv.visitLabel(bound);
                        mv.visitFrame(F_SAME, 0, null, 0, null);
                        windowChecks++;
                    }
                    if (op != INVOKEVIRTUAL || !(GL + "GlStateManager").equals(owner)
                            || !"_disableScissorTest".equals(call) || !"()V".equals(descriptor)) return;
                    if (probe) {
                        mv.visitIntInsn(SIPUSH, 0x0C11);
                        mv.visitMethodInsn(INVOKESTATIC, "org/lwjgl/opengl/GL33C", "glIsEnabled", "(I)Z", false);
                        mv.visitVarInsn(ISTORE, 9);
                    }
                    mv.visitIntInsn(SIPUSH, 0x0C11);
                    mv.visitMethodInsn(INVOKESTATIC, "org/lwjgl/opengl/GL33C", "glDisable", "(I)V", false);
                    edits++;
                }
                @Override public void visitInsn(int op) {
                    if (probe && op == RETURN) {
                        mv.visitFieldInsn(GETSTATIC, ENCODER, SEQUENCE, "I");
                        mv.visitInsn(ICONST_1);
                        mv.visitInsn(IADD);
                        mv.visitInsn(DUP);
                        mv.visitFieldInsn(PUTSTATIC, ENCODER, SEQUENCE, "I");
                        mv.visitVarInsn(ALOAD, 0);
                        mv.visitFieldInsn(GETFIELD, ENCODER, "drawFbo", "I");
                        // 26.4.1 的局部槽 6/7/8 分别是目标 Y、复制宽和高，9 是本次真实裁剪开关。
                        for (int i = 6; i <= 9; i++) mv.visitVarInsn(ILOAD, i);
                        mv.visitVarInsn(LLOAD, 1);
                        mv.visitFieldInsn(GETSTATIC, ENCODER, HISTORY, "[J");
                        mv.visitMethodInsn(INVOKESTATIC, ENCODER, PROBE, PROBE_DESC, false);
                        mv.visitFieldInsn(PUTSTATIC, ENCODER, HISTORY, "[J");
                    }
                    super.visitInsn(op);
                }
            };
        }
    }
}
