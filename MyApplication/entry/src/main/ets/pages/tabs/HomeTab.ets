/** 浅湾首页。宿主保留业务、真实账号和导航，场景是独立、可随时释放的背景。 */
import { fitPhoneSheet, phoneSheetCard, DeviceProfile } from 'commons';
import { LauncherSheetLink, trackLauncherSheet } from '../../components/LauncherSheetMotion';
import { launcherSheetBody } from '../../components/LauncherSheetSurface';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppIconName, ThemeColors } from 'commons';
import { ActivityRecord, ActivityStatus } from 'feature_core';
import { getModpackIconPath, resolveInstalledGameId } from 'mods';
import { canPerformStoreManagerAction } from '../../components/StoreManagerUiPolicy';
import { activityCategoryLabel } from '../../components/ActivityUiModel';
import { AppIcon } from '../../components/AppIcon';
import { getInstalledBadgeInfoResolved, resolveInstalledVersionCategory } from '../../components/LoaderCatalog';
import { VersionBlockIcon } from '../../components/VersionBlockIcon';
import { MinecraftHeadAvatar } from '../../components/MinecraftHeadAvatar';
import { StartupTargetRect } from '../../components/startup/StartupTypes';
import { ShoreInput, ShoreTouchLayer } from '../../components/shore/ShoreScene';
import { ShoreControls } from '../../components/shore/ShoreControls';
import { ShoreSidePanel } from '../../components/shore/ShoreSidePanel';
import { ShoreLayout } from '../../components/shore/ShorePolicy';

/** Hero状态块只接收单个直接对象字面量，遵循Builder按引用更新规则。
 * JDK/Xmx/隔离来自父组件的现有Prop；不能将其拆成多个按值参数后冻结首次显示。
 */
interface HeroChipState {
  icon: AppIconName
  label: string
}

@Component
export struct HomeTab {
  /** 原生 Sheet 的位移和退出回调按锚点隔离，嵌套时互不抢占。 */
  private overviewMotion_: LauncherSheetLink = {};
  @StorageProp('screenWidthVp') private sheetWindowWidth_: number = 0;
  @StorageProp('screenHeightVp') private sheetWindowHeight_: number = 0;
  @StorageProp('phoneSheetHeightPercent') private phoneSheetHeightPercent_: number = 80;
  // 状态（只读，由父组件传入）
  @Prop theme: ThemeColors = {} as ThemeColors
  @Prop @Watch('resize_') topSafeHeight: number = 0
  /** 卡片和底栏一同避让系统指示条。 */
  @Prop @Watch('resize_') bottomSafeHeight: number = 0
  /** 仅概览在横屏使用整页滚动。 */
  @Prop isLandscape: boolean = false
  @Prop @Watch('resize_') phone: boolean = false
  @Prop mcVersion: string = ''
  /** .minecraft 根目录（用于按 version.json 内容判定当前版本的 loader）。 */
  @Prop mcDir: string = ''
  @Prop mcXmx: number = 0
  @Prop selectedJdkVersion: string = '17'
  /** 当前版本实际生效的 JDK（全局选"自动"时为真正会用的版本号），用于展示。 */
  @Prop effectiveJdkVersion: string = '17'
  @Prop availableVersions: string[] = []
  @Prop jdkReady: boolean = false
  @Prop jdkExtractProgress: string = ''
  @Prop isRunning: boolean = false
  @Prop mcDownloading: boolean = false
  @Prop statusMsg: string = ''
  @Prop versionIsolation: boolean = true
  /** 商店默认管理模式与运行调试互不替代；管理主行动由父页面的真实核验结果决定。 */
  @Prop storeManager: boolean = false
  @Prop canRunGame: boolean = true
  @Prop managerAction: string = 'download'
  @Prop managerLabel: string = '引导下载'
  @Prop managerStatus: string = ''
  @Prop hasExistingGame: boolean = false
  // M2 Phase B：账户信息
  @Prop accountUsername: string = '未登录'
  @Prop accountTypeLabel: string = '点击登录以验证游戏资格'
  @Prop accountUuid: string = ''
  /** 当前账户皮肤 URL（textures.minecraft.net）；头像优先从皮肤本地裁头，比第三方头像服务可靠。 */
  @Prop accountSkinUrl: string = ''
  // R-5：Quick Stats 实数据
  /** 当前选中版本的已装模组数（含禁用） */
  @Prop installedModsCount: number = 0
  /** 上次成功启动 MC 的 wall-clock 时间戳（ms），0 = 从未玩过 */
  @Prop lastPlayedAt: number = 0
  /** 新版本提示仍由原宿主持有。 */
  @Prop showUpdateDot: boolean = false
  /**
   * 铃铛未读角标文案（M4）：空串 = 不显示，'99+' = 超上限。
   * 由 Index 传入 —— HomeTab 不自己读存储，保持现有数据流方向。
   */
  @Prop unreadBadge: string = ''
  /** 最近活动记录（由 Index 传入，最新在前，已截到前几条）。 */
  @Prop recentActivities: ActivityRecord[] = []
  /**
   * 开屏仍持有品牌斧头时，只把首页 30 vp 图像置为透明，保留 36 vp 白底和全部布局。
   * 宿主收到开屏完成回调后再置为 false，保证同一时刻只有一把可见斧头。
   */
  @Prop startupHandoffPending: boolean = false

