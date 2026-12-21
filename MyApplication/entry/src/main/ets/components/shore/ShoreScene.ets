import { image } from '@kit.ImageKit';
import native from 'libentry.so';
import { loadAccountTexture } from '../AccountTextureLoader';
import { normalizePreviewSkinPixels } from '../OfflineSkinPixels';
import { SceneWork, sceneWork, ShoreOpening } from './ShorePolicy';

/** 使用 API 12 的控制器生命周期。只把当前纹理的十进制 ID 交给独立渲染通道。 */
class ShoreController extends XComponentController {
  change: (id: string, w: number, h: number) => void = () => {};
  lost: (id: string) => void = () => {};

  onSurfaceCreated(id: string): void {
    const rect = this.getXComponentSurfaceRect();
    this.change(id, rect.surfaceWidth, rect.surfaceHeight);
  }

  onSurfaceChanged(id: string, rect: SurfaceRect): void {
    this.change(id, rect.surfaceWidth, rect.surfaceHeight);
  }

  onSurfaceDestroyed(id: string): void {
    this.lost(id);
  }
}

/** 透明的手势区只传递输入，不持有窗口，也不把每次拖动传成 ArkUI 状态或重排业务组件。 */
export class ShoreInput {
  change: () => void = () => {};
  stopForGame: () => void = () => {};
  posX: number = 0;
  posY: number = 0;
  gestureId: number = 0;
  yaw: number = 0;
  pitch: number = 0;
  startX: number = 0;
  startY: number = 0;
  zoom: number = 1;
  startZoom: number = 1;

  reset(): void {
    this.yaw = 0;
    this.pitch = 0;
    this.zoom = 1;
    this.change();
  }
}

@Component
export struct ShoreTouchLayer {
  input: ShoreInput = new ShoreInput();
  @Prop watch: boolean = false;
  @Prop still: boolean = false;
  private widthVp: number = 1;
  private heightVp: number = 1;

  private tap_(event: GestureEvent): void {
    if (this.still || event.fingerList.length < 1) return;
    this.input.posX = event.fingerList[0].localX / this.widthVp;
    this.input.posY = event.fingerList[0].localY / this.heightVp;
    ++this.input.gestureId;
    this.input.change();
  }

  build() {
    if (this.watch) {
      this.ViewGestures_()
    } else {
      // 普通首页只识别点水。若仍注册 Pan 再在回调中返回，系统页签已失去这一指的识别机会。
      Row().width('100%').height('100%').accessibilityLevel('no')
        .onSizeChange((_old: SizeOptions, next: SizeOptions) => {
          this.widthVp = Math.max(1, Number(next.width));
          this.heightVp = Math.max(1, Number(next.height));
        })
        .gesture(TapGesture().onAction((event: GestureEvent): void => { this.tap_(event); }))
    }
  }

  @Builder
  private ViewGestures_() {
    Row().width('100%').height('100%').accessibilityLevel('no')
    .onSizeChange((_old: SizeOptions, next: SizeOptions) => {
      this.widthVp = Math.max(1, Number(next.width));
      this.heightVp = Math.max(1, Number(next.height));
    })
    .gesture(GestureGroup(GestureMode.Exclusive,
      TapGesture({ count: 2 }).onAction((): void => { this.input.reset(); }),
      TapGesture().onAction((e: GestureEvent): void => { this.tap_(e); }),
      PanGesture({ distance: 6 }).onActionStart((): void => {
        this.input.startX = this.input.yaw;
        this.input.startY = this.input.pitch;
      }).onActionUpdate((e: GestureEvent): void => {
        if (!this.watch || this.still) return;
        this.input.yaw = Math.max(-0.74, Math.min(0.43, this.input.startX - e.offsetX / this.widthVp * 1.39));
        this.input.pitch = Math.max(-0.09, Math.min(0.27, this.input.startY + e.offsetY / this.heightVp * 0.71));
        this.input.change();
      }),
      PinchGesture().onActionStart((): void => { this.input.startZoom = this.input.zoom; })
        .onActionUpdate((e: GestureEvent): void => {
          if (!this.watch || this.still) return;
          this.input.zoom = Math.min(1.8, Math.max(0.86, this.input.startZoom * e.scale));
          this.input.change();
        })
    ))
  }
}

