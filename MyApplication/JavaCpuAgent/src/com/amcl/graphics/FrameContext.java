package com.amcl.graphics;

import org.objectweb.asm.ClassVisitor;
import org.objectweb.asm.ClassWriter;
import org.objectweb.asm.Label;
import org.objectweb.asm.MethodVisitor;
import org.objectweb.asm.Opcodes;

/**
 * 26.4.1 的设备把上下文缓存在静态字段，而 SDL 在换面失败时可能已经解绑了当前线程。
 * 只在游戏自身的 ensureCurrent 边界核对 SDL 线程快照。正常命中不查 EGL、不重绑、不分配。
 * 使用另一个类的原有方法和字段，以便状态类被模组改动而未命中时也能独立验证。
 */
final class FrameContext extends ClassVisitor implements Opcodes {
    private static final String DEVICE = FrameBinding.GL + "GlDevice";
    private static final String STATE = FrameBinding.GL + "GlGlobalState";
    private static final String SDL = "org/lwjgl/sdl/SDLVideo";
    private static final String LOST = "com/mojang/renderpearl/api/device/GpuDeviceLossException";
    private int tests, misses, bindings, exits;

    FrameContext(ClassWriter writer) { super(ASM9, writer); }
    boolean complete() { return tests == 1 && misses == 1 && bindings == 1 && exits == 2; }

    @Override public MethodVisitor visitMethod(int flags, String name, String desc, String sig, String[] exceptions) {
        MethodVisitor next = super.visitMethod(flags, name, desc, sig, exceptions);
        if (!"ensureCurrent".equals(name) || !"()V".equals(desc)) return next;
        return new MethodVisitor(ASM9, next) {
            private Label miss;
            private void expected(String field) {
                mv.visitVarInsn(ALOAD, 0);
                mv.visitFieldInsn(GETFIELD, DEVICE, field, "J");
            }
            private void compareThread() {
                mv.visitMethodInsn(INVOKESTATIC, SDL, "SDL_GL_GetCurrentContext", "()J", false);
                expected("glContext");
                mv.visitInsn(LCMP);
            }
            @Override public void visitMethodInsn(int op, String owner, String method, String descriptor, boolean iface) {
                if (op == INVOKESTATIC && STATE.equals(owner) && "isContextCurrent".equals(method)
                        && "(J)Z".equals(descriptor)) tests++;
                if (op == INVOKEVIRTUAL && DEVICE.equals(owner) && "makeCurrent".equals(method)
                        && "(J)V".equals(descriptor)) bindings++;
                super.visitMethodInsn(op, owner, method, descriptor, iface);
            }
            @Override public void visitJumpInsn(int op, Label target) {
                if (op == IFEQ && tests == 1 && exits == 0) { miss = target; misses++; }
                super.visitJumpInsn(op, target);
            }
            @Override public void visitInsn(int op) {
                if (op == RETURN && ++exits == 1 && miss != null) {
                    // 首次返回只有 Java 缓存命中。实际解绑、线程切换走现有 initialWindowHandle 停放路径。
                    compareThread();
                    mv.visitJumpInsn(IFNE, miss);
                } else if (op == RETURN && exits == 2) {
                    // 原方法第二个返回会忽略绑定失败。正常停放必须已经恢复本线程上下文。
                    Label done = new Label(), fail = new Label();
                    compareThread();
                    mv.visitJumpInsn(IFEQ, done);
                    // 仅当另一加载路径仍保留“初始窗口已绑定”的旧缓存时，直接补上被跳过的 SDL 请求。
                    // 已注入的状态类会清空失败缓存，此时禁止重复执行同一次失败的驱动调用。
                    expected("glContext");
                    mv.visitMethodInsn(INVOKESTATIC, STATE, "isContextCurrent", "(J)Z", false);
                    mv.visitJumpInsn(IFEQ, fail);
                    expected("initialWindowHandle");
                    mv.visitMethodInsn(INVOKESTATIC, STATE, "isWindowCurrent", "(J)Z", false);
                    mv.visitJumpInsn(IFEQ, fail);
                    expected("initialWindowHandle");
                    expected("glContext");
                    mv.visitMethodInsn(INVOKESTATIC, SDL, "SDL_GL_MakeCurrent", "(JJ)Z", false);
                    mv.visitJumpInsn(IFEQ, fail);
                    compareThread();
                    mv.visitJumpInsn(IFEQ, done);
                    // 设备自己的初始目标也不能恢复时，按游戏既有设备丢失语义展开调用栈。
                    // 不在半个 pass 中假装清除成功，也不允许在空上下文中继续修改附件。
                    mv.visitLabel(fail);
                    mv.visitFrame(F_SAME, 0, null, 0, null);
                    mv.visitTypeInsn(NEW, LOST);
                    mv.visitInsn(DUP);
                    mv.visitLdcInsn("AMCL: SDL GL context unavailable after restoring the device window");
                    mv.visitMethodInsn(INVOKESPECIAL, LOST, "<init>", "(Ljava/lang/String;)V", false);
                    mv.visitInsn(ATHROW);
                    mv.visitLabel(done);
                    mv.visitFrame(F_SAME, 0, null, 0, null);
                }
                super.visitInsn(op);
            }
        };
    }
}