  // 回调
  onLaunch: () => void = () => {}
  onManagerAction: () => void = () => {}
  onReturnGame: () => void = () => {}
  onGoDownload: () => void = () => {}
  onSelectVersion: (ver: string) => Promise<boolean> = () => Promise.resolve(false)
  onDeleteVersion: (ver: string) => void = () => {}
  onOpenVersionManager: () => void = () => {}
  onOpenAccountList: () => void = () => {}
  onOpenInstalledMods: () => void = () => {}
  onOpenSettings: () => void = () => {}
  /** 点铃铛 → 打开消息中心（M4）。 */
  onOpenMessages: () => void = () => {}
  /**
   * 报告品牌图像在当前窗口中的实际布局矩形（vp），供开屏完成归位。
   * 默认空回调允许首页继续独立使用；父级负责决定何时使用、何时忽略测量结果。
   */
  onStartupAxeRect: (rect: StartupTargetRect) => void = (_rect: StartupTargetRect): void => {}

  /**
   * 将 Image 的布局结果交给开屏宿主。Area.globalPosition 的原点是当前窗口左上角，
   * Area.position 则相对父组件；这里必须取前者，避免把图标在 Stack 内的 3 vp 偏移
   * 当成窗口坐标。Area 的宽高与 Position 的坐标均为 vp，无需再做 px/vp 换算。
   *
   * 图像使用 opacity 而非条件移除，因此开屏遮挡期间仍参与布局，能够提前拿到终点。
   * 不完整或暂时无效的布局不会宣告终点就绪，留给宿主继续等待后续有效布局或走短淡出。
   */
  private reportStartupAxeRect_(area: Area): void {
    const rect: StartupTargetRect = new StartupTargetRect();
    rect.x = Number(area.globalPosition.x);
    rect.y = Number(area.globalPosition.y);
    rect.width = Number(area.width);
    rect.height = Number(area.height);
    rect.valid = Number.isFinite(rect.x) && Number.isFinite(rect.y)
      && Number.isFinite(rect.width) && Number.isFinite(rect.height)
      && rect.width > 0 && rect.height > 0;
    if (rect.valid) {
      this.onStartupAxeRect(rect);
    }
  }


  // 视口与安全区变化才重新构造布局。渲染时钟、姿态与鱼游动全部留在 Native。
  @Link watchScene: boolean
  @Link sideFolded: boolean
  @Prop @Watch('resize_') floatingDock: boolean = true
  @State private selecting_: boolean = false
  @Link overview: boolean
  input: ShoreInput = new ShoreInput()
  @State private layout: ShoreLayout = new ShoreLayout()
  // 主题与时段只从 Index 确认后的偏好快照读取，底栏和右侧业务面板保持原持有关系。
  @Prop boat: boolean = false
  @Prop plain: boolean = false
  @Prop automatic: boolean = true
  @Prop light: number = 0
  onSceneChoice: (choice: string) => void = () => {}
  @Link still: boolean
  @Link willow: boolean
  @Link baseOnly: boolean
  @Prop unavailable: boolean = false
  onOpenAppearance: () => void = () => {}
  onOpenVersionDetail: () => void = () => {}

  aboutToAppear(): void {
    this.resize_()
  }

  private resize_(): void {
    this.layout = new ShoreLayout(this.layout.width, this.layout.height, this.topSafeHeight, this.bottomSafeHeight, this.phone, this.floatingDock)
  }

