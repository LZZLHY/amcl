package com.amcl.graphics;

import org.objectweb.asm.ClassWriter;
import org.objectweb.asm.Label;
import org.objectweb.asm.MethodVisitor;
import org.objectweb.asm.Opcodes;

/**
 * 只由已验证完整类摘要的 26.4.1 桌面 GL 编码器使用。沿用游戏的状态管理器和 DSA，
 * 在目标缓存命中、因而原版不会绑定时补一笔真实绑定。不得向别的加载器引入 Agent 类型。
 */
final class FrameBinding implements Opcodes {
    static final String GL = "com/mojang/renderpearl/backend/opengl/";
    static final String ENCODER = GL + "GlCommandEncoder";
    static final String API = "org/lwjgl/opengl/GL33C";
    private static final String MANAGER = GL + "GlStateManager";
    private static final String DSA = GL + "DirectStateAccess";
    private static final String SELECT = "amcl$selectFramebuffer";
    private static final String SELECT_DESC = "(L" + MANAGER + ";II)V";
    static final int DRAW = 0x8ca9, READ = 0x8ca8;
    private static final int FRAMEBUFFER = 0x8d40;
    private static final int BACK = 0x405, COLOR0 = 0x8ce0;
    private static final int SCISSOR_TEST = 0x0c11, FRONT = 0x0404;
    static final int CLEAR_DEPTH = 1, CLEAR_STENCIL = 2, CLEAR_COLOR = 4, COPY_READ = 8;
    static final int ALL_CLEARS = CLEAR_DEPTH | CLEAR_STENCIL | CLEAR_COLOR;

    private FrameBinding() { }

    /** 普通未命中沿原有更新顺序写缓存。缓存命中只重设本次依赖的一侧，不扫描驱动或吞掉游戏的错误。 */
    static void addSelector(ClassWriter writer) {
        MethodVisitor mv = writer.visitMethod(ACC_PRIVATE | ACC_STATIC | ACC_SYNTHETIC, SELECT, SELECT_DESC, null, null);
        mv.visitCode();
        Label single = new Label(), miss = new Label();
        // 该版本对 GL_FRAMEBUFFER 依次更新 READ、DRAW，getFrameBuffer 却只认识单边。
        // 同序交还 READ 给原方法，只对将要写入的 DRAW 保证一次真实绑定。
        mv.visitVarInsn(ILOAD, 1);
        mv.visitLdcInsn(FRAMEBUFFER);
        mv.visitJumpInsn(IF_ICMPNE, single);
        mv.visitVarInsn(ALOAD, 0);
        mv.visitLdcInsn(READ);
        mv.visitVarInsn(ILOAD, 2);
        mv.visitMethodInsn(INVOKEVIRTUAL, MANAGER, "_glBindFramebuffer", "(II)V", false);
        mv.visitLdcInsn(DRAW);
        mv.visitVarInsn(ISTORE, 1);
        mv.visitLabel(single);
        mv.visitFrame(F_SAME, 0, null, 0, null);
        mv.visitVarInsn(ALOAD, 0);
        mv.visitVarInsn(ILOAD, 1);
        mv.visitMethodInsn(INVOKEVIRTUAL, MANAGER, "getFrameBuffer", "(I)I", false);
        mv.visitVarInsn(ILOAD, 2);
        mv.visitJumpInsn(IF_ICMPNE, miss);
        mv.visitVarInsn(ILOAD, 1);
        mv.visitVarInsn(ILOAD, 2);
        mv.visitMethodInsn(INVOKESTATIC, API, "glBindFramebuffer", "(II)V", false);
        mv.visitInsn(RETURN);
        mv.visitLabel(miss);
        mv.visitFrame(F_SAME, 0, null, 0, null);
        mv.visitVarInsn(ALOAD, 0);
        mv.visitVarInsn(ILOAD, 1);
        mv.visitVarInsn(ILOAD, 2);
        mv.visitMethodInsn(INVOKEVIRTUAL, MANAGER, "_glBindFramebuffer", "(II)V", false);
        mv.visitInsn(RETURN);
        mv.visitMaxs(0, 0);
        mv.visitEnd();
    }

    static boolean attachment(int op, String owner, String name, String desc) {
        return op == INVOKEVIRTUAL && DSA.equals(owner) && "bindFrameBufferTextures".equals(name)
            && "(IIIIII)V".equals(desc);
    }