/**
 * 挂在导航下面的常驻壁纸，面板和标签不持有渲染实例。没有逐帧 JS 回调。
 * 仅首帧等待有上限的短时检查，之后只在视口、手势、外观或账号改变时发送快照。
 */
@Component
export struct ShoreScene {
  onUnavailable: (value: boolean) => void = () => {};
  onOpeningFrame: (ready: boolean) => void = () => {};
  @Prop @Watch('openingChanged') opening: ShoreOpening = ShoreOpening.Live;
  @Prop @Watch('inputsChanged') accountReady: boolean = true;
  @Prop @Watch('syncWork') blocked: boolean = false;
  @Prop @Watch('syncWork') releaseNow: boolean = false;
  // 独立游戏可与桌面启动器同时在前台，不能只依赖路由隐藏。只在生命周期边沿核对游戏锁。
  gameBusy: () => boolean = () => false;
  @StorageProp('desktopSessionRevision') @Watch('syncWork') private sessionRevision: number = 0;
  @StorageProp('desktopLaunchError') @Watch('syncWork') private launchError: string = '';
  private heldByGame: boolean = false;
  @Prop @Watch('send') compact: boolean = false;
  input: ShoreInput = new ShoreInput();
  @Prop @Watch('send') light: number = 0;
  @Prop @Watch('resetCamera') boat: boolean = false;
  @Prop @Watch('send') still: boolean = false;
  @Prop @Watch('send') willow: boolean = false;
  @Prop @Watch('send') baseOnly: boolean = false;
  @Prop @Watch('resetCamera') watch: boolean = false;
  @Prop @Watch('inputsChanged') skinUrl: string = '';
  @Prop @Watch('inputsChanged') slim: boolean = false;
  @StorageProp('appInForeground') @Watch('syncWork') private foreground: boolean = false;
  @StorageProp('amclHostPageVisible') @Watch('syncWork') private host: boolean = false;
  @StorageProp('amclHomeTabVisible') @Watch('syncWork') private home: boolean = false;
  @State private mounted: boolean = false;
  @State private painted: boolean = false;
  private alive: boolean = false;
  private controller: ShoreController = new ShoreController();
  private surface: string = '';
  private channel: number = 0;
  private epoch: number = 0;
  private skinEpoch: number = 0;
  private loading: boolean = false;
  private failed: boolean = false;
  private pendingSkin: boolean = true;
  private widthPx: number = 0;
  private heightPx: number = 0;
  private firstTimer: number = -1;
  // 角色与场景参数在提交首帧前一并准备，不能先让默认外观闪现。
  private preparingSkin: boolean = false;
  // 并行复用头像的原图请求。只持有本次开通道所需的 Promise，不另建皮肤缓存。
  private warmTexture: Promise<image.PixelMap | null> | undefined = undefined;
  private skinTimer: number = -1;
  private deferredSkin: boolean = false;

  aboutToAppear(): void {
    this.input.change = (): void => { this.send(); };
    this.input.stopForGame = (): void => {
      this.heldByGame = true;
      this.release();
    };
    this.alive = true;
    this.controller.change = (id: string, w: number, h: number): void => {
      if (!this.alive || !this.mounted || w <= 0 || h <= 0) return;
      // 同尺寸回调有时随系统合成重复到达，不能因此重启交互档或刷新静帧。
      if (this.surface === id && this.widthPx === Math.round(w) && this.heightPx === Math.round(h) &&
        (this.channel > 0 || this.loading)) return;
      if (this.surface !== id) {
        this.retire();
        this.surface = id;
      }
      this.widthPx = Math.round(w);
      this.heightPx = Math.round(h);
      if (this.channel > 0) this.send();
      else this.start();
    };
    this.controller.lost = (id: string): void => {
      if (id === this.surface) this.retire();
    };
    this.syncWork();
  }

