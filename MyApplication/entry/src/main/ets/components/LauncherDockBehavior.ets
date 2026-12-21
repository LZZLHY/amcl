import { window, uiObserver } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { HdsAnimationMode, HdsTabsController } from '@kit.UIDesignKit';
import { ImmersiveLightPreferences } from 'commons';

/** 每个启动器窗口独占一份。只记录本次收起原因，滚动和空闲共用同一条原生显隐路径。 */
enum CollapseReason { None, Browse, Idle }

export class LauncherDockBehavior {
  private tabs: HdsTabsController;
  private win: window.Window | null;
  private publish: (collapsed: boolean) => void;
  private reason: CollapseReason = CollapseReason.None;
  private active: boolean = false;
  private page: number = -1;
  private landscape: boolean = false;
  private browse: boolean = false;
  private seconds: number = 0;
  private covered: boolean = false;
  private dialogs: number = 0;
  private keyboard: boolean = false;
  private touching: boolean = false;
  private scrolling: Set<number> = new Set<number>();
  private observing: boolean = false;
  private idleCallback?: () => void;
  private fallback: number = -1;
  private revealTimer: number = -1;
  private revealRevision: number = 0;
  private reduced: boolean;

  constructor(tabs: HdsTabsController, win: window.Window | null, publish: (collapsed: boolean) => void,
    reduced: boolean = false) {
    this.tabs = tabs;
    this.win = win;
    this.publish = publish;
    this.reduced = reduced;
  }

  /** 只在生命周期、页签、方向和已确认偏好发生变化时同步，下载进度刷新不重置计时。 */
  sync(prefs: ImmersiveLightPreferences, page: number, landscape: boolean, active: boolean, covered: boolean): void {
    const changedPage = page !== this.page || landscape !== this.landscape;
    const browse = prefs.collapseOnScroll && landscape && (page === 1 || page === 2);
    const seconds = prefs.autoHide ? prefs.autoHideSeconds : 0;
    if (!changedPage && active === this.active && covered === this.covered &&
      browse === this.browse && seconds === this.seconds) return;
    this.active = active;
    this.page = page;
    this.landscape = landscape;
    this.covered = covered;
    this.browse = browse;
    this.seconds = seconds;
    // 切页、转屏或撤销当前收起来源时立即归还导航。观景仍由宿主独占，不显示展开箭头。
    if (changedPage || !active || (this.reason === CollapseReason.Browse && !browse) ||
      (this.reason === CollapseReason.Idle && !seconds)) this.show_();
    if (changedPage || !active || covered) this.touching = false;
    if (changedPage) this.scrolling.clear();
    this.refresh_();
  }

  /** 下载和设置都能收起底栏，切换时不能让上一个页签的迟到滚动收走新页导航。 */
  browsed(sourcePage: number): void {
    if (sourcePage === this.page && this.browse && this.active && !this.covered && !this.dialogs && !this.keyboard) {
      this.hide_(CollapseReason.Browse);
    }
  }

  /** 弹窗可能在上一个完全退场前出现，最后一个真正退场后才重新计时。 */
  dialog(open: boolean): void {
    this.dialogs = Math.max(0, this.dialogs + (open ? 1 : -1));
    this.refresh_();
  }

  expand(): void {
    // 搜索框仍有焦点时也允许主动展开。输入只暂停自动隐藏，真正的模态层由系统隔离点击。
    if (!this.active || this.dialogs > 0 || this.reason === CollapseReason.None) return;
    this.show_();
    this.refresh_();
  }

  /** 只操作原生页签栏。隐藏失败仍保留常驻导航，展开失败则保留可重试的按钮。 */
  private hide_(reason: CollapseReason): void {
    if (this.reason !== CollapseReason.None || !deviceInfo.apiAvailable('6.1.0')) return;
    try { this.tabs.applyHideAnimation(HdsAnimationMode.SCROLL_ANIMATION); }
    catch (_) { return; }
    this.reason = reason;
    this.refresh_();
    // HDS 没有整栏隐藏完成回调。按平板连续采帧留足原生收缩时间，期间不挂载箭头或热区。
    // 新页面、后台和宿主销毁均能撤销这个交接，不在页面不可用后补播旧动画。
    if (this.reduced) { this.publish(true); return; }
    const revision = ++this.revealRevision;
    this.revealTimer = setTimeout((): void => {
      if (this.revealRevision !== revision || !this.active || this.reason === CollapseReason.None) return;
      this.revealTimer = -1;
      this.publish(true);
    }, 360);
  }