    static boolean blit(int op, String owner, String name, String desc) {
        return op == INVOKEVIRTUAL && DSA.equals(owner) && "blitFrameBuffers".equals(name)
            && "(IIIIIIIIIIII)V".equals(desc);
    }

    /**
     * 只对三条明确要求整张纹理清除的路径生效。缓存命中时游戏可以省去驱动写入，
     * 但先前绕开缓存的裁剪或写掩码会让清除静默失效。每次操作在 mip 循环外重申一次。
     * 不查询驱动，不碰渲染通道内的局部裁剪。单颜色目标只使用索引零，模板清除只读正面写掩码。
     */
    static void fullClear(MethodVisitor mv, int site) {
        mv.visitIntInsn(SIPUSH, SCISSOR_TEST);
        mv.visitMethodInsn(INVOKESTATIC, API, "glDisable", "(I)V", false);
        if (site == CLEAR_DEPTH) {
            mv.visitInsn(ICONST_1);
            mv.visitMethodInsn(INVOKESTATIC, API, "glDepthMask", "(Z)V", false);
        } else if (site == CLEAR_STENCIL) {
            mv.visitIntInsn(SIPUSH, FRONT);
            mv.visitInsn(ICONST_M1);
            mv.visitMethodInsn(INVOKESTATIC, API, "glStencilMaskSeparate", "(II)V", false);
        } else if (site == CLEAR_COLOR) {
            mv.visitInsn(ICONST_0);
            for (int channel = 0; channel < 4; channel++) mv.visitInsn(ICONST_1);
            mv.visitMethodInsn(INVOKESTATIC, API, "glColorMaski", "(IZZZZ)V", false);
        } else {
            throw new IllegalArgumentException("unexpected-clear-site");
        }
    }

    /** 绑定临时颜色附件之后再选择输出，避免把上一轮 GL_NONE 带进本次清除或改写外部对象。 */
    static void colorOutput(MethodVisitor mv) {
        mv.visitLdcInsn(COLOR0);
        mv.visitMethodInsn(INVOKESTATIC, API, "glDrawBuffer", "(I)V", false);
    }

    /** 仅替换已核对过的通道目标调用。复用栈上的管理器、目标类型与实际 FBO 编号。 */
    static void selectPassTarget(MethodVisitor mv) {
        mv.visitMethodInsn(INVOKESTATIC, ENCODER, SELECT, SELECT_DESC, false);
    }

    /** 此处原始方法已要求全通道颜色、深度可写并启用裁剪，下一条 glScissor 会给出准确区域。
     * 在通道入口一次性落实三项，不能在每个附件、子通道或绘制指令上覆盖后续管线的写入规则。
     * 模板掩码原本就直接写入驱动，保持原值。 */
    static void passStart(MethodVisitor mv) {
        mv.visitIntInsn(SIPUSH, SCISSOR_TEST);
        mv.visitMethodInsn(INVOKESTATIC, API, "glEnable", "(I)V", false);
        mv.visitInsn(ICONST_1);
        mv.visitMethodInsn(INVOKESTATIC, API, "glDepthMask", "(Z)V", false);
        for (int channel = 0; channel < 4; channel++) mv.visitInsn(ICONST_1);
        mv.visitMethodInsn(INVOKESTATIC, API, "glColorMask", "(ZZZZ)V", false);
    }

    /**
     * 该版本的 copyTextureToBuffer 已给出确切的 PBO 偏移、行长和对齐。
     * 行列跳过量与多字节交换若从别处继承，会偏离指定区间或改变深度值。
     * 只在这条显式传输命令的读附件就绪后设置，不改游戏画面、诊断探针或模组自身的像素读取。
     */
    static void textureRead(MethodVisitor mv) {
        // 已核摘要的方法在槽 10 保存 hasDepthAspect。深度读取不要求颜色附件。
        Label packed = new Label();
        mv.visitVarInsn(ILOAD, 10);
        mv.visitJumpInsn(IFNE, packed);
        mv.visitLdcInsn(COLOR0);
        mv.visitMethodInsn(INVOKESTATIC, API, "glReadBuffer", "(I)V", false);
        mv.visitLabel(packed);
        mv.visitFrame(F_SAME, 0, null, 0, null);
        zeroPack(mv, 0x0d03); // GL_PACK_SKIP_ROWS
        zeroPack(mv, 0x0d04); // GL_PACK_SKIP_PIXELS
        zeroPack(mv, 0x0d00); // GL_PACK_SWAP_BYTES
    }