  aboutToDisappear(): void {
    this.alive = false;
    this.input.change = () => {};
    this.input.stopForGame = () => {};
    this.controller.change = () => {};
    this.controller.lost = () => {};
    this.release();
  }

  private work(): SceneWork {
    return sceneWork(this.alive, this.foreground, this.host, this.home, this.blocked,
      this.releaseNow || this.heldByGame, this.opening);
  }

  /** 揭幕只唤醒已有通道。正式可见性仍由原宿主发布，不因退场再请求一次失败的皮肤。 */
  private openingChanged(): void {
    // 归位完成时 home 的可见性通知会接管，不发第二份相同快照。
    if (this.opening !== ShoreOpening.Revealing || !this.channel) return;
    if (this.preparingSkin) {
      if (this.skinTimer >= 0) clearTimeout(this.skinTimer);
      this.skinTimer = -1;
      this.deferredSkin = true;
    }
    if (!this.still || !this.painted) this.send();
  }

  private syncWork(): void {
    if (this.alive && !this.releaseNow && this.foreground && this.host && !this.blocked) {
      try { this.heldByGame = this.gameBusy(); }
      catch (_) { this.heldByGame = true; }
    }
    const state = this.work();
    if (state === SceneWork.Release) {
      this.release();
      return;
    }
    if (state === SceneWork.Sleep) {
      // 保持纹理、场景时间和最后一帧。没有后台轮询或因面板停留触发的销毁定时器。
      this.stopChecks();
      this.send();
      return;
    }
    this.failed = false;
    this.mounted = true;
    if (this.channel > 0) {
      if (this.pendingSkin && !this.preparingSkin) this.updateSkin();
      else this.send();
    } else if (this.surface) this.start();
  }

  /** 暂停和销毁都取消尚未执行的首帧检查，网络回包另由 skinEpoch 验证。 */
  private stopChecks(): void {
    if (this.firstTimer >= 0) clearTimeout(this.firstTimer);
    if (this.skinTimer >= 0) clearTimeout(this.skinTimer);
    this.firstTimer = -1;
    this.skinTimer = -1;
  }

  private retire(): void {
    ++this.epoch;
    ++this.skinEpoch;
    this.stopChecks();
    this.warmTexture = undefined;
    this.deferredSkin = false;
    if (this.alive && this.opening === ShoreOpening.Covered && this.painted) this.onOpeningFrame(false);
    if (this.channel) native.shoreClose(this.channel);
    this.channel = 0;
    this.loading = false;
    this.painted = false;
    this.surface = '';
    this.pendingSkin = true;
    this.input.gestureId = 0;
    this.preparingSkin = false;
  }

  private release(): void {
    this.retire();
    this.mounted = false;
    this.failed = false;
  }

  private fallback(): void {
    this.retire();
    this.mounted = false;
    this.failed = true;
    this.onUnavailable(true);
  }

  /** 本地账号确定后即可读缓存，与两份模型包并行。换账号时丢弃旧引用。 */
  private preloadTexture(): void {
    this.warmTexture = undefined;
    if (this.loading && this.accountReady && this.skinUrl && this.work() === SceneWork.Draw) {
      this.warmTexture = loadAccountTexture(this.skinUrl).catch((): image.PixelMap | null => null);
    }
  }

