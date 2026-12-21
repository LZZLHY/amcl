import { AppIconName, ThemeColors } from 'commons';
import { AppIcon } from '../AppIcon';
import { UiMotion } from '../UiMotion';
import { ShoreLayout, settleShorePanel } from './ShorePolicy';

/**
 * 手机横屏启动面板。右下角、按钮高度和头像行固定，拖动只插值当前面板内的属性。
 * 拖动量只在这里保存。松手才向宿主发布折叠状态，版本扫描与场景都不订阅拖动帧。
 */
@Component
export struct ShoreSidePanel {
  @Prop @Watch('reset_') layout: ShoreLayout = new ShoreLayout();
  @Prop surface: ResourceColor = Color.Transparent;
  @Prop grip: ResourceColor = Color.Transparent;
  @Link folded: boolean;
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop player: string = '';
  @Prop accountLabel: string = '';
  @Prop instance: string = '';
  @Prop description: string = '';
  @Prop actionLabel: string = '';
  @Prop actionIcon: AppIconName = AppIconName.Play;
  @Prop actionEnabled: boolean = false;
  @Prop canPick: boolean = true;
  @Prop store: boolean = false;
  @BuilderParam avatar: () => void;
  @BuilderParam tools: () => void;
  @BuilderParam arrows: () => void;
  @BuilderParam cover: () => void;
  @BuilderParam metadata: () => void;
  @BuilderParam extra: () => void;
  onAccount: () => void = () => {};
  onPick: () => void = () => {};
  onPrimary: () => void = () => {};
  @State private labelWidth_: number = 0;
  @State private offset_: number = 0;
  private tracking_: boolean = false;

  /** 窗口尺寸改变时丢弃旧坐标系里的剩余事件，保持最后一次明确的展开状态。 */
  private reset_(): void {
    this.tracking_ = false;
    this.offset_ = 0;
  }

  /** 命中面板的这一指由侧栏处理。只排除系统横向翻页，保留按钮、面板自身和商店纵向滚动。
   * 不在 MOVE 中更改 Tabs.scrollable，手指离开面板后本次手势的归属仍然不变。
   */
  private claimHorizontal_(recognizers: GestureRecognizer[]): void {
    for (const recognizer of recognizers) {
      if (!recognizer.isBuiltIn() || recognizer.getType() !== GestureControl.GestureType.PAN_GESTURE) continue;
      const direction = (recognizer as PanRecognizer).getDirection();
      if (direction === PanDirection.Horizontal || direction === PanDirection.Left || direction === PanDirection.Right) {
        recognizer.preventBegin();
      }
    }
  }

  private width_(): number {
    return (this.folded ? this.layout.rail : this.layout.panel) - this.offset_;
  }

  /** 只沿水平方向改变可用空间。头像、版本贴图和主按钮一直保留同一个节点。 */
  private progress_(): number {
    return (this.width_() - this.layout.rail) / Math.max(1, this.layout.panel - this.layout.rail);
  }

  /** 控件按可用宽度依次淡出，夹紧两端且保持一阶连续，换向时可以原路拉回。 */
  private reveal_(from: number, to: number): number {
    const t = Math.max(0, Math.min(1, (this.progress_() - from) / (to - from)));
    return t * t * (3 - 2 * t);
  }

  private inner_(): number {
    return this.width_() - 2 * this.layout.pad;
  }

  private full_(): number {
    return this.layout.panel - 2 * this.layout.pad;
  }

  private iconScale_(): number {
    const edge = Math.min(36, this.layout.icon);
    return (edge + (this.layout.icon - edge) * this.progress_()) / Math.max(1, this.layout.icon);
  }

  private move_(x: number): void {
    if (!this.tracking_) return;
    const span = this.layout.panel - this.layout.rail;
    this.offset_ = this.folded ? Math.max(-span, Math.min(0, x)) : Math.min(span, Math.max(0, x));
  }

  private settle_(folded: boolean): void {
    this.tracking_ = false;
    if (this.offset_ === 0 && this.folded === folded) return;
    this.getUIContext().animateTo({ duration: UiMotion.reduced() ? 0 : 250, curve: Curve.EaseOut }, (): void => {
      this.folded = folded;
      this.offset_ = 0;
    });
  }

  private end_(x: number, speed: number): void {
    if (!this.tracking_) return;
    this.settle_(settleShorePanel(this.folded, this.layout.panel - this.layout.rail, x, speed));
  }