    private static void zeroPack(MethodVisitor mv, int setting) {
        mv.visitIntInsn(SIPUSH, setting);
        mv.visitInsn(ICONST_0);
        mv.visitMethodInsn(INVOKESTATIC, API, "glPixelStorei", "(II)V", false);
    }

    private static void manager(MethodVisitor mv) {
        mv.visitVarInsn(ALOAD, 0);
        mv.visitFieldInsn(GETFIELD, ENCODER, "stateManager", "L" + MANAGER + ";");
    }

    /** 保持栈上原来的设备和参数。模拟 DSA 在首次附件修改前已依赖绑定，不能等它返回才修。 */
    static void select(MethodVisitor mv, int target, String field) {
        manager(mv);
        mv.visitLdcInsn(target);
        if (field == null) {
            mv.visitInsn(ICONST_0);
        } else {
            mv.visitVarInsn(ALOAD, 0);
            mv.visitFieldInsn(GETFIELD, ENCODER, field, "I");
        }
        mv.visitMethodInsn(INVOKESTATIC, ENCODER, SELECT, SELECT_DESC, false);
    }

    private static void snapshot(MethodVisitor mv, int target, int slot) {
        manager(mv);
        mv.visitLdcInsn(target);
        mv.visitMethodInsn(INVOKEVIRTUAL, MANAGER, "getFrameBuffer", "(I)I", false);
        mv.visitVarInsn(ISTORE, slot);
    }

    private static void restore(MethodVisitor mv, int target, int slot) {
        manager(mv);
        mv.visitLdcInsn(target);
        mv.visitVarInsn(ILOAD, slot);
        mv.visitMethodInsn(INVOKEVIRTUAL, MANAGER, "_glBindFramebuffer", "(II)V", false);
    }

    /** 只有此处是已知的单颜色源、普通双缓冲窗口。保留原版复制矩形、过滤、方向及 DSA 实现。
     * 使用 READ 直接装配源，避免 Emulated 为临时绑定 DRAW 反复切换。两种实现都共用这一份选择。 */
    static final class Copy {
        private final Label begin = new Label(), end = new Label(), failed = new Label();
        private boolean prepared;
        private static final int OLD_READ = 10, OLD_DRAW = 11, CAUSE = 12;

        void prepare(MethodVisitor mv) {
            if (prepared) throw new IllegalStateException("duplicate-window-source");
            prepared = true;
            // 原版最后一个参数 0 表示按 DSA 内部方式临时装配。明确借用 READ，结束时统一归还。
            mv.visitInsn(POP);
            mv.visitLdcInsn(READ);
            snapshot(mv, READ, OLD_READ);
            snapshot(mv, DRAW, OLD_DRAW);
            mv.visitTryCatchBlock(begin, end, failed, null);
            mv.visitLabel(begin);
            select(mv, READ, "drawFbo");
        }

        void route(MethodVisitor mv) {
            if (!prepared) throw new IllegalStateException("missing-window-source");
            mv.visitLdcInsn(COLOR0);
            mv.visitMethodInsn(INVOKESTATIC, API, "glReadBuffer", "(I)V", false);
            select(mv, DRAW, null);
            mv.visitIntInsn(SIPUSH, BACK);
            mv.visitMethodInsn(INVOKESTATIC, API, "glDrawBuffer", "(I)V", false);
        }

        void finish(MethodVisitor mv) {
            mv.visitLabel(end);
            restore(mv, DRAW, OLD_DRAW);
            restore(mv, READ, OLD_READ);
        }

        /** 异常边界只覆盖本次临时借用。诊断读回在正常归还之后，不能污染原始异常。 */
        void handler(MethodVisitor mv) {
            mv.visitLabel(failed);
            Object[] locals = {ENCODER, LONG, "com/mojang/renderpearl/api/textures/GpuTextureView",
                INTEGER, INTEGER, INTEGER, INTEGER, INTEGER, TOP, INTEGER, INTEGER};
            mv.visitFrame(F_FULL, locals.length, locals, 1, new Object[]{"java/lang/Throwable"});
            mv.visitVarInsn(ASTORE, CAUSE);
            restore(mv, DRAW, OLD_DRAW);
            restore(mv, READ, OLD_READ);
            mv.visitVarInsn(ALOAD, CAUSE);
            mv.visitInsn(ATHROW);
        }
    }
}
