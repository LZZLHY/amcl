package com.amcl.compat.vulkan264;

import java.io.IOException;
import java.io.InputStream;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.HexFormat;
import java.util.List;
import java.util.Set;
import org.objectweb.asm.tree.ClassNode;
import org.spongepowered.asm.mixin.extensibility.IMixinConfigPlugin;
import org.spongepowered.asm.mixin.extensibility.IMixinInfo;

/** 只为已审计的游戏字节码与启动时冻结的 SDL/Vulkan 路线注册恢复钩子。 */
public final class RecoveryPlugin implements IMixinConfigPlugin {
    private boolean enabled;

    @Override public void onLoad(String mixinPackage) {
        if (!"minecraft-vulkan".equals(System.getProperty("amcl.graphics.profile"))
                || !"1".equals(System.getProperty("amcl.sdl3"))) return;
        enabled = matches("net/minecraft/client/Minecraft", "1af2beb72b3c8df3d28336eec16d325cf7ee524c0d8da82f491d84eec5cd68ce")
                && matches("com/mojang/renderpearl/backend/vulkan/VulkanDevice", "0172e56f1a7c6bb9773ff8d83511278eec755676ab44083bca931677adea4db4")
                && matches("com/mojang/renderpearl/backend/vulkan/VulkanGpuSurface", "d603e80d8f2601f391c49fa551331cb6682985e533fc79e9c33540bff3ae0222")
                && matches("com/mojang/renderpearl/frontend/FrontendGpuSurface", "7ff2d470be8ba5bacd65126abb9bfbb0f9449f1e0c14a71b7cc2e7fa777a816e");
        System.out.println("[AMCL-VK-RECOVERY] class-profile=" + (enabled ? "snapshot1" : "unmatched"));
    }

    private static boolean matches(String name, String expected) {
        // Loader 与探针共用的原始游戏资源，读取资源不会提前加载目标类。
        try (InputStream stream = RecoveryPlugin.class.getClassLoader().getResourceAsStream(name + ".class")) {
            return stream != null && expected.equals(HexFormat.of().formatHex(
                    MessageDigest.getInstance("SHA-256").digest(stream.readAllBytes())));
        } catch (IOException | NoSuchAlgorithmException e) {
            return false;
        }
    }

    @Override public List<String> getMixins() {
        return enabled ? List.of("RecoveryDeviceMixin", "RecoverySurfaceMixin", "FrontendSurfaceAccessor", "MinecraftFrameMixin") : List.of();
    }
    @Override public boolean shouldApplyMixin(String target, String mixin) { return enabled; }
    @Override public String getRefMapperConfig() { return null; }
    @Override public void acceptTargets(Set<String> mine, Set<String> others) {}
    @Override public void preApply(String name, ClassNode node, String mixin, IMixinInfo info) {}
    @Override public void postApply(String name, ClassNode node, String mixin, IMixinInfo info) {}
}