import testNapi from 'libentry.so';
import { GameResolutionState, parseGameResolutionState, unavailableGameResolution } from '../runtime/GameResolutionState';
import { GameResolutionPanel } from './GameResolutionPanel';
import { AppLogger, LOG_DOMAIN_UI, LogTags, ThemeColors } from 'commons';
import { EditorPalette, editorPalette } from './TouchEditorTheme';

/**
 * 在 XComponent 和玩家可编辑布局外保留恢复入口。不持有 Native 资源，不用 UI 轮询推进恢复期限。
 * 正常时无常驻命中区，恢复慢时只让可见按钮命中。手动打开后画面自行恢复也不擅自关闭。
 */
@Component
export struct GameResolutionGuard {
  @Prop @Watch('syncPalette_') toolTheme: ThemeColors = {} as ThemeColors;
  @Prop @Watch('resume_') resumeSerial: number = 0;
  @Prop @Watch('requested_') openSerial: number = 0;
  @Prop @Watch('runtimeFault_') runtimeError: string = '';
  @Prop sharedPhone: boolean = false;
  @State private palette: EditorPalette = new EditorPalette();
  private syncPalette_(): void { this.palette = editorPalette(this.toolTheme); }
  onFailure: () => void = (): void => {};
  onHelp: (visible: boolean) => void = (_visible: boolean): void => {};
  onEndGame: () => boolean = (): boolean => false;
  @State private fatal: boolean = false;
  @State private expanded: boolean = false;
  @State private hint: boolean = false;
  @State private widthVp: number = 360;
  @State private heightVp: number = 400;
  private timer: number = -1;
  private active: boolean = false;
  private readFailureWarned: boolean = false;
  private hintUntil: number = 0;
  private uncertainSince: number = 0;

  private resume_(): void {
    // 即便系统认为已恢复，也给主动隐藏控件的玩家短暂入口。时间只控制提示，不产生重建资格。
    if (this.active && !this.fatal) { this.hintUntil = Date.now() + 5000; this.hint = true; }
  }

  private requested_(): void {
    if (this.active && this.openSerial > 0) this.setHelp_(true);
  }

  private runtimeFault_(): void {
    if (this.active && this.runtimeError.length > 0) this.hint = true;
  }

  private setHelp_(visible: boolean): void {
    if (this.fatal || !this.active || this.expanded === visible) return;
    this.expanded = visible;
    this.onHelp(visible);
  }

  private observe_(): void {
    if (!this.active || this.fatal) return;
    let state: GameResolutionState = unavailableGameResolution();
    try { state = parseGameResolutionState(testNapi.mcGetResolutionState()); }
    catch (error) {
      if (!this.readFailureWarned) {
        this.readFailureWarned = true;
        AppLogger.warn(LogTags.PAGE_MC_GAME, '暂时无法读取游戏分辨率状态', error, LOG_DOMAIN_UI);
      }
    }
    if (state.phase === 'restart-required') {
      this.fatal = true;
      this.onFailure();
      return;
    }
    const now = Date.now();
    const waiting = state.phase === 'unavailable' || (state.everConfirmed === true &&
      state.phase !== 'confirmed' && !(state.phase === 'rejected' && state.interactive === true));
    if (!waiting) this.uncertainSince = 0;
    else if (!this.uncertainSince || this.uncertainSince > now) this.uncertainSince = now;
    this.hint = this.runtimeError.length > 0 || this.hintUntil > now ||
      (waiting && now - this.uncertainSince >= 1000);
  }

  aboutToAppear(): void {
    this.syncPalette_();
    this.active = true;
    this.readFailureWarned = false;
    if (this.resumeSerial > 0) this.resume_();
    this.runtimeFault_();
    this.timer = setInterval((): void => { this.observe_(); }, 1000);
  }
  aboutToDisappear(): void {
    this.active = false;
    if (this.timer >= 0) clearInterval(this.timer);
    this.timer = -1;
  }
  build() {
    Stack({ alignContent: this.fatal || this.expanded ? Alignment.Center : Alignment.TopEnd }) {
      if (this.fatal || this.expanded) {
        GameResolutionPanel({ palette: this.palette, screenWidth: this.widthVp, screenHeight: this.heightVp,
          exitOnly: this.fatal, helpOnly: true, runtimeError: this.runtimeError, sharedPhone: this.sharedPhone,
          onEndGame: this.onEndGame, onReturnGame: (): void => { this.setHelp_(false); } })
      } else if (this.hint) {
        Button('画面帮助').height(42).padding({ left: 16, right: 16 }).margin({ top: 16, right: 18 })
          .backgroundColor(this.palette.accentFill).fontColor(this.palette.onAccent)
          .onClick((): void => { this.setHelp_(true); }).id('game-picture-help')
          .accessibilityText('打开画面帮助，检查显示或结束当前游戏')
      }
    }.width('100%').height('100%')
      .backgroundColor(this.fatal || this.expanded ? '#CC000000' : Color.Transparent)
      .hitTestBehavior(this.fatal || this.expanded ? HitTestMode.Default : this.hint ? HitTestMode.Transparent : HitTestMode.None)
      .onAreaChange((_old: Area, area: Area): void => {
        this.widthVp = Number(area.width); this.heightVp = Number(area.height);
      })
  }
}
