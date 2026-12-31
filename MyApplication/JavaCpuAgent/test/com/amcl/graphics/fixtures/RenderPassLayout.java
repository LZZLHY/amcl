package com.mojang.renderpearl.api.pipeline;

import it.unimi.dsi.fastutil.bytes.ByteList;

/** 一个子通道，附件零按试验选择为颜色或深度。 */
public record RenderPassLayout(boolean color) {
    public Subpass subpass(int index) {
        if (index != 0) throw new AssertionError("unexpected pass");
        return new Subpass(color);
    }
    public record Subpass(boolean color) {
        public ByteList colorAttachments() {
            return new ByteList() {
                public int size() { return color ? 1 : 0; }
                public byte getByte(int index) {
                    if (!color || index != 0) throw new AssertionError("unexpected color");
                    return 0;
                }
            };
        }
        public int depthStencilAttachment() { return color ? -1 : 0; }
    }
}