  /** 头像只在顶栏内平移，姓名和衣橱、消息分别让位。隐藏的按钮不参与命中和读屏。 */
  @Builder
  private Header_() {
    Stack({ alignContent: Alignment.Start }) {
      Row() {
        Row() { this.avatar() }.height(42).width(34).justifyContent(FlexAlign.Center)
        Row({ space: 5 }) {
          if (this.full_() >= 163) {
            Text(this.player).fontSize(this.layout.tight ? 13 : 15).fontWeight(650)
              .fontColor(this.theme.textPrimary).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              .constraintSize({ maxWidth: this.full_() - 148 })
          }
          AppIcon({ name: AppIconName.ChevronDown, iconSize: 12, color: this.theme.textSecondary })
        }.padding({ left: this.layout.tight ? 4 : 7 }).opacity(this.reveal_(0.66, 0.96))
          .hitTestBehavior(HitTestMode.None)
      }
      .padding({ left: (this.layout.launch - 34) * 0.5 * (1 - this.progress_()) })
      .width(this.headerHitWidth_()).height(42).clip(true)
      .id('shore-side-account').accessibilityGroup(true).accessibilityText('账号，' + this.player + '，' + this.accountLabel)
      .focusable(true).onClick((): void => { this.onAccount(); })
      Row() {
        this.tools()
      }.width(84).height(42).position({ x: this.inner_() - 84, y: 0 })
      .opacity(this.reveal_(0.51, 0.84)).enabled(this.expandedInput_())
      .hitTestBehavior(this.expandedInput_() ? HitTestMode.Default : HitTestMode.None)
      .accessibilityLevel(this.expandedInput_() ? 'auto' : 'no-hide-descendants')
    }.height(42).width('100%')
    Divider().color(this.theme.divider).opacity(this.reveal_(0.12, 0.7))
      .margin({ top: this.layout.tight ? 3 : 8 })
  }

  private expandedInput_(): boolean {
    return !this.folded && this.progress_() >= 0.82;
  }

  private headerHitWidth_(): number {
    return Math.max(Math.min(44, this.inner_()), this.inner_() - 84 * this.reveal_(0.15, 0.56));
  }

  /** 用两个固定宽度的文字排版共享一个点击目标。保留原始名称，拖动期间不逐帧重排长文件名。 */
  @Builder
  private Title_() {
    Stack({ alignContent: Alignment.Center }) {
      Row({ space: 6 }) {
        Text(this.instance).fontColor(this.theme.textPrimary).fontWeight(700)
          .minFontSize(this.layout.tight ? 11 : 12).maxFontSize(this.layout.tight ? 23 : 32)
          .maxLines(2).wordBreak(WordBreak.BREAK_ALL).textAlign(TextAlign.Center)
          .constraintSize({ maxWidth: this.full_() - 22, maxHeight: this.layout.titleHeight })
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        AppIcon({ name: AppIconName.ChevronDown, iconSize: 12, color: this.theme.textSecondary })
      }.width(this.full_()).justifyContent(FlexAlign.Center)
      .opacity(this.reveal_(0.47, 0.86))
      .scale({ x: this.titleScale_(), y: this.titleScale_() })
      .hitTestBehavior(HitTestMode.None)
      Column({ space: 3 }) {
        // 收起后也只排两行，完整名称仍通过同一个选择入口提供给读屏。
        Text(this.instance).minFontSize(10).maxFontSize(12).maxLines(2).wordBreak(WordBreak.BREAK_ALL)
          .fontColor(this.theme.textPrimary)
          .fontWeight(650).textAlign(TextAlign.Center).width('100%').textOverflow({ overflow: TextOverflow.Ellipsis })
        AppIcon({ name: AppIconName.ChevronDown, iconSize: 11, color: this.theme.textSecondary })
      }.width(this.layout.rail - 16).opacity(1 - this.reveal_(0.25, 0.50))
      .hitTestBehavior(HitTestMode.None)
    }
    .id('shore-side-version').width('100%').height(this.layout.titleHeight)
    .translate({ y: (1 - this.reveal_(0.20, 0.80)) * (this.store ? 0 : this.layout.railTitleY) })
    .accessibilityGroup(true).accessibilityText('切换版本，' + this.instance + '，' + this.description)
    .focusable(true).enabled(this.canPick).onClick((): void => { this.onPick(); })
  }

  private titleScale_(): number {
    return Math.min(1, (this.width_() - 12) / Math.max(1, this.full_()));
  }

  /** 图标保持固有贴图与纵向中心，只缩放合成层。列表箭头、加载器和实例设置随宽度淡出。 */
  @Builder
  private Version_() {
    Stack({ alignContent: Alignment.Center }) {
      Stack({ alignContent: Alignment.Center }) {
        // scale 不缩小布局框。以控件中心为锚点，防止窄于原贴图的容器把超宽子项靠左停放。
        Row() { this.cover() }.width(this.layout.icon).height(this.layout.icon)
          .position({ x: '50%', y: '50%' }).markAnchor({ x: this.layout.icon / 2, y: this.layout.icon / 2 })
          .scale({ x: this.iconScale_(), y: this.iconScale_() })
      }.width('100%').height('100%')
      .id('shore-version-cover').accessibilityText('选择版本，' + this.instance).focusable(true)
      .enabled(this.canPick).onClick((): void => { this.onPick(); })
      Row() {
        this.arrows()
      }.width('100%').justifyContent(FlexAlign.SpaceBetween).opacity(this.reveal_(0.62, 0.94)).enabled(this.expandedInput_())
      .hitTestBehavior(this.expandedInput_() ? HitTestMode.Transparent : HitTestMode.None)
      .accessibilityLevel(this.expandedInput_() ? 'auto' : 'no-hide-descendants')
    }.width('100%').layoutWeight(1)
    this.Title_()
    Row() {
      this.metadata()
    }.width(this.full_()).height(this.layout.tight ? 34 : 40).justifyContent(FlexAlign.Center)
    .opacity(this.reveal_(0.54, 0.88)).enabled(this.expandedInput_())
    .hitTestBehavior(this.expandedInput_() ? HitTestMode.Default : HitTestMode.None)
    .accessibilityLevel(this.expandedInput_() ? 'auto' : 'no-hide-descendants')
  }