  private cancelReveal_(): void {
    ++this.revealRevision;
    if (this.revealTimer >= 0) clearTimeout(this.revealTimer);
    this.revealTimer = -1;
  }

  private show_(): void {
    if (this.reason === CollapseReason.None || !deviceInfo.apiAvailable('6.1.0')) return;
    // 显隐必须配对。MatePad 上滚动隐藏后混用点击展开会遗留垂直位移，胶囊压住手势条。
    try { this.tabs.applyShowAnimation(HdsAnimationMode.SCROLL_ANIMATION); }
    catch (_) { return; }
    this.cancelReveal_();
    this.reason = CollapseReason.None;
    this.publish(false);
  }

  /** ArkUI 的 Up 可包含本次抬起的触点。排除变化点再判断余下手指，兼容空触点通知。 */
  touch(event: TouchEvent): void {
    if (!this.observing || event.type === TouchType.Move) return;
    let down = event.type === TouchType.Down;
    if (event.type === TouchType.Up) {
      down = event.changedTouches.length === 0 ? event.touches.length > 1 :
        event.touches.some((point: TouchObject): boolean =>
          !event.changedTouches.some((released: TouchObject): boolean => released.id === point.id));
    }
    if (this.touching === down) return;
    this.touching = down;
    this.arm_();
  }

  /** 注册失败时才需要页面自己补实体键盘活动，正常情况由窗口负责。 */
  key(): void { if (this.fallback >= 0) this.arm_(); }

  private keyboardChanged_ = (event: window.AvoidAreaOptions): void => {
    if (!this.observing || event.type !== window.AvoidAreaType.TYPE_KEYBOARD) return;
    this.keyboard = event.area.bottomRect.height > 0;
    this.arm_();
  };

  // 列表惯性结束及滚轮操作也给足阅读时间。只响应起止边沿，不在滚动帧中反复注册监听。
  private scrollChanged_ = (event: uiObserver.ScrollEventInfo): void => {
    if (!this.observing) return;
    if (event.scrollEvent === uiObserver.ScrollEventType.SCROLL_START) this.scrolling.add(event.uniqueId);
    else this.scrolling.delete(event.uniqueId);
    this.arm_();
  };

  /** 监听只属于这个窗口。系统接口不统计输入法按键，因此键盘可见期间不判空闲。 */
  private refresh_(): void {
    const observe = this.active && !this.covered && !this.dialogs && this.seconds > 0 && this.reason === CollapseReason.None;
    const win = this.win;
    if (observe !== this.observing) {
      this.observing = observe;
      this.touching = false;
      this.keyboard = false;
      this.scrolling.clear();
      if (win && observe) {
        try {
          win.on('avoidAreaChange', this.keyboardChanged_);
          this.keyboard = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_KEYBOARD).bottomRect.height > 0;
        } catch (_) { /* 窗口尚未完成布局时由后续事件补齐。 */ }
        try { win.getUIContext().getUIObserver().on('scrollEvent', this.scrollChanged_); } catch (_) {}
      } else if (win) {
        try { win.off('avoidAreaChange', this.keyboardChanged_); } catch (_) {}
        try { win.getUIContext().getUIObserver().off('scrollEvent', this.scrollChanged_); } catch (_) {}
      }
    }
    this.arm_();
  }

  /** 一次只挂一个超时来源。窗口在切页或解绑前已排队的通知，不能收起后来展开的底栏。 */
  private arm_(): void {
    const old = this.idleCallback;
    this.idleCallback = undefined;
    if (this.fallback >= 0) {
      clearTimeout(this.fallback);
      this.fallback = -1;
    } else if (old && this.win) {
      try { this.win.off('noInteractionDetected', old); } catch (_) {}
    }
    if (!this.observing || this.touching || this.keyboard || this.scrolling.size > 0) return;
    const idle = (): void => {
      if (this.idleCallback !== idle) return;
      this.hide_(CollapseReason.Idle);
    };
    this.idleCallback = idle;
    if (this.win) {
      try { this.win.on('noInteractionDetected', this.seconds, idle); return; }
      catch (_) { /* 窗口暂不可用时退回单次定时器，仍由相同的前台与交互条件控制。 */ }
    }
    this.fallback = setTimeout(idle, this.seconds * 1000);
  }

  /** 宿主销毁只退订本实例，不再向已销毁的 HDS 控制器派发动画。 */
  dispose(): void {
    this.active = false;
    this.cancelReveal_();
    this.refresh_();
    this.win = null;
  }
}
