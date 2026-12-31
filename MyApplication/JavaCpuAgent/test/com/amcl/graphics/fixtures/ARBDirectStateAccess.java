package org.lwjgl.opengl;
/** 命名操作以参数指定对象，后续绑定式操作仍依赖真实读写面。 */
public final class ARBDirectStateAccess {
    public static void glNamedFramebufferTexture(int f, int attachment, int name, int mip) {
        GL33C.attach(f, attachment, name);
    }
    public static void glBlitNamedFramebuffer(int a,int b,int x,int y,int w,int h,int dx,int dy,int r,int bottom,int mask,int filter) {
        GL33C.copy(a,b,x,y,w,h,dx,dy,r,bottom,mask,filter);
    }
}
