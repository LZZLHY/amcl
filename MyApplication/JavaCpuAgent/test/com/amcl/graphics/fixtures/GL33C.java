package org.lwjgl.opengl;

import java.nio.ByteBuffer;

/** 测试专用 GL 边界。源与当前目标的帧标记独立，非默认 pack 和异常读取必须保留原状态。 */
public final class GL33C {
    public static boolean clipped, pack, failRead, failReached;
    public static int reads, disables, queries, frame, readFbo=11;
    public static final int[] back = new int[5];
    public static void glViewport(int x, int y, int width, int height) { }
    // 创建通道时，颜色与深度的真实写入条件必须和游戏的矩形同时成立。
    public static boolean area, passClear;
    public static int passTarget;
    public static void glEnable(int flag) {
        if (flag != 0x0c11) throw new AssertionError("enable");
        clipped = true;
    }
    public static void glScissor(int x, int y, int width, int height) {
        area = x == 11 && y == 13 && width == 61 && height == 37;
    }
    public static void glColorMask(boolean r, boolean g, boolean b, boolean a) { colorWritable = r && g && b && a; }
    public static void glStencilMask(int mask) { stencilWritable = mask == -1; }
    public static void glDrawBuffers(int selector) { glDrawBuffer(selector); }
    public static void glDrawBuffers(int[] selectors) {
        passTarget = drawFbo;
        if (selectors.length > 1 || selectors.length == 1 && selectors[0] != 0x8ce0)
            throw new AssertionError("draw targets");
    }
    public static boolean glIsEnabled(int what) { ++queries; return clipped; }
    public static void glDisable(int what) {
        if (what != 0xc11) throw new AssertionError();
        clipped=false; ++disables;
    }
    public static int glGetInteger(int what) {
        ++queries;
        switch (what) {
            case 0x88ed: return pack ? 4 : 0;
            case 0x0d02: case 0x0d03: case 0x0d04: return 0;
            case 0x8caa: return readFbo;
            case 0x0c02: return readFbo==0 ? 0x405 : 0x8ce0;
            default: throw new AssertionError();
        }
    }
    public static void glBindFramebuffer(int target, int fbo) {
        if (target==0x8ca8) readFbo=fbo;
        else if (target==0x8ca9) drawFbo=fbo;
        else throw new AssertionError("unexpected bind " + target);
    }
    // 真实状态独立于游戏缓存。为临时 FBO 和默认窗口分别保存读、写选择，97 为外部所有者。
    public static int drawFbo, damage, lastClear, color;
    public static boolean readColor=true, drawBack=true, failBlit;
    public static void glReadBuffer(int selector) {
        if ((readFbo!=7 && readFbo!=17) || selector!=0x8ce0) throw new AssertionError("wrong read target");
        if (readFbo==17) ++transferSelections;
        readColor=true;
    }
    public static void glDrawBuffer(int selector) {
        if (drawFbo==97) ++damage;
        if (drawFbo==7) colorSelected = selector == 0x8ce0;
        if (drawFbo==0 && (selector==0 || selector==0x405)) drawBack=selector==0x405;
        if (drawFbo!=0 && selector==0x405) throw new AssertionError("BACK on user FBO");
    }
    public static void glClearDepth(double depth) { }
    public static void glClearStencil(int stencil) { }
    // 独立记录驱动写入是否完整。清除结束后的补写不能改变当时的结果。
    public static boolean colorSelected=true, colorWritable=true, depthWritable=true, stencilWritable=true;
    public static int fullClears, clearCalls, colorMasks, depthMasks, stencilMasks;
    public static void glClearColor(float r, float g, float b, float a) {
        if (r!=.25f || g!=.5f || b!=.75f || a!=1f) throw new AssertionError("clear value");
    }
    public static void glColorMaski(int index,boolean r,boolean g,boolean b,boolean a) {
        if (index!=0) throw new AssertionError("unrelated mask");
        colorWritable=r && g && b && a;
        ++colorMasks;
    }
    public static void glDepthMask(boolean enabled) { depthWritable=enabled; ++depthMasks; }
    public static void glStencilMaskSeparate(int face,int mask) {
        if (face!=0x0404) throw new AssertionError("back stencil mask modified");
        stencilWritable=mask==-1;
        ++stencilMasks;
    }
    public static void glClear(int mask) {
        lastClear=drawFbo;
        ++clearCalls;
        boolean writable;
        switch (mask) {
            case 0x4000: writable=colorSelected && colorWritable && color==123; break;
            case 0x0100: writable=depthWritable; break;
            case 0x0400: writable=stencilWritable; break;
            default: throw new AssertionError("unexpected clear");
        }
        if (drawFbo==7 && !clipped && writable) ++fullClears;
        if (drawFbo==7 && clipped && area && writable) passClear=true;
    }
    // 真正的 copyTextureToBuffer 只在解绑 PBO 后检查一次错误，其他路径不得吞掉 GL 错误。
    private static int pbo, skipRows, skipPixels, swapBytes, rowLength, alignment, readAttachment;
    public static int transferSelections;
    public static boolean transferred, errorCheck;
    public static void seedTransfer() {
        readColor = transferred = errorCheck = false;
        pbo = transferSelections = alignment = rowLength = readAttachment = 0;
        skipRows = swapBytes = 1;
        skipPixels = 2;
    }
    public static void glPixelStorei(int key,int v) {
        switch (key) {
            case 0x0d00: swapBytes = v; break;
            case 0x0d02: rowLength = v; break;
            case 0x0d03: skipRows = v; break;
            case 0x0d04: skipPixels = v; break;
            case 0x0d05: alignment = v; break;
            default: throw new AssertionError("unexpected pack state");
        }
    }
    public static void glBindBuffer(int target,int id) {
        if (target!=0x88eb || id!=0 && id!=23) throw new AssertionError("unexpected PBO");
        errorCheck = pbo==23 && id==0;
        pbo=id;
    }
    public static void glReadPixels(int x,int y,int w,int h,int format,int type,long offset) {
        boolean color = format==0x1908 && type==0x1401 && readAttachment==0x8ce0 && readColor;
        boolean depth = format==0x1902 && type==0x1406 && readAttachment==0x8d00 && swapBytes==0;
        transferred = pbo==23 && readFbo==17 && x==3 && y==5 && w==7 && h==5 && offset==28
                && alignment==4 && rowLength==w && skipRows==0 && skipPixels==0 && (color || depth);
    }
    public static int glGetError() {
        if (!errorCheck) throw new AssertionError("error consumed");
        errorCheck=false;
        return 0;
    }
    public static void attach(int f,int attachment,int id) {
        if (f==97) ++damage;
        if (f==17 && id==123) readAttachment = attachment;
        if (f==7 && attachment==0x8ce0) color=id;
    }
    public static void glFramebufferTexture2D(int target,int point,int kind,int id,int mip) {
        attach(target==0x8ca8 ? readFbo : drawFbo,point,id);
    }
    public static void glBlitFramebuffer(int x,int y,int w,int h,int dx,int dy,int r,int bottom,int mask,int filter) {
        copy(readFbo,drawFbo,x,y,w,h,dx,dy,r,bottom,mask,filter);
    }
    public static void copy(int a,int b,int x,int y,int w,int h,int dx,int dy,int r,int bottom,int mask,int filter) {
        if (failBlit) throw new IllegalStateException("injected blit");
        if (x!=0 || y!=0 || w!=160 || h!=92 || dx!=0 || dy!=4 || r!=w || bottom!=96 || mask!=0x4000 || filter!=0x2600)
            throw new AssertionError("copy rectangle");
        if (b==97) ++damage;
        if (!clipped && readColor && drawBack && color==123 && a==7 && b==0) back[frame%5] = frame;
    }
    public static void glReadPixels(int x,int y,int w,int h,int format,int type,ByteBuffer data) {
        ++reads;
        if (pack || x!=79 || y!=(readFbo==7 ? 45 : 49) || w!=2 || h!=2 || format!=0x1908 || type!=0x1401)
            throw new AssertionError("invalid sample");
        if (failRead) {failReached=true; throw new IllegalArgumentException("injected read error");}
        // 单独模拟窗口像素停在前一帧；不能依赖交换结果或相同的初值来判断源是否推进。
        int sampled = readFbo == 7 ? frame : (frame == 7 ? 6 : back[frame%5]);
        for (int i=0;i<16;i++) data.put(i,(byte)sampled);
    }
}
