package com.amcl.compat.mixin;

import dev.isxander.controlify.controllermanager.AbstractControllerManager;
import dev.isxander.controlify.controller.ControllerEntity;
import dev.isxander.controlify.utils.log.ControlifyLogger;
import java.util.List;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/** Controlify 3.5.3 的 close 只关驱动，仍会轮询刚关闭的设备。仅退休此次 SDL 管理器。 */
@Mixin(targets = "dev.isxander.controlify.controllermanager.SDLControllerManager", remap = false)
public abstract class ControlifySdlManagerMixin extends AbstractControllerManager {
    @Unique private boolean amcl$retired;

    protected ControlifySdlManagerMixin(ControlifyLogger logger) {
        super(logger);
    }

    /** 使用模组的单设备关闭逻辑撤销 UID、SDL ID、HID 索引和设备句柄。主 SDL 生命周期由游戏负责。 */
    @Override public void close() {
        amcl$retired = true;
        ControllerEntity selected = controlify.getCurrentController().orElse(null);
        if (selected != null && controllersByUid.get(selected.uid()) == selected) {
            controlify.setCurrentController(null, false);
        }
        for (String uid : List.copyOf(controllersByUid.keySet())) {
            closeController(uid);
        }
    }

    /** 模组的游戏回调仍会到达；已退休实例不再取 SDL 事件或因热插拔重新打开设备。 */
    @Inject(method = {"tick(Z)V", "discoverControllers()V"}, at = @At("HEAD"), cancellable = true)
    private void amcl$skipRetired(CallbackInfo callback) {
        if (amcl$retired) callback.cancel();
    }

    @Inject(method = "probeConnectedControllers()Z", at = @At("HEAD"), cancellable = true)
    private void amcl$noRetiredDevices(CallbackInfoReturnable<Boolean> callback) {
        if (amcl$retired) callback.setReturnValue(false);
    }
}
