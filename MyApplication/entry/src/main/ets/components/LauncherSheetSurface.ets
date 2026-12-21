/** 启动器所有 bindSheet 共用的内容边界。原生面板和可见卡片始终只承载一份业务组件。 */
import { LauncherSheetLink, LauncherSheetMotion, sheetMotion } from './LauncherSheetMotion';
import { UiMotion } from './UiMotion';
import { DeviceProfile, PhoneSheetCard, phoneSheetCard, DEFAULT_PHONE_SHEET_HEIGHT_PERCENT } from 'commons';

interface LauncherSheetBody {
  motion: LauncherSheetLink;
  surface: ResourceColor;
  content: () => void;
}

/** 用单个对象传递实时主题和调用方的 Builder；关闭、确认与子层返回仍归原面板。 */
@Builder
export function launcherSheetBody($$: LauncherSheetBody) {
  LauncherSheetSurface({ motion: $$.motion, surface: $$.surface, content: $$.content })
}

@Component
struct LauncherSheetSurface {
  /** 同一锚点的选项和内容持有相同的连接，注销只影响本次挂载。 */
  motion: LauncherSheetLink = {};
  private session_?: LauncherSheetMotion;
  @Prop surface: ResourceColor = Color.Transparent;
  @BuilderParam content: () => void;
  @StorageProp('screenWidthVp') @Watch('syncBackdrop_') private windowWidth: number = 0;
  @StorageProp('screenHeightVp') @Watch('syncBackdrop_') private windowHeight: number = 0;
  @StorageProp('topRectHeight') @Watch('syncBackdrop_') private safeTop: number = 0;
  @StorageProp('bottomRectHeight') @Watch('syncBackdrop_') private safeBottom: number = 0;
  @StorageProp('phoneSheetHeightPercent') @Watch('syncBackdrop_') private percent: number = DEFAULT_PHONE_SHEET_HEIGHT_PERCENT;

  aboutToAppear(): void {
    this.session_ = sheetMotion(this.motion);
    this.session_.attach(this.getUIContext(), UiMotion.reduced());
    this.syncBackdrop_();
  }

  aboutToDisappear(): void {
    this.session_?.dispose();
    if (this.motion.current === this.session_) this.motion.current = undefined;
    this.session_ = undefined;
  }

  private syncBackdrop_(): void {
    this.session_?.layout(this.card_());
  }

  /** 使用跟锚点相同的主窗口快照，嵌套登录或详情不能按父卡片重新判断方向。 */
  private card_(): PhoneSheetCard | undefined {
    return phoneSheetCard(DeviceProfile.form(), this.windowWidth, this.windowHeight, this.safeTop, this.safeBottom,
      this.percent);
  }

  build() {
    // 旋转只改几何，不用 if 替换子树。标题、输入草稿、WebView 及列表滚动器随原内容存续。
    Column() {
      Column() {
        this.content()
      }.width('100%').layoutWeight(1)
        .backgroundColor(this.card_() ? this.surface : Color.Transparent)
        .borderRadius(this.card_() ? 24 : 0)
        .outline({ width: this.card_() ? 0.5 : 0, radius: 24, color: '#38A0A7B3' })
        .clip(this.card_() !== undefined)
        .id('launcher-sheet-surface')
    }.width('100%').height('100%')
      .padding({ bottom: this.card_()?.bottom ?? 0 })
  }
}