  /** 以真实文字宽度让播放图标平移至方形中心。行高、底边、右边、图标大小都不随收放改变。 */
  @Builder
  private Action_() {
    Stack({ alignContent: Alignment.Center }) {
      Row({ space: this.layout.tight ? 5 : 9 }) {
        AppIcon({ name: this.actionIcon, iconSize: this.layout.tight ? 15 : 17,
          color: this.actionEnabled ? this.theme.textOnPrimary : this.theme.disabledText })
        Text(this.actionLabel).fontSize(this.layout.tight ? 14 : 17).fontWeight(700)
          .fontColor(this.actionEnabled ? this.theme.textOnPrimary : this.theme.disabledText)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: this.full_() - 34 }).opacity(this.reveal_(0.28, 0.66))
          .onSizeChange((_old: SizeOptions, next: SizeOptions): void => {
            this.labelWidth_ = Number(next.width);
          })
      }.width(this.full_()).justifyContent(FlexAlign.Center)
      .translate({ x: (this.labelWidth_ + (this.layout.tight ? 5 : 9)) * 0.5 * (1 - this.reveal_(0, 0.52)) })
    }.id('shore-side-launch').width('100%').height(this.layout.launch)
    .backgroundColor(this.actionEnabled ? this.theme.actionPrimary : this.theme.disabledBg)
    .borderRadius(16).clip(true).accessibilityGroup(true).accessibilityText(this.actionLabel)
    .focusable(true).enabled(this.actionEnabled).onClick((): void => { this.onPrimary(); })
  }

  @Builder
  private Contents_() {
    Column() {
      this.Header_()
      if (this.store) {
        Scroll() {
          Column({ space: 6 }) {
            Column() { this.Version_() }.width('100%').height(this.layout.icon + this.layout.titleHeight + (this.layout.tight ? 43 : 48))
            Column() {
              this.extra()
            }.width(this.full_()).opacity(this.reveal_(0.60, 0.94)).enabled(this.expandedInput_())
            .accessibilityLevel(this.expandedInput_() ? 'auto' : 'no-hide-descendants')
          }.width('100%').padding({ top: 5, bottom: 8 })
        }.layoutWeight(1).width('100%').edgeEffect(EdgeEffect.None).scrollBar(BarState.Auto)
        .enableScrollInteraction(this.expandedInput_())
      } else {
        Column() {
          this.Version_()
        }.width('100%').layoutWeight(1).padding({ bottom: this.layout.tight ? 0 : 6 })
      }
      this.Action_()
    }.width('100%').height('100%')
    .padding({ top: this.layout.tight ? 6 : this.layout.pad - 6, bottom: this.layout.pad,
      left: this.layout.pad, right: this.layout.pad })
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      this.Contents_()

      Row() {
        // 窄栏标题从边缘 8 vp 处开始。只平移可见把手，让出首字母，外层点击区域始终保持 16 vp。
        Row().width(3).height(34).borderRadius(2).backgroundColor(this.grip).opacity(0.52)
          .translate({ x: -4 * (1 - this.progress_()) })
      }
      .id('shore-panel-grip').width(16).height(84).justifyContent(FlexAlign.Center)
      .position({ x: 0, y: (this.layout.panelMax - 84) / 2 })
      .accessibilityText(this.folded ? '展开启动面板' : '收起启动面板').focusable(true)
      .onClick((): void => { if (!this.tracking_) this.settle_(!this.folded); })
    }
    .id('shore-side-panel').width(this.width_()).height(this.layout.panelMax)
    .position({ x: this.layout.width - this.layout.panelEnd - this.width_(), y: this.layout.panelTop })
    .backgroundColor(this.surface).borderRadius(this.layout.tight ? 20 : 24).clip(true)
    .shadow({ radius: 24, color: '#26123947', offsetY: 6 })
    // 只有面板内的单指水平拖动抢先识别。纵向滚动、点按和面板外的页签手势各走原路径。
    .onTouchTestDone((_event: BaseGestureEvent, recognizers: GestureRecognizer[]): void => {
      this.claimHorizontal_(recognizers);
    })
    .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 5 })
      .onActionStart((event: GestureEvent): void => { this.tracking_ = true; this.move_(event.offsetX); })
      .onActionUpdate((event: GestureEvent): void => { this.move_(event.offsetX); })
      .onActionEnd((event: GestureEvent): void => { this.end_(event.offsetX, event.velocityX); })
      .onActionCancel((): void => { if (this.tracking_) this.settle_(this.folded); }))
  }
}