  private panelColor_(): ResourceColor {
    return this.plain ? this.theme.bgCard : (this.theme.isDark ? '#F523252A' : '#F9FCFCF9')
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 此页只承载控件与手势。浮层、标题和页面更新不触碰壁纸节点。
      if (!this.plain && !this.unavailable) {
        ShoreTouchLayer({ input: this.input, watch: this.watchScene, still: this.still })
      }
      if (this.watchScene && !this.plain && !this.unavailable) {
        Row() {
          AppIcon({ name: AppIconName.Close, iconSize: 19, color: this.theme.textPrimary })
        }.id('shore-leave-view').width(44).height(44).borderRadius(22)
        .justifyContent(FlexAlign.Center).backgroundColor(this.panelColor_())
        .position({ x: this.layout.width - this.layout.headerInset - 44, y: this.layout.top })
        .accessibilityText('退出观景').focusable(true).onClick(() => { this.watchScene = false })
      } else {
        this.Header_()
        if (this.layout.sidePanel) {
          ShoreSidePanel({
            layout: this.layout, folded: $sideFolded, surface: this.panelColor_(), grip: this.theme.textHint,
            theme: this.theme, player: this.accountUsername, accountLabel: this.accountTypeLabel,
            instance: this.heroVersionText(), description: this.statusDetailText(), canPick: !this.selecting_,
            actionIcon: this.primaryIcon_(), actionEnabled: this.primaryEnabled_(), store: this.storeManager,
            actionLabel: this.storeManager ? this.managerLabel : this.launchButtonText(),
            avatar: () => { this.Avatar_() }, tools: () => { this.SideTools_() },
            arrows: () => { this.SideArrows_() }, cover: () => { this.VersionImage_() },
            metadata: () => { this.SideMetadata_() }, extra: () => { this.SideExtra_() },
            onAccount: () => { this.onOpenAccountList() }, onPick: () => { this.onOpenVersionManager() },
            onPrimary: () => { this.primaryClick_() }
          })
        } else {
          this.Panel_()
        }
        // 纯色模式仍留一个背景入口，可在首页直接切回场景。其余模型相关操作全部收起。
        ShoreControls({
          layout: this.layout, theme: this.theme, boat: this.boat, plain: this.plain,
          light: this.light, automatic: this.automatic, unavailable: this.unavailable,
          onSceneChoice: this.onSceneChoice, still: $still,
          watchScene: $watchScene, willow: $willow, baseOnly: $baseOnly
        }).position({ x: this.layout.toolInset, y: this.layout.toolY })
      }
      Column().width(0).height(0)
        .bindSheet($$this.overview,
          launcherSheetBody({ motion: this.overviewMotion_, surface: this.theme.bgPrimary,
            content: (): void => { this.Overview_() } }),
          trackLauncherSheet(this.overviewMotion_, fitPhoneSheet({
            height: '76%', width: Math.min(540, this.layout.width), showClose: false, dragBar: false,
            preferType: this.layout.width >= 600 ? SheetType.CENTER : SheetType.BOTTOM,
            backgroundColor: this.theme.bgPrimary
          }, phoneSheetCard(DeviceProfile.form(), this.sheetWindowWidth_, this.sheetWindowHeight_,
            this.topSafeHeight, this.bottomSafeHeight, this.phoneSheetHeightPercent_))))
    }
    .width('100%').height('100%').clip(true).backgroundColor(Color.Transparent)
    .onSizeChange((_old: SizeOptions, next: SizeOptions) => {
      const width = Number(next.width)
      const height = Number(next.height)
      if (width > 0 && height > 0 && (width !== this.layout.width || height !== this.layout.height)) {
        this.layout = new ShoreLayout(width, height, this.topSafeHeight, this.bottomSafeHeight, this.phone, this.floatingDock)
      }
    })
  }

  /** 版本与历史统计从首屏收进概览。只在展开时构造活动列表，仍由现有管理页处理操作。 */
  @Builder
  private Overview_() {
    Column({ space: 12 }) {
      Row() {
        Text('首页概览').fontSize(23).fontWeight(700).fontColor(this.theme.textPrimary).layoutWeight(1)
        Row() {
          AppIcon({ name: AppIconName.Close, iconSize: 18, color: this.theme.textPrimary })
        }.width(42).height(42).borderRadius(21).justifyContent(FlexAlign.Center)
        .backgroundColor(this.theme.bgCard).accessibilityText('关闭概览').onClick(() => { this.overview = false })
      }.width('100%')
      if (!this.noVersionInstalled() && !this.isLandscape && (!this.storeManager || this.canRunGame)) {
        Text('JDK ' + this.effectiveJdkVersion + '  ·  ' + this.memoryText_() + '  ·  ' +
          (this.versionIsolation ? '版本隔离' : '共享存档'))
          .fontSize(13).fontColor(this.theme.textSecondary).width('100%')
      }
      if (this.isLandscape) {
        Scroll() {
          Column({ space: 12 }) {
            this.QuickStatsRow()
            this.RecentActivityCard()
          }.width('100%')
        }.layoutWeight(1).scrollBar(BarState.Off)
      } else {
        this.QuickStatsRow()
        this.RecentActivityCard()
      }
    }
    .width('100%').height('100%').backgroundColor(this.theme.bgPrimary)
    .padding({ left: 18, right: 18, top: 16, bottom: this.bottomSafeHeight + 12 })
  }

  /** 品牌始终保留原有的开屏归位终点。横屏侧栏接管右侧账号区，更新提示仍可从品牌旁打开。 */
  @Builder
  private Header_() {
    Row() {
      Row({ space: 9 }) {
        this.PageHeader()
        if (this.layout.width > 290) {
          // 字标跟随所在底色。没有天空时使用应用正文色，忽略之前保存的光照。
          Image($r('app.media.shore_word')).width(this.layout.compact ? 84 : 90).height(23)
            .objectFit(ImageFit.Contain).fillColor(this.plain ? this.theme.textPrimary :
              (this.light === 3 ? '#F4F9FF' : '#103343'))
        }
      }.height(this.layout.header).accessibilityGroup(true).accessibilityText('AMCL，首页概览')
      .focusable(true).onClick(() => { this.overview = true })
      if (!this.layout.sidePanel) {
        Blank()
        this.Messages_()
      }
      if (this.showUpdateDot && this.layout.width > 350) {
        Row() {
          AppIcon({ name: AppIconName.ArrowUpRight, iconSize: 16, color: this.theme.actionText })
        }.height(34).width(34).borderRadius(17).justifyContent(FlexAlign.Center).backgroundColor(this.theme.bgCard)
        .accessibilityText('发现新版本，前往设置').onClick(() => { this.onOpenSettings() })
      }
      if (!this.layout.sidePanel) {
        this.Appearance_()
        Row({ space: 9 }) {
          this.Avatar_()
          if (!this.layout.portrait && !this.layout.compact) {
            Text(this.accountUsername).fontSize(15).fontWeight(650).fontColor(this.theme.textPrimary)
              .constraintSize({ maxWidth: 145 }).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            AppIcon({ name: AppIconName.ChevronDown, iconSize: 12, color: this.theme.textSecondary })
          }
        }
        .id('shore-account').padding({ left: 3, right: this.layout.portrait || this.layout.compact ? 3 : 14 })
        .height(40).borderRadius(21).backgroundColor(this.panelColor_()).margin({ left: 6 })
        .accessibilityGroup(true).accessibilityText('账号，' + this.accountUsername + '，' + this.accountTypeLabel)
        .focusable(true).onClick(() => { this.onOpenAccountList() })
      }
    }
    .width(this.layout.sidePanel ? 'auto' : '100%').height(this.layout.header)
    .padding({ left: this.layout.headerInset, right: this.layout.headerInset })
    .position({ x: 0, y: this.layout.top })
  }

  @Builder
  private Avatar_() {
    MinecraftHeadAvatar({ uuid: this.accountUuid, skinUrl: this.accountSkinUrl, diameter: 34,
      fallbackLetter: this.avatarLetter(), bgColor: this.theme.actionPrimary, letterColor: this.theme.textOnPrimary })
  }

  @Builder
  private Messages_() {
    Stack({ alignContent: Alignment.TopEnd }) {
      Row() {
        AppIcon({ name: AppIconName.Notification, iconSize: 20, color: this.layout.sidePanel || this.plain ?
          this.theme.textPrimary : (this.light === 3 ? '#F4F9FF' : '#103343') })
      }.width(42).height(42).justifyContent(FlexAlign.Center)
      if (this.unreadBadge.length > 0) {
        Row().width(8).height(8).borderRadius(4).backgroundColor(this.theme.actionPrimary).margin({ top: 7, right: 5 })
      }
    }.width(42).height(42).id('home-messages').accessibilityText('消息 ' + this.unreadBadge)
    .focusable(true).onClick(() => { this.onOpenMessages() })
  }

  @Builder
  private Appearance_() {
    Row() {
      if (this.layout.sidePanel || this.plain ? this.theme.isDark : this.light === 3) {
        // 只提亮现有 SVG 的线条。fillColor 会连原本透明的衣身一起填实。
        Image($r('app.media.shore_shirt')).width(21).height(21)
          .colorFilter(new ColorFilter([0, 0, 0, 0, 232, 0, 0, 0, 0, 239, 0, 0, 0, 0, 243, 0, 0, 0, 1, 0]))
      } else {
        Image($r('app.media.shore_shirt')).width(21).height(21)
      }
    }.width(42).height(42).justifyContent(FlexAlign.Center)
    .id('shore-appearance').accessibilityText('玩家外观').focusable(true)
    .onClick(() => { this.onOpenAppearance() })
  }

  /** 仅切换真实库存，不保存临时版本名。等待现有偏好写入确认后，宿主统一刷新版本和 JDK。 */
  private async stepVersion_(direction: number): Promise<void> {
    const count = this.availableVersions.length
    const current = this.availableVersions.indexOf(this.mcVersion)
    if (count < 2 || current < 0 || this.selecting_ || this.isRunning || this.mcDownloading) return
    this.selecting_ = true
    try {
      await this.onSelectVersion(this.availableVersions[(current + direction + count) % count])
    } finally {
      this.selecting_ = false
    }
  }

  @Builder
  private VersionArrow_(direction: number) {
    Row() {
      AppIcon({ name: direction < 0 ? AppIconName.ChevronLeft : AppIconName.ChevronRight,
        iconSize: 15, color: this.theme.textSecondary })
    }.width(42).height(44).justifyContent(FlexAlign.Center)
    .id(direction < 0 ? 'shore-previous' : 'shore-next').accessibilityText(direction < 0 ? '上一个实例' : '下一个实例')
    .focusable(true).enabled(!this.selecting_ && !this.isRunning && !this.mcDownloading)
    .onClick(() => { this.stepVersion_(direction) })
  }

  /** 侧栏只负责几何和动效。图标、账号、选版和原生 Sheet 始终沿用首页的现有业务入口。 */
  @Builder
  private SideTools_() {
    this.Appearance_()
    this.Messages_()
  }

  @Builder
  private SideArrows_() {
    if (this.availableVersions.length > 1 && this.availableVersions.includes(this.mcVersion)) {
      this.VersionArrow_(-1)
      this.VersionArrow_(1)
    }
  }

  @Builder
  private SideMetadata_() {
    Text(this.summary_()).minFontSize(10).maxFontSize(this.layout.tight ? 12 : 13).maxLines(1)
      .fontColor(this.theme.textSecondary).textOverflow({ overflow: TextOverflow.Ellipsis })
      .constraintSize({ maxWidth: this.layout.panel - 2 * this.layout.pad - (this.noVersionInstalled() ? 0 : 45) })
    if (this.mcVersion.length > 0 && !this.noVersionInstalled()) {
      Divider().vertical(true).height(15).color(this.theme.divider).margin({ left: 7 })
      this.VersionDetail_()
    }
  }

  @Builder
  private SideExtra_() {
    if (this.managerStatus) {
      Text(this.managerStatus).fontSize(12).width('100%').fontColor(this.theme.textSecondary)
    }
    this.StoreExtra_()
  }

  @Builder
  private Panel_() {
    // 仅极矮的分屏和商店附加操作需要卡片内滚动。面板外透明部分允许点水面。
    Stack({ alignContent: this.layout.centerPanel ? Alignment.Center : Alignment.Bottom }) {
      Scroll() {
        Column({ space: this.layout.tight || this.layout.phoneLandscape ? 8 : 12 }) {
          if (this.layout.strip && !this.storeManager) {
            Row({ space: 7 }) {
              Row() { this.Version_() }.layoutWeight(1)
              Row() { this.LaunchButton() }.width(this.layout.panel > 424 ? 143 : 104)
            }.width('100%')
          } else {
            this.Version_()
            if (!this.layout.portrait && !this.layout.compact && !this.noVersionInstalled()) {
              Divider().color(this.theme.divider)
              Row() {
                if (!this.storeManager || this.canRunGame) {
                  this.HeroChip({ icon: AppIconName.Java, label: 'JDK ' + this.effectiveJdkVersion })
                  this.HeroChip({ icon: AppIconName.Memory, label: this.memoryText_() })
                }
                this.HeroChip({ icon: this.versionIsolation ? AppIconName.IsolateOn : AppIconName.IsolateOff,
                  label: this.versionIsolation ? '版本隔离' : '共享存档' })
              }.width('100%').justifyContent(FlexAlign.SpaceBetween).height(23)
            }
            if (this.storeManager && this.managerStatus) {
              Text(this.managerStatus).fontSize(12).fontColor(this.theme.textSecondary).width('100%')
            }
            Row({ space: 9 }) {
              if (this.layout.showLibrary) {
                Row({ space: 5 }) {
                  AppIcon({ name: AppIconName.Layers, iconSize: 18, color: this.theme.actionText })
                  if (!this.layout.compact && this.layout.panel >= 288) {
                    Text('版本库').fontSize(13).fontWeight(600).fontColor(this.theme.actionText)
                  }
                }
                .id('shore-library').height(this.layout.launch).justifyContent(FlexAlign.Center)
                .width(this.layout.compact || this.layout.panel < 288 ? this.layout.launch : 85)
                .borderRadius(16).backgroundColor(this.theme.primaryLight).accessibilityText('版本库')
                .focusable(true).onClick(() => { this.onOpenVersionManager() })
              }
              Row() { this.LaunchButton() }.layoutWeight(1)
            }.width('100%')
            this.StoreExtra_()
          }
        }.width('100%').padding(this.layout.pad)
      }
      .id('shore-panel').width('100%').constraintSize({ maxHeight: this.layout.panelMax })
      .scrollBar(BarState.Auto).edgeEffect(EdgeEffect.None).backgroundColor(this.panelColor_())
      .borderRadius(this.layout.tight ? 19 : 24).clip(true)
      .shadow({ radius: 24, color: '#26123947', offsetY: 6 })
    }
    .width(this.layout.panel).height(this.layout.panelMax)
    .position({ x: this.layout.width - this.layout.panelEnd - this.layout.panel,
      y: this.layout.centerPanel ? this.layout.top + this.layout.header :
        this.layout.height - this.layout.panelBottom - this.layout.panelMax })
    .hitTestBehavior(HitTestMode.Transparent)
  }

  @Builder
  private StoreExtra_() {
    if (this.storeManager && this.hasExistingGame && this.managerAction !== 'session') {
      Button('返回现有游戏 / 退出').width('100%').height(44).fontSize(14)
        .backgroundColor(this.theme.primaryLight).fontColor(this.theme.actionText).onClick(() => { this.onReturnGame() })
    } else if (this.storeManager && this.canRunGame && !this.noVersionInstalled()) {
      Button('运行调试').width('100%').height(44).fontSize(14)
        .backgroundColor(this.theme.primaryLight).fontColor(this.theme.actionText)
        .enabled(!this.selecting_ && this.canLaunch()).onClick(() => { this.onLaunch() })
    }
  }

  @Builder
  private VersionImage_() {
    VersionBlockIcon({
      versionId: this.mcVersion, category: resolveInstalledVersionCategory(this.mcDir, this.mcVersion),
      iconIdPrefix: 'home-version-icon', cornerRadius: 4,
      iconSize: this.layout.sidePanel ? this.layout.icon :
        this.layout.phoneLandscape ? 32 : this.layout.tight ? 30 : 41,
      overrideImagePath: this.mcVersion ? getModpackIconPath(this.mcDir, this.mcVersion) : ''
    })
  }

  @Builder
  private VersionDetail_() {
    Row() {
      SymbolGlyph($r('sys.symbol.slider_horizontal_2')).fontSize(18).fontColor([this.theme.textSecondary])
    }.id('shore-version-detail').width(this.layout.phoneLandscape ? 36 : this.layout.tight ? 34 : 40)
    .height(this.layout.sidePanel ? (this.layout.tight ? 34 : 40) : 44).justifyContent(FlexAlign.Center)
    .accessibilityText('当前实例设置，' + this.mcVersion).focusable(true)
    .enabled(!this.selecting_).onClick(() => { this.onOpenVersionDetail() })
  }

  private memoryText_(): string {
    return this.mcXmx <= 0 ? '自动' : this.mcXmx % 1024 === 0 ? this.mcXmx / 1024 + ' GB' : this.mcXmx + ' MB'
  }

  private summary_(): string {
    if (this.noVersionInstalled()) return this.storeManager ? '版本文件待检查' : '从下载页添加版本'
    if (this.isRunning || this.mcDownloading) return this.statusMsg || this.launchButtonText()
    if (!this.jdkReady && !this.storeManager) return 'JDK ' + this.effectiveJdkVersion + ' 待安装'
    // 与版本详情共用缓存的快照和清单解析。实例名保持原样，副标题独立显示底层游戏和加载器。
    const gameId = resolveInstalledGameId(this.mcDir, this.mcVersion)
    const loader = this.heroLoaderText()
    const identity = gameId ? gameId + ' · ' + loader : loader
    const unit = this.layout.phoneLandscape ? '个模组' : ' 个模组'
    return identity + (this.installedModsCount > 0 ? ' · ' + this.installedModsCount + unit : '')
  }

  @Builder
  private Version_() {
    Row({ space: 4 }) {
      // 短面板保留版本选择和详情两个独立目标，先让出装饰图标，不挤占按钮或隐藏版本入口。
      Row({ space: this.layout.tight || this.layout.phoneLandscape ? 6 : 11 }) {
        if (this.layout.phoneLandscape ? this.layout.panel - 2 * this.layout.pad >=
          (this.installedModsCount >= 100 ? 208 : 176) :
          !this.layout.tight || this.layout.panel >= 350) {
          this.VersionImage_()
        }
        Column({ space: 2 }) {
          // 实例名常是连续的加载器和版本号。允许按字符换行，给足两行高度后再由系统缩字和尾部省略。
          Text(this.heroVersionText()).fontWeight(FontWeight.Bold).fontColor(this.theme.textPrimary)
            .minFontSize(12).maxFontSize(this.layout.phoneLandscape ? 21 : this.layout.tight ? 20 : 26)
            .width('100%').constraintSize({ maxHeight: this.layout.tight || this.layout.phoneLandscape ? 36 : 44 })
            .maxLines(2).wordBreak(WordBreak.BREAK_ALL).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.layout.phoneLandscape) {
            Text(this.summary_()).minFontSize(10).maxFontSize(12).height(16)
              .fontWeight(500).fontColor(this.theme.textSecondary)
              .width('100%').maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          } else {
            Text(this.summary_()).fontSize(this.layout.tight ? 11 : 12).fontWeight(500).fontColor(this.theme.textSecondary)
              .width('100%').maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        AppIcon({ name: AppIconName.ChevronDown, iconSize: 12, color: this.theme.textSecondary })
      }.id('shore-version').layoutWeight(1)
      .constraintSize({ minHeight: this.layout.phoneLandscape ? 46 : this.layout.tight ? 45 : 54 })
      .accessibilityGroup(true).accessibilityText('切换版本，' + this.heroVersionText() + '，' + this.statusDetailText())
      .focusable(true).onClick(() => { this.onOpenVersionManager() })
      if (this.mcVersion.length > 0 && !this.noVersionInstalled() && (this.layout.phoneLandscape || this.layout.panel >= 210)) {
        this.VersionDetail_()
      }
    }.width('100%')
  }

  @Builder
  HeroChip(state: HeroChipState) {
    Row({ space: 4 }) {
      AppIcon({ name: state.icon, iconSize: 13, color: this.theme.textSecondary })
      Text(state.label).fontSize(this.layout.panel < 304 ? 10 : 12).fontColor(this.theme.textSecondary)
        .fontWeight(500).maxLines(1)
    }
  }

  private primaryEnabled_(): boolean {
    if (this.selecting_) return false
    return this.storeManager ? canPerformStoreManagerAction(this.managerAction) : this.launchButtonActive()
  }

  /** 仍经版本管理、商店准入或启动前自检。缺少 JDK 时由自检提供安装，首页不另设拦截。 */
  private primaryClick_(): void {
    if (this.selecting_) return
    if (this.storeManager) {
      if (canPerformStoreManagerAction(this.managerAction)) this.onManagerAction()
    } else if (this.noVersionInstalled()) {
      this.onGoDownload()
    } else if (this.canLaunch()) {
      this.onLaunch()
    }
  }

  /** 入口状态由同一判断派生，下载、等待和商店动作在不同屏幕上保持一致。 */
  private primaryIcon_(): AppIconName {
    return this.storeManager ? AppIconName.Export : this.noVersionInstalled() ? AppIconName.Download :
      this.isRunning || this.mcDownloading ? AppIconName.Hourglass : AppIconName.Play
  }

  @Builder
  LaunchButton() {
    Row({ space: this.layout.tight ? 5 : 9 }) {
      AppIcon({ name: this.primaryIcon_(), iconSize: this.layout.tight ? 14 : 17,
        color: this.primaryEnabled_() ? this.theme.textOnPrimary : this.theme.disabledText })
      Text(this.storeManager ? this.managerLabel : this.launchButtonText()).fontSize(this.layout.tight ? 14 : 17)
        .fontWeight(700).fontColor(this.primaryEnabled_() ? this.theme.textOnPrimary : this.theme.disabledText)
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .id('shore-launch').width('100%').height(this.layout.launch).justifyContent(FlexAlign.Center).borderRadius(16)
    .accessibilityText(this.storeManager ? this.managerLabel : this.launchButtonText())
    .backgroundColor(this.primaryEnabled_() ? this.theme.actionPrimary : this.theme.disabledBg)
    .accessibilityGroup(true).focusable(true).enabled(this.primaryEnabled_()).onClick(() => { this.primaryClick_() })
  }

  @Builder
  PageHeader() {
    Row() {
      // 2026-05-25：品牌图标改为"圆角白底 + 像素粉斧"——与桌面 launcher icon
      // 一致（参见 entry/.../media/amcl_axe.png + startIcon.png 的合成方式）。
      // 用 syncLoad 防止 Scroll 首帧空白闪烁；ImageInterpolation.None 保留像素锐利。
      Row({ space: 10 }) {
        Stack() {
          Column()
            .width(36)
            .height(36)
            .backgroundColor('#FFFFFF')
            .borderRadius(10)
            .shadow({ radius: this.theme.cardShadowRadius, color: this.theme.cardShadowColor })
          Image($r('app.media.amcl_axe'))
            .width(30)
            .height(30)
            .objectFit(ImageFit.Contain)
            .interpolation(ImageInterpolation.None)
            .syncLoad(true)
            // 透明不会撤掉布局节点，归位目标在准备期间即可测量；白色圆角底始终保留。
            .opacity(this.startupHandoffPending ? 0 : 1)
            .onAreaChange((_oldArea: Area, area: Area): void => {
              this.reportStartupAxeRect_(area);
            })
        }
      }
      .layoutWeight(1)
      .alignItems(VerticalAlign.Center)

    }.width(36).height(42).alignItems(VerticalAlign.Center)
  }

  @Builder
  QuickStatsRow() {
    Row({ space: 10 }) {
      // ===== 已装版本 =====
      Column({ space: 4 }) {
        Text(this.availableVersions.length.toString())
          .fontSize(24).fontWeight(700).fontColor(this.theme.textPrimary)
        Row({ space: 4 }) {
          AppIcon({ name: AppIconName.GameController, iconSize: 11, color: this.theme.textHint })
          Text('已装版本').fontSize(11).fontWeight(500).fontColor(this.theme.textHint)
        }
        .alignItems(VerticalAlign.Center)
      }
      .layoutWeight(1).alignItems(HorizontalAlign.Start).padding(12)
      .backgroundColor(this.theme.bgCard).borderRadius(14)
      .shadow({ radius: this.theme.cardShadowRadius, color: this.theme.cardShadowColor })
      .onClick(() => { this.overview = false; this.onOpenVersionManager() })

      // ===== 已装模组 =====
      Column({ space: 4 }) {
        Text(this.installedModsText())
          .fontSize(24).fontWeight(700).fontColor(this.theme.textPrimary)
        Row({ space: 4 }) {
          AppIcon({ name: AppIconName.Mod, iconSize: 11, color: this.theme.textHint })
          Text('已装模组').fontSize(11).fontWeight(500).fontColor(this.theme.textHint)
        }
        .alignItems(VerticalAlign.Center)
      }
      .layoutWeight(1).alignItems(HorizontalAlign.Start).padding(12)
      .backgroundColor(this.theme.bgCard).borderRadius(14)
      .shadow({ radius: this.theme.cardShadowRadius, color: this.theme.cardShadowColor })
      .onClick(() => { this.overview = false; this.onOpenInstalledMods() })

      // ===== 上次游戏 =====
      Column({ space: 4 }) {
        Text(this.lastPlayedText())
          .fontSize(24).fontWeight(700).fontColor(this.theme.textPrimary)
        Row({ space: 4 }) {
          AppIcon({ name: AppIconName.Time, iconSize: 11, color: this.theme.textHint })
          Text('上次游戏').fontSize(11).fontWeight(500).fontColor(this.theme.textHint)
        }
        .alignItems(VerticalAlign.Center)
      }
      .layoutWeight(1).alignItems(HorizontalAlign.Start).padding(12)
      .backgroundColor(this.theme.bgCard).borderRadius(14)
      .shadow({ radius: this.theme.cardShadowRadius, color: this.theme.cardShadowColor })
      .onClick(() => {
        this.getUIContext().getRouter().pushUrl({ url: 'pages/DownloadHistoryPage' })
          .catch((e: Error) => { hilog.warn(0x0000, 'HomeTab', 'push history: %{public}s', e.message) })
      })
    }
    .width('100%')
  }

  // ---- 活动记录展示 helper ----
  private activityCategoryLabel_(category: string): string {
    return activityCategoryLabel(category, true)
  }

  private activityStatusLabel_(status: string): string {
    // 账本恢复的运行/中断状态与取消不同，首页同样使用中文，不泄漏内部枚举值。
    if (status === 'running') return '进行中'
    if (status === 'interrupted') return '已中断'
    if (status === ActivityStatus.SUCCESS) return '成功'
    if (status === ActivityStatus.FAILED) return '失败'
    if (status === ActivityStatus.ABORTED) return '取消'
    if (status === ActivityStatus.CRASHED) return '崩溃'
    return status
  }

  /** 活动状态文字和小图标保持独立语义；状态判断、排序与活动身份完全不变。 */
  private activityStatusColor_(status: string): ResourceColor {
    if (status === 'running') return this.theme.actionText
    if (status === 'interrupted') return this.theme.warningText
    if (status === ActivityStatus.SUCCESS) return this.theme.successText
    if (status === ActivityStatus.FAILED) return this.theme.errorText
    if (status === ActivityStatus.CRASHED) return this.theme.errorText
    return this.theme.textSecondary
  }

  /**
   * 状态容器与文字成对，不在ResourceColor尾部拼透明度。HarmonyOS八位HEX为ARGB，
   * 在#RRGGBB后拼1A会改变RGB通道；资源/数值颜色也不能安全地拼字符串。
   */
  private activityStatusBackground_(status: string): ResourceColor {
    if (status === 'running') return this.theme.primaryLight
    if (status === 'interrupted') return this.theme.warningBg
    if (status === ActivityStatus.SUCCESS) return this.theme.successBg
    if (status === ActivityStatus.FAILED || status === ActivityStatus.CRASHED) return this.theme.errorBg
    return this.theme.bgInput
  }

  private activityRelativeTime_(ms: number): string {
    if (ms <= 0) return ''
    let diff = Date.now() - ms
    if (diff < 0) diff = 0
    let min = Math.floor(diff / 60000)
    if (min < 1) return '刚刚'
    if (min < 60) return min + ' 分钟前'
    let hr = Math.floor(min / 60)
    if (hr < 24) return hr + ' 小时前'
    let day = Math.floor(hr / 24)
    if (day < 30) return day + ' 天前'
    let d = new Date(ms)
    return (d.getMonth() + 1) + '-' + d.getDate()
  }

  /** 最近活动卡片（阶段4：接 DownloadHistoryStore 实数据）。吃剩余高度，列表内部滚动。 */
  @Builder
  RecentActivityCard() {
    Column({ space: 10 }) {
      Text('·  最近活动')
        .fontSize(11)
        .fontWeight(600)
        .fontColor(this.theme.textSecondary)
        .width('100%')

      if (this.recentActivities.length === 0) {
        // 空态：保持原有"点击进入"入口
        Row({ space: 12 }) {
          Stack() {
            Column().width(36).height(36).backgroundColor(this.theme.bgInput).borderRadius(10)
            AppIcon({ name: AppIconName.Download, iconSize: 18, color: this.theme.textSecondary })
          }
          .width(36).height(36)

          Column({ space: 2 }) {
            Text('暂无近期活动')
              .fontSize(13).fontWeight(500).fontColor(this.theme.textPrimary)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text('下载 / 启动 / 安装后会记录在这里')
              .fontSize(11).fontColor(this.theme.textHint)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          AppIcon({ name: AppIconName.ChevronRight, iconSize: 16, color: this.theme.textHint })
        }
        .width('100%').alignItems(VerticalAlign.Center)
      } else {
        // 竖屏概览只滚动列表。横屏整页可滚，活动卡按内容排布。
        if (this.isLandscape) {
          Column({ space: 10 }) {
            ForEach(this.recentActivities, (rec: ActivityRecord) => {
              this.ActivityRow(rec)
            // ActivityRow 使用值参数；同局 RUNNING 回退显示后，终态变化必须重建旧 builder。
            }, (rec: ActivityRecord, idx: number) => rec.startedAt.toString() + '_' + rec.status + '_' + idx.toString())
          }
          .width('100%')
        } else {
          Scroll() {
            Column({ space: 10 }) {
              ForEach(this.recentActivities, (rec: ActivityRecord) => {
                this.ActivityRow(rec)
              }, (rec: ActivityRecord, idx: number) => rec.startedAt.toString() + '_' + rec.status + '_' + idx.toString())
            }
            .width('100%')
            .padding({ bottom: 8 })
          }
          .layoutWeight(1)
          .width('100%')
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)
        }
      }
    }
    .width('100%')
    // 竖屏吃剩余高度；横屏按内容高度随整页滚动（layoutWeight 0 = 不撑高）
    .layoutWeight(this.isLandscape ? 0 : 1)
    .constraintSize({ minHeight: 96 })
    .padding({ left: 14, right: 14, top: 12, bottom: 12 })
    .backgroundColor(this.theme.bgCard)
    .borderRadius(14)
    .alignItems(HorizontalAlign.Start)
    .shadow({ radius: this.theme.cardShadowRadius, color: this.theme.cardShadowColor })
    .onClick(() => {
      this.getUIContext().getRouter().pushUrl({ url: 'pages/DownloadHistoryPage' })
        .catch((e: Error) => { hilog.warn(0x0000, 'HomeTab', 'push history: %{public}s', e.message) })
    })
  }

  @Builder
  ActivityRow(rec: ActivityRecord) {
    Row({ space: 10 }) {
      // 状态色点 + 类别角标
      Stack() {
        Column().width(34).height(34).backgroundColor(this.theme.bgInput).borderRadius(9)
        Text(this.activityCategoryLabel_(rec.category ?? ''))
          .fontSize(10).fontWeight(600).fontColor(this.theme.textSecondary)
      }
      .width(34).height(34)

      Column({ space: 2 }) {
        Text((rec.title && rec.title.length > 0) ? rec.title : rec.versionName)
          .fontSize(13).fontWeight(500).fontColor(this.theme.textPrimary)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.activityRelativeTime_(rec.startedAt))
          .fontSize(11).fontColor(this.theme.textHint)
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      // 状态徽章
      Text(this.activityStatusLabel_(rec.status))
        .fontSize(11).fontWeight(600)
        .fontColor(this.activityStatusColor_(rec.status))
        .padding({ left: 8, right: 8, top: 3, bottom: 3 })
        .backgroundColor(this.activityStatusBackground_(rec.status))
        .borderRadius(8)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  private avatarLetter(): string {
    if (!this.accountUsername || this.accountUsername.length === 0) return '?'
    return this.accountUsername.charAt(0).toUpperCase()
  }

  private heroVersionText(): string {
    if (this.storeManager && this.managerAction !== 'download' && this.mcVersion.length > 0) return this.mcVersion
    if (this.availableVersions.length === 0) return '未安装'
    return this.mcVersion || '未选择'
  }

  private heroLoaderText(): string {
    if (this.storeManager && this.availableVersions.length === 0) return '版本文件待检查'
    // 与同排图标共用已装类别，重命名不能改变真实加载器或原版子类。
    const label = getInstalledBadgeInfoResolved(this.mcDir, this.mcVersion).displayName
    return label === '原版' ? '原版 Vanilla' : label
  }

  private statusDetailText(): string {
    if (this.storeManager) return this.managerStatus
    if (this.availableVersions.length === 0) return '未安装任何版本 · 点「去下载」新建'
    if (this.mcDownloading) return '版本下载中，启动按钮已禁用'
    if (!this.jdkReady) return 'JDK 未安装 · 启动时可一键下载并安装'
    return '就绪 · JDK ' + this.effectiveJdkVersion + ' 已加载 · ' + this.heroLoaderText()
  }

  private launchButtonText(): string {
    if (this.noVersionInstalled()) return '去下载'
    if (this.isRunning) return '启动中...'
    if (this.mcDownloading) return '正在下载...'
    return '启动游戏'
  }

  /** 是否未安装任何版本（首次使用态：按钮变「去下载」）。 */
  private noVersionInstalled(): boolean {
    return this.availableVersions.length === 0
  }

  /** 按钮是否为「可点/主色」态：无版本(去下载) 或 可启动。 */
  private launchButtonActive(): boolean {
    return this.noVersionInstalled() || this.canLaunch()
  }

  private canLaunch(): boolean {
    // 注意：不再要求 jdkReady——无 JDK 也允许点击进入启动前自检，由自检内联提供
    // 「一同下载 JDK」。真正缺 JDK 的拦截 + 一键下载在 PreLaunchCheckSheet 完成。
    return !this.isRunning && !this.mcDownloading
      && this.availableVersions.length > 0
  }

  /** Quick Stats "已装模组" 数值。0 时显示 "—" 让视觉等同于"暂无"。 */
  private installedModsText(): string {
    if (this.availableVersions.length === 0) return '—'
    if (this.installedModsCount <= 0) return '0'
    return this.installedModsCount.toString()
  }

  /**
   * Quick Stats "上次游戏" 文案。
   *
   * 显示策略（与 PCL2 / HMCL 用户感知接近）：
   *   - 0 / 未来时间   → "—"
   *   - < 1 min        → "刚刚"
   *   - < 60 min       → "Xm 前"
   *   - < 24 h         → "Xh 前"
   *   - < 30 d         → "Xd 前"
   *   - 其它           → "MM-DD"
   *
   * 由 PreferenceManager.lastPlayedAt 在 Index.launchMC 时写入。
   */
  private lastPlayedText(): string {
    if (this.lastPlayedAt <= 0) return '—'
    let diffMs = Date.now() - this.lastPlayedAt
    if (diffMs < 0) return '—'
    let minutes = Math.floor(diffMs / 60000)
    if (minutes < 1) return '刚刚'
    if (minutes < 60) return minutes + 'm'
    let hours = Math.floor(minutes / 60)
    if (hours < 24) return hours + 'h'
    let days = Math.floor(hours / 24)
    if (days < 30) return days + 'd'
    try {
      let d = new Date(this.lastPlayedAt)
      let m = String(d.getMonth() + 1).padStart(2, '0')
      let dd = String(d.getDate()).padStart(2, '0')
      return m + '-' + dd
    } catch (e) {
      return '—'
    }
  }

}