  private async start(): Promise<void> {
    if (this.loading || this.channel || !this.surface || this.failed || this.work() !== SceneWork.Draw) return;
    const epoch = ++this.epoch;
    this.loading = true;
    try {
      const context = this.getUIContext().getHostContext();
      if (!context) throw new Error('宿主暂不可用');
      this.preloadTexture();
      // 主包复用已上线花岸，较小的补充包只带木舟、远岸和灯笼。每条通道只读取一遍。
      const parts = await Promise.all<Uint8Array>([
        context.resourceManager.getRawFileContent('shore-v1.bin'),
        context.resourceManager.getRawFileContent('shore-lake-v1.bin')
      ]);
      if (epoch !== this.epoch || this.work() !== SceneWork.Draw) return;
      // 原生关闭返回只表示请求已接收。旧线程交还同一 surface 之前，用原资源有限等待，不在 UI 上 join。
      for (let attempt = 0; attempt < 8; attempt++) {
        if (epoch !== this.epoch || this.work() !== SceneWork.Draw) return;
        const opened = native.shoreOpen(this.surface, parts[0], this.widthPx, this.heightPx, Number(this.compact), parts[1]);
        if (opened > 0) { this.channel = opened; break; }
        if (opened !== -2) break;
        await new Promise<void>((done: () => void): void => { setTimeout(done, 50); });
      }
      if (epoch !== this.epoch || this.work() !== SceneWork.Draw) return;
      if (!this.channel) { this.fallback(); return; }
      this.updateSkin();
    } catch (_) {
      if (epoch === this.epoch) this.fallback();
    } finally {
      if (epoch === this.epoch) {
        this.loading = false;
        this.warmTexture = undefined;
      }
    }
  }

  private checkFirst(epoch: number, attempts: number): void {
    if (this.epoch !== epoch || !this.channel || this.work() !== SceneWork.Draw ||
      !this.accountReady || (this.preparingSkin && !this.deferredSkin)) return;
    const status = native.shoreStatus(this.channel);
    if (status === 1 || status === 2) {
      this.painted = true;
      this.onUnavailable(false);
      // 仅有湖景不能冒充当前玩家已绘制。慢网降级由开屏自己的前台时间预算决定。
      if (this.opening === ShoreOpening.Covered) {
        this.onOpeningFrame(status === 1 && !this.pendingSkin && !this.preparingSkin);
      }
      return;
    }
    if (status < 0 || attempts >= 46) { this.fallback(); return; }
    this.firstTimer = setTimeout((): void => {
      this.firstTimer = -1;
      this.checkFirst(epoch, attempts + 1);
    }, attempts < 20 ? 32 : 115);
  }

  private inputsChanged(): void {
    ++this.skinEpoch;
    this.stopChecks();
    this.deferredSkin = false;
    const hadSkin = !this.pendingSkin;
    this.pendingSkin = true;
    if (!this.channel) {
      this.preloadTexture();
      return;
    }
    // 先停下旧身份的绘制，再清空通道。首次回读账号时通道尚未画过，无需清空。
    if (this.painted || this.preparingSkin || hadSkin) {
      // 正在显示的纹理属于上一位玩家。先遮住旧帧，再等新身份的绘制回执，包括静止模式。
      if (this.painted && this.opening === ShoreOpening.Covered) this.onOpeningFrame(false);
      this.painted = false;
      this.preparingSkin = true;
      this.send();
      if (this.channel > 0) native.shoreSkin(this.channel, new Uint8Array(0), 0, 0);
    }
    this.preparingSkin = false;
    this.updateSkin();
  }

