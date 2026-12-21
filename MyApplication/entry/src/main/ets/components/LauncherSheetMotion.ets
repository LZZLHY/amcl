/** 启动器横屏 Sheet 的背景动效。原生面板仍独占关闭、回弹、位置和业务生命周期。 */
import { AnimatorResult, UIContext } from '@kit.ArkUI';
import { PhoneSheetCard } from 'commons';

/** 每个稳定的 bindSheet 锚点各持一份。每次打开都使用独立实例，旧回调不能接管新面板。 */
export interface LauncherSheetLink {
  current?: LauncherSheetMotion;
}

export function sheetMotion(link: LauncherSheetLink): LauncherSheetMotion {
  if (!link.current) link.current = new LauncherSheetMotion();
  return link.current;
}

/**
 * 在调用方组装好选项之后接入。保留版本管理的草稿拦截、资源详情退役和原 onDisappear。
 * 交互请求可能被拦截，只有 onWillDisappear 才表示系统已经接受关闭。
 */
export function trackLauncherSheet(link: LauncherSheetLink, options: SheetOptions): SheetOptions {
  const motion = sheetMotion(link);
  const will = options.onWillDisappear;
  const height = options.onHeightDidChange;
  const dismiss = options.onWillDismiss;
  options.onWillDisappear = (): void => {
    motion.leave();
    will?.();
  };
  options.onHeightDidChange = (px: number): void => {
    motion.height(px);
    height?.(px);
  };
  if (dismiss) {
    options.onWillDismiss = (action: DismissSheetAction): void => {
      dismiss(action);
      motion.restoreIfKept();
    };
  }
  return options;
}

/** 保留层数专供抽屉装饰判断。背景取各层可见强度的最大值，不因内层退出而突然清晰。 */
export class LauncherSheetMotion {
  private static readonly layers: Set<LauncherSheetMotion> = new Set<LauncherSheetMotion>();
  private static readonly full: number = 16;
  private context?: UIContext;
  private reduced: boolean = false;
  private closed: boolean = false;
  private retiring: boolean = false;
  private extent: number = 0;
  private radius: number = 0;
  private animator?: AnimatorResult;
  private pending: number = -1;

  /** 外框提供真实 UIContext，旋转只改变同一次挂载的几何，不重建内容或登录页。 */
  attach(context: UIContext, reduced: boolean): void {
    this.context = context;
    this.reduced = reduced;
  }

  layout(card: PhoneSheetCard | undefined): void {
    if (!this.context || this.closed || this.retiring) return;
    const extent = card ? this.context.vp2px(card.height + card.bottom) : 0;
    if (this.extent === extent) return;
    this.extent = extent;
    if (extent <= 0) {
      this.stop_();
      this.radius = 0;
      LauncherSheetMotion.layers.delete(this);
      LauncherSheetMotion.publish_();
      return;
    }
    LauncherSheetMotion.layers.add(this);
    LauncherSheetMotion.publish_();
    this.defer_((): void => { this.animate_(LauncherSheetMotion.full, 180); });
  }

  /** 原生底部 Sheet 的拖拽和回弹会连续上报高度（px）；键盘抬高或上拉越界不加深模糊。 */
  height(px: number): void {
    if (this.closed || this.retiring || this.extent <= 0 || !Number.isFinite(px) || this.reduced) return;
    const fraction = Math.min(1, Math.max(0, px / this.extent));
    // 首次动画只回报最终高度，不能用它把正在渐入的背景强行跳到最大值。
    if (fraction >= 0.995 && (this.animator || this.pending >= 0)) return;
    this.stop_();
    this.setRadius_(fraction >= 0.995 ? LauncherSheetMotion.full : fraction * LauncherSheetMotion.full);
  }

  /** 版本编辑器可能只退回上一级或要求确认；若这一帧未真正退场，恢复拖拽减弱的背景。 */
  restoreIfKept(): void {
    if (this.closed || this.retiring || !this.extent || this.radius >= LauncherSheetMotion.full) return;
    this.defer_((): void => { this.animate_(LauncherSheetMotion.full, 140); });
  }

  /** 退场开始就变清晰，不等系统弹簧尾段。生命周期内只标记和排队，不同步写 ArkUI 状态。 */
  leave(): void {
    if (this.closed || this.retiring) return;
    this.retiring = true;
    this.stop_();
    if (this.extent > 0) this.defer_((): void => { this.animate_(0, 200); });
  }

  /** 系统销毁、离页和极短动画都能回收本层；迟到帧和重复销毁不能再写入。 */
  dispose(): void {
    if (this.closed) return;
    this.closed = true;
    this.stop_();
    this.context = undefined;
    if (LauncherSheetMotion.layers.delete(this)) {
      setTimeout((): void => { LauncherSheetMotion.publish_(); }, 0);
    }
  }

  private defer_(action: () => void): void {
    if (this.pending >= 0) clearTimeout(this.pending);
    this.pending = setTimeout((): void => {
      this.pending = -1;
      if (!this.closed && this.extent > 0) action();
    }, 0);
  }

  /** 动画从上一帧的实际半径继续；手动拖动、转屏和关闭均先撤销原帧回调。 */
  private animate_(target: number, duration: number): void {
    this.stop_();
    if (!this.context || this.reduced || this.radius === target) {
      this.setRadius_(target);
      return;
    }
    try {
      const animator = this.context.createAnimator({ duration: duration, easing: 'ease-out', delay: 0,
        fill: 'forwards', direction: 'normal', iterations: 1, begin: this.radius, end: target });
      this.animator = animator;
      animator.onFrame = (value: number): void => {
        if (this.animator === animator) this.setRadius_(value);
      };
      animator.onFinish = (): void => {
        if (this.animator !== animator) return;
        this.animator = undefined;
        this.setRadius_(target);
      };
      animator.play();
    } catch (_) {
      this.stop_();
      this.setRadius_(target);
    }
  }

  private stop_(): void {
    if (this.pending >= 0) clearTimeout(this.pending);
    this.pending = -1;
    const old = this.animator;
    this.animator = undefined;
    try { old?.cancel(); } catch (_) { /* 已失效的上下文不再持有写入资格。 */ }
  }

  private setRadius_(radius: number): void {
    if (this.closed || !Number.isFinite(radius)) return;
    this.radius = Math.max(0, Math.min(LauncherSheetMotion.full, radius));
    LauncherSheetMotion.publish_();
  }

  /** 只有半径变化的帧才通知背板。拖动条仍按挂载层数显示，不参与模糊的插值。 */
  private static publish_(): void {
    let radius: number = 0;
    LauncherSheetMotion.layers.forEach((layer: LauncherSheetMotion): void => {
      radius = Math.max(radius, layer.radius);
    });
    if (AppStorage.get<number>('launcherLandscapeSheetDepth') !== LauncherSheetMotion.layers.size) {
      AppStorage.setOrCreate<number>('launcherLandscapeSheetDepth', LauncherSheetMotion.layers.size);
    }
    if (AppStorage.get<number>('launcherLandscapeSheetBlur') !== radius) {
      AppStorage.setOrCreate<number>('launcherLandscapeSheetBlur', radius);
    }
  }
}
