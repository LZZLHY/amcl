package com.mojang.renderpearl.api.commands;

import com.mojang.renderpearl.api.pipeline.RenderPassLayout;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import java.util.List;
import java.util.function.Supplier;
import org.joml.Vector4fc;

/** 向真实通道方法只提供一个附件和非原点矩形。空清除值表示保留内容。 */
public record RenderPassDescriptor(List<Attachment> attachments, RenderPassLayout layout) {
    public record Attachment(GpuTextureView textureView, ClearValue clearValue) {
        public record ClearValue(Vector4fc color, float depth, byte stencil) { }
    }
    public Supplier<String> label() { return () -> "test"; }
    public RenderPass.RenderArea renderArea() { return new RenderPass.RenderArea(11, 13, 61, 37); }
}