  private async updateSkin(): Promise<void> {
    if (!this.channel || !this.accountReady || this.work() !== SceneWork.Draw) return;
    const id = ++this.skinEpoch;
    this.preparingSkin = true;
    this.pendingSkin = false;
    const src = this.skinUrl;
    let accepted = !src;
    try {
      if (!src) return;
      // 只在拿不到首张原图时先提交一次无人物的湖景，不能把网络超时转嫁给开场。
      if (!this.painted && this.opening === ShoreOpening.Covered) {
        this.skinTimer = setTimeout((): void => {
          this.skinTimer = -1;
          if (id !== this.skinEpoch || !this.preparingSkin || this.work() !== SceneWork.Draw) return;
          this.deferredSkin = true;
          this.send();
        }, 240);
      }
      const pm: image.PixelMap | null = await (this.warmTexture ?? loadAccountTexture(src));
      if (!pm || id !== this.skinEpoch) return;
      const info = await pm.getImageInfo();
      const w = info.size.width;
      const h = info.size.height;
      if (id !== this.skinEpoch || w < 64 || w > 1024 || w % 64 !== 0 ||
        (w !== h && !(w === 64 && h === 32)) || info.pixelFormat !== image.PixelMapFormat.RGBA_8888) return;
      // 原图归账号缓存所有，只借用一次。预览快照受大小和身份双重约束。
      const buffer = new ArrayBuffer(w * h * 4);
      await pm.readPixelsToBuffer(buffer);
      if (id !== this.skinEpoch || src !== this.skinUrl || !this.channel) return;
      if (this.work() !== SceneWork.Draw) { this.pendingSkin = true; return; }
      const copy = normalizePreviewSkinPixels(new Uint8Array(buffer), w, h);
      // 透明眼镜等饰品在原生渲染时合成。只传递像素格式标志，不重复遍历高清纹理。
      accepted = native.shoreSkin(this.channel, copy.pixels, copy.width, Number(this.slim && h === w),
        Number(info.alphaType === image.AlphaType.PREMUL)) === 1;
    } catch (_) {
      // 纹理读取失败不覆写账号，不在这里请求其他来源。
    } finally {
      if (id === this.skinEpoch && this.channel) {
        if (this.skinTimer >= 0) clearTimeout(this.skinTimer);
        this.skinTimer = -1;
        this.preparingSkin = false;
        this.deferredSkin = false;
        // 当前账号声明了皮肤但纹理尚不可读时，保留岸景，不用其他角色冒充。下次返回时重新尝试。
        this.pendingSkin = !accepted;
        this.send();
      }
    }
  }

  private send(): void {
    if (!this.channel) return;
    // 驱动在首帧后丢失表面时，停止使用失效的通道，在下次恢复时重建。
    if (this.painted && native.shoreStatus(this.channel) < 0) { this.fallback(); return; }
    const covered = this.opening === ShoreOpening.Covered;
    if (covered && this.painted) {
      // 揭幕前旋转、换肤、恢复前台都必须重新等当前快照，不能拿旧窗口的成功信号交接。
      this.painted = false;
      this.onOpeningFrame(false);
    }
    const draw = this.work() === SceneWork.Draw && this.accountReady && (!this.preparingSkin || this.deferredSkin);
    // 复用静态模式的单帧休眠。揭幕后仍尊重玩家原来的暂停和减弱动态设置。
    const flags = Number(draw) + Number(this.compact) * 2 +
      Number(this.watch) * 4 + Number(this.still || covered) * 8 + Number(this.willow) * 16 + Number(this.baseOnly) * 32 +
      Number((this.pendingSkin || this.preparingSkin) && this.skinUrl.length > 0) * 64 + Number(this.boat) * 128;
    native.shoreUpdate(this.channel, this.widthPx, this.heightPx, flags, this.light, this.input.yaw,
      this.input.pitch, this.input.zoom, this.input.gestureId, this.input.posX, this.input.posY);
    if (draw && !this.painted && this.firstTimer < 0) this.checkFirst(this.epoch, 0);
  }

  private resetCamera(): void {
    this.input.reset();
  }

  build() {
    Stack() {
      // 冷启和游戏归来只显示对应时段的底色。场景真实首帧可用后才交接，绝不套用晴日示例皮肤。
      if (!this.painted) {
        Row().width('100%').height('100%').linearGradient({ angle: 180,
          colors: this.light === 3 ? [['#091333', 0], ['#132D51', 1]] :
            this.light === 1 ? [['#EC9579', 0], ['#724453', 1]] :
            this.light === 2 ? [['#ADCDE1', 0], ['#516C83', 1]] : [['#63C6E1', 0], ['#12536B', 1]] })
      }
      if (this.mounted) {
        XComponent({ type: XComponentType.TEXTURE, controller: this.controller })
          .width('100%').height('100%').id('shore-surface')
          .opacity(this.painted ? 1 : 0).hitTestBehavior(HitTestMode.None)
      }
    }.width('100%').height('100%').clip(true).hitTestBehavior(HitTestMode.None)
  }
}
