import { fitPhoneSheet, phoneSheetCard } from 'commons';
import { LauncherSheetLink, trackLauncherSheet } from '../components/LauncherSheetMotion';
import { launcherSheetBody } from '../components/LauncherSheetSurface';
import { readConfirmedSetting } from '../launcherskill/ConfirmedSettings';
import { ProductQaGame } from 'entry/ProductQaGame';
import { LaunchAttemptObserver } from '../runtime/LaunchAttemptObserver';
import { RuntimeAppDependency, RuntimeAppIntent, RuntimeAppIntentResult, RuntimeAppDelivery, RuntimeAppLegacy, JdkExpectedSelection } from 'launch';
import { AnnouncementService } from '../announcements/AnnouncementService';
import { MessageLifecycle } from '../announcements/MessageLifecycle';
import { MessageRule, titleOf, bodyOf } from '../announcements/MessageRules';
import { UpgradeDecision, matchesTarget } from '../announcements/UpgradePolicy';
import { AnnouncementBanner, AnnouncementCard, takeAction } from '../announcements/AnnouncementCard';
import { marketUpgrade } from '../announcements/AnnouncementTransport';
import { LauncherStartupRuntime } from '../runtime/LauncherStartupRuntime';
import { StartupSplash } from '../components/startup/StartupSplash';
import { StartupTargetRect } from '../components/startup/StartupTypes';
import { UiMotion } from '../components/UiMotion';
import { util } from '@kit.ArkTS';
import { DesktopLaunchSnapshot, DesktopLaunchSnapshotRef } from '../runtime/DesktopLaunchSnapshot';
import { GraphicsRecoveryStore } from '../runtime/GraphicsRecoveryStore';
import { GraphicsHistoryStore } from '../runtime/GraphicsHistoryStore';
import { GraphicsRecoveryTicket, GraphicsRecoveryDispatch } from '../runtime/GraphicsRecoveryPolicy';
import { getGraphicsRecoveryOwner } from '../runtime/GraphicsRecoveryOwner';
import { GameLayoutJournal, GameLayoutImportReport } from '../runtime/GameLayoutJournal';
import { SessionRecoveryRuntime } from '../runtime/SessionRecoveryRuntime';
import { GameRunAdmission } from '../runtime/GameRunAdmission';
import { existingGameSessionHost, getGameSessionHost } from '../runtime/GameSessionHost';
import { ledgerManifest } from 'commons';
import { getGameExportCoordinator } from '../export/GameExportCoordinator';
import { canPerformStoreManagerAction, storeManagerAction, storeManagerActionLabel } from '../components/StoreManagerUiPolicy';
import { DiagnosticPolicy } from 'commons';
import { DistributionPolicy } from 'commons';
// 渠道决定更新入口；不能用构建模式推断store与侧载产品。
import { ProductBuildProfile } from 'entry/ProductBuildProfile';
import { SideloadUpdatePageParams, SideloadUpdatePromptCandidate, SideloadUpdatePromptPolicy } from '../sideload/SideloadUpdatePromptPolicy';
/**
 * Index.ets — AMCL 启动器主页面（骨架）
 *
 * 三 Tab 布局：首页 / 下载 / 设置
 * Tab 内容已拆分到 tabs/HomeTab.ets、tabs/DownloadTab.ets、tabs/SettingsTab.ets
 * 本文件仅保留：Tabs 骨架、生命周期、全局状态管理、Sheet 弹窗、业务逻辑方法
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import testNapi from 'libentry.so';
import { router, mediaquery, window, promptAction, SymbolGlyphModifier } from '@kit.ArkUI';
// 鸿蒙官方 HDS 沉浸光感悬浮 dock —— @kit.UIDesignKit
// 文档：https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/ui-design-hds-component-material
import { HdsTabs, HdsTabsController } from '@kit.UIDesignKit';
import { LauncherTabsStyle } from '../components/LauncherTabsStyle';
import { LauncherDockBehavior } from '../components/LauncherDockBehavior';
import { ShoreScene, ShoreInput } from '../components/shore/ShoreScene';
import { launcherDockMargin, shoreMode, ShoreMode, ShoreLayout, ShoreOpening } from '../components/shore/ShorePolicy';
import { MessageCenterContent } from '../components/MessageCenterContent';
import { immersiveLightCapabilities, publishImmersiveLightPreferences,
  effectiveBottomLightMode, immersiveLightStatus } from '../components/ImmersiveLightRuntime';
import { ImmersiveLightPreferences, copyImmersiveLightPreferences } from 'commons';
import { common, Want, ConfigurationConstant, bundleManager } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { JdkManager, JdkStatus, JdkVersionInfo } from 'launch';
import { setJdkDownloadSource, setJdkWebEnabled, RuntimeCatalogRepository, RuntimeBuild,
  RuntimeRefreshResult, runtimeCheckDue, runtimePromptDue } from 'launch';
import { RuntimeDeployer } from 'launch';
import { ThemeColors, ThemeMode, ThemeAccent, ThemeSelection, resolveTheme, resolveIsDark } from 'commons';
import { applyNativeTheme } from '../components/AppTheme';
import { PreferenceManager } from 'feature_system';
import { VersionLaunchOverride } from 'feature_system';
import { normalizeResolutionPreference, resolveResolutionPercent, splitJvmArguments } from 'commons';
import { GameResolutionPreferenceSnapshot } from '../components/GameResolutionSettings';
import { GameStorage, StorageLocation, parseStorageLocation } from 'feature_system';
import { pasteboard } from '@kit.BasicServicesKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { deviceInfo } from '@kit.BasicServicesKit';
// 加速下载（经 AMCL 加速网关）：握手在 ArkTS，URL 改写与每请求签名在 native
import { getRelayClient, generateDeviceId, RelayStatus, relayStatusText } from 'feature_core';
import { ModLoaderType } from 'feature_core';
import { DownloadPhase } from 'feature_core';
import { DownloadFab } from '../components/DownloadFab';
import {
  DownloadFabLayoutPolicy, DownloadFabPosition,
} from '../window/DownloadFabLayoutPolicy';
// v6.5 (2026-05-22)：统一下载任务架构取代双 Sheet
import { DownloadTasksSheet } from '../components/DownloadTasksSheet';
import {
  DownloadTaskRegistry, UnifiedDownloadAdapter, RegistryListener, getDownloadTaskRegistry,
} from 'feature_core';
import { McVersionTask } from 'feature_core';
import { LocalVersionInventory, McVersionService, readLocalVersionInventory, versionInstallNameError } from 'feature_core';
import { ProductQa } from 'entry/ProductQa';
import { LauncherSkillBus, SkillFields } from '../launcherskill/LauncherSkillBus';
import { supportRoute, playerSupportRoute } from '../launcherskill/SupportRoutes';
import { MessageDestination } from '../runtime/MessageDestination';
import { EvidenceChoiceResult } from '../launcherskill/EvidenceChoiceResult';
import { UpdatePackageSelection } from '../launcherskill/UpdatePackageSelection';
import { readSystemBackupStatus } from '../runtime/SystemBackupState';
import { readConfirmedActivityAlert, setActivityStorageAlert, readActivityStorage } from 'commons';
import { ProductQaManagement } from 'entry/ProductQaManagement';
import { LauncherManagementAccess, VersionRenameConfirmation } from '../runtime/LauncherManagementAccess';
import { applyOrphanCleanup, clearOrphanInstances, OrphanCleanupAccess, OrphanCleanupPlan, prepareOrphanCleanup } from '../runtime/OrphanCleanup';
import { claimVersionInstall, newVersionInstallOwner, listMcInstallRecovery, finishCommittedMcInstall } from 'feature_core';
import { ProductQaVersions } from 'entry/ProductQaVersions';
import { LauncherLibrary, LibraryUi } from '../launcherskill/LauncherLibrary';
import { captureFileEntry, FileEntryCheck } from '../launcherskill/SkillFileScope';
import { pickInstalledJdkMajor } from 'commons';
import { ModLoaderManager } from 'feature_core';
import { fabricApiRepository, installerJdkMajor, loadFabricApiIcon, loadFabricApiSelection, panelLoaderTypes, suggestedVersionName } from '../components/VersionInstallOptions';
import { LauncherVersionAccess, VersionCompanionSelection, VersionInstallation, VersionCompanionTask } from '../runtime/LauncherVersionAccess';
import { JdkInstallTask } from 'launch';
// 2026-08-29（JDK 更新系统 / 本地导入）：导入器 + 槽位列表 + 文件选择封装。
import { JdkImporter } from 'launch';
import { SUPPORTED_JDK_VERSIONS, isJdkSlotVersion } from 'commons';
import { GameArchiveIO } from '../components/GameArchiveIO';
// 2026-05-23：Fabric API 伴随下载——需要 ResourceInstallTask + RemoteVersion 类型。
import { ResourceInstallTask } from 'mods';
import { DownloadManager } from 'feature_core';
import { ModInstallTask, ModInstallRequest, ModSourceRouter, ModrinthRepository, CurseForgeRepository,
  ModrinthSourceMode, getModrinthSourceMode, resourceKindToInstallDir, modInstallationActive } from 'mods';
import { RemoteVersion, pickPrimaryFile } from 'mods';
import { ModpackInstallTask } from 'mods';
// 注：ResourceKind 在下面已有 import（line ~43），不在此重复导入。
import {
  UnifiedTaskState, TaskCategory, isActiveState, isTerminalState, UnifiedTaskView,
} from 'feature_core';
// Phase 5.3: 下载历史持久化
import { getDownloadHistoryStore, getTaskActivityOwner, BusinessActivity, BusinessActivityResult } from 'feature_core'
import { ActivityCategory, ActivityStatus, ActivityRecord } from 'feature_core';
// M3：会话快照 —— 错误 Sheet 按 sessionKey 重入
import { resolveSessionSnapshot, readSnapshotLogTail } from '../components/McSessionSnapshot';
// 活动账本（L2-b）：每条活动一份完整、精确归属的日志
import { SessionRecoveryResult, writeSessionRecoveryReceiptAsync } from 'launch';
import {
  LedgerState,
} from 'commons';
// M4/M5：消息中心 + 灵动弹窗
import {
  AppMessage, AppMessageActionType, getAppMessageStore, formatBadge,
} from '../components/AppMessageStore';
import { refreshUnreadCount } from '../components/AppNotifier';
import { DynamicToast } from '../components/DynamicToast';
// Phase 2.3: 元数据 TTL 缓存
import { getMetadataCacheStore } from 'feature_core';
import { setMcSourcePreference } from 'feature_core';
import { VersionConfigPanel } from '../components/VersionConfigPanel';
import { VersionManagerSheet } from '../components/VersionManagerSheet';
import { resolveModrinthSourcePreference, resolveCurseForgeFileSourcePreference } from 'mods';
import { ResourceKind } from 'mods';
import { removeDirRecursive, countFilesWithExtensions, validateVersionName } from 'commons';
import { resolveInstanceGameDir, isIsolatedModpackInstance } from 'commons';
// v6.5：formatBytes 曾迁出 Index；2026-08-08 更新弹窗要显示 HAP 体积（update.json 的
// sizeBytes），重新引入。格式化在宿主做，UpdateDialog 只收预格式化文案。
import { formatBytes } from 'commons';
import { formatError } from 'commons';
import { AppLogger } from 'commons';
import { LogTags } from 'commons';
import { LOG_DOMAIN_UI, LOG_DOMAIN_ACCOUNT, LOG_DOMAIN_DOWNLOAD, LOG_DOMAIN_LAUNCH } from 'commons';
import { DiagnosticBundle, DiagnosticEnv } from 'commons';
import { sanitizeLogForExport, LogExportTarget } from 'commons';
import { JDK_AUTO } from 'commons';
import { APP_VERSION } from 'commons';
import { centerSheetForLayout, sheetWidthForLayout, detailSheetHeightForLayout,
  DEFAULT_PHONE_SHEET_HEIGHT_PERCENT, PHONE_SHEET_HEIGHT_STORAGE_KEY } from 'commons';
import { HomeTab } from './tabs/HomeTab';
import { DownloadTab, RuntimeSlotInventory } from './tabs/DownloadTab';
import { SettingsTab } from './tabs/SettingsTab';
// M2 Phase B：账户系统 UI
import { AccountListSheet } from '../components/AccountListSheet';
// v6 (2026-05-19) — MC 异常退出错误信息 Sheet
import { McErrorSheet } from '../components/McErrorSheet';
import { PreLaunchCheckSheet, VersionRepairRequest } from '../components/PreLaunchCheckSheet';
import { NetworkDiagnosticsSheet } from '../components/NetworkDiagnosticsSheet';
import { SideloadUpdateService } from '../sideload/SideloadUpdateService';
import { UpdatePromptPresenter } from '../components/UpdatePromptPresenter';
import { UpdateDialog, UpdateDialogItem } from '../components/UpdateDialog';
import { UpdateReminderLevel } from '../components/UpdateReminderPolicy';
import { quickConnectivityCheck } from 'feature_core';
import { VersionFileVerifier, VerifyReport } from 'feature_core';
import { RepairTask } from 'feature_core';
import { ForgeRepairTask } from 'feature_core';
import { UpdateChecker, UpdateCheckResult, UpdateManifest } from 'update';
import { getAccountManager, MicrosoftAccount } from 'account';
import { McDiagnosis, SessionMarker, classifyMcError } from 'launch';
import { LaunchCoordinator } from 'launch';
// JDK 可用区间（下限来自游戏纪元、上限实读该版本自带的 ASM）。与路由同源。
import { JdkRange } from 'launch';

import { AppIconName } from 'commons';
import { AppIcon } from '../components/AppIcon';
import { AppRoundIconButton } from '../components/AppRoundIconButton';
import { ImmersiveTitleScaffold } from '../components/ImmersiveTitleScaffold';
import { inferLoaderInfo, resolveInstalledLoaderInfo } from '../components/LoaderCatalog';
import { invalidateInstalledLoaderCache } from 'mods';
// 三层架构重构（执行计划第 0 步）：设备形态 / 响应式断点统一抽象（公共能力层）。
// 经 @Provide 下沉到全应用，供任意产品层 UI @Consume 做手机/平板/PC 分支与响应式布局。
import { DeviceProfile, DeviceForm, Breakpoint } from 'commons';
import { PrivacyConsentDialog } from '../components/PrivacyConsentDialog';
import { ProductInputProfile } from 'entry/ProductInputProfile';
import { ProductLauncherWindowChrome } from 'entry/ProductLauncherWindowChrome';

const TAG = LogTags.PAGE_INDEX


@Entry
@Component
struct Index {
  /** 原生 Sheet 的位移和退出回调按锚点隔离，嵌套时互不抢占。 */
  private tasksSheetMotion_: LauncherSheetLink = {};
  private versionConfigMotion_: LauncherSheetLink = {};
  private versionManagerMotion_: LauncherSheetLink = {};
  private messagesMotion_: LauncherSheetLink = {};
  private accountListSheetMotion_: LauncherSheetLink = {};
  private mcErrorSheetMotion_: LauncherSheetLink = {};
  private netDiagSheetMotion_: LauncherSheetLink = {};
  private preLaunchSheetMotion_: LauncherSheetLink = {};
  private logDialogMotion_: LauncherSheetLink = {};
  /** 只虚化卡片背后的页面，系统弹层中的标题、正文和操作保持清晰。 */
  @StorageProp('launcherLandscapeSheetBlur') private landscapeSheetBlur_: number = 0;
  // ==================== Tab 状态 ====================
  @State @Watch('onHomeTabVisibilityChanged_') currentTab: number = 0
  // 观景和首页概览不是路由。它们先消费返回，切到业务页时自动还原。
  // 页签只持有入口。壁纸的生命期跟随启动器宿主，所有半模态都叠加在同一块纹理之上。
  private shoreInput_: ShoreInput = new ShoreInput()
  // 画廊和首页共用已确认的场景。切换背景保留账号、版本与手动选择的时段。
  @State private shoreBoat_: boolean = false
  @State private shoreLight_: number = 0
  @State private shorePlain_: boolean = false
  @State private shoreAutomatic_: boolean = true
  @State private shoreSaving_: boolean = false
  @State private shoreStill_: boolean = false
  @State private shoreWillow_: boolean = false
  @State private shoreBaseOnly_: boolean = false
  @State private shoreUnavailable_: boolean = false
  @State @Watch('syncDock_') private showMessages_: boolean = false
  @State @Watch('syncDock_') private shoreWatch_: boolean = false
  @State @Watch('syncDock_') private shoreOverview_: boolean = false
  // 只共享吸附终态，便于下载悬浮球避让；不把拖动帧传给页签或场景。
  @State private shoreFolded_: boolean = false
  @State private accountSlim_: boolean = false
  private showAppearanceFirst_: boolean = false
  /** 路由/应用隐藏时与当前Tab共同关闭下载页的自动层级动画，原查询和任务继续保留。 */
  @StorageProp('amclHostPageVisible') @Watch('onHomeTabVisibilityChanged_') private downloadHostVisible_: boolean = true
  /** 首页页签可见事实供本页自动滚动组件使用，避免下载/设置页仍运行首页动画。 */
  private onHomeTabVisibilityChanged_(): void {
    if (this.currentTab !== 0) {
      this.shoreWatch_ = false
      this.shoreOverview_ = false
    }
    AppStorage.setOrCreate<boolean>('amclHomeTabVisible', this.currentTab === 0 && this.startupFinished_
      && AppStorage.get<boolean>('amclHostPageVisible') !== false)
    AppStorage.setOrCreate<boolean>('amclSettingsTabVisible', this.currentTab === 2 && this.startupFinished_
      && AppStorage.get<boolean>('amclHostPageVisible') !== false)
    // 同一个可见性事实也收口加速状态订阅/采样，后台或进入游戏后不能留下轮询。
    this.syncRelayObservation_()
    if (this.dockBehavior_) this.syncDock_()
  }
  /**
   * 下载页二级 Tab 受控导航命令：编码 = dlNavCounter_ × 10 + 目标子页序号。
   * 目标子页：0=版本 / 1=模组 / 2=光影 / 3=资源包 / 4=整合包 / 5=JDK。
   * 由 jumpToDownloadSub() 在切到下载 Tab 的同时 bump，透传给 DownloadTab.navCommand。
   */
  @State dlNavCommand: number = -1
  private dlNavCounter_: number = 0
  // 官方沉浸光感悬浮 dock 专用 controller（HdsTabs 要求同套 controller）
  private tabController: HdsTabsController = new HdsTabsController()
  private dockBehavior_?: LauncherDockBehavior
  // 只有原生控制器接受收展后才切换箭头和防误触层。各子页只上报自己的遮挡状态。
  @State private dockCollapsed_: boolean = false
  private downloadCovered_: boolean = false
  private settingsCovered_: boolean = false

  // ==================== 设备形态 / 响应式（三层架构重构 · 建层）====================
  // 经 @Provide 下沉全应用：deviceForm=出厂形态（选触摸/键鼠范式、product 分支）；
  // appBreakpoint=随窗口宽度变化的响应式断点（选布局列数/侧栏）。
  // 本次仅"建层 + 提供能力"，默认布局不变；后续产品层 UI 按需 @Consume 分支。
  @Provide('deviceForm') deviceForm: DeviceForm = DeviceForm.PHONE
  @Provide('appBreakpoint') appBreakpoint: Breakpoint = Breakpoint.SM

  /** 开屏隐私政策弹窗可见性（上架合规）：首次启动未同意 → true。 */
  @State @Watch('syncDock_') private showPrivacy: boolean = false
  @State private savingPrivacy_: boolean = false;

  // ==================== MC 核心状态 ====================
  @State mcVersion: string = '1.20.4'
  @State mcXmx: number = 0
  // JVM 最大内存滑块上限。默认 8192，aboutToAppear 时设为设备真实物理内存
  // （对齐 256MB），让用户最大可分配到全部物理内存（超 80% 时 UI 会弹风险确认）。
  @State xmxSliderMax: number = 8192
  @State @Watch('syncDock_') isRunning: boolean = false
  @State private canRunGame_: boolean = GameRunAdmission.isAllowed()
  @State private storeManagerAction_: string = 'checking'
  @State private storeManagerStatus_: string = '正在检查版本文件…'
  @State private storeReadyVersions_: string[] = []
  @State @Watch('syncDock_') private storeHasSession_: boolean = false
  private storeCheckGeneration_: number = 0
  private storeCheckSignature_: string = ''
  private storeScanError_: string = ''
  /** 所有产品复用同一导出内存订阅；历史字段名保留，隐藏/销毁时统一解除。 */
  private storeExportUnsubscribe_: (() => void) | null = null
  private pendingRunAdmission_: string = ''
  @State statusMsg: string = ''
  @State availableVersions: string[] = []
  @State orphanVersionDirs: string[] = []

  // ==================== JDK 状态 ====================
  @State jdkReady: boolean = false
  @State jdkExtractProgress: string = ''
  @State jdkVersions: JdkVersionInfo[] = []
  @State jdkDownloadMsg: string = ''
  @State jdkDownloadPercent: number = 0
  /**
   * 本地 JDK 导入进行中。
   * 单独一个标志而不是复用 registry：导入不是下载任务（没有网络、没有分段、不可取消到一半），
   * 硬塞进 registry 会让"取消"这类语义变成谎话。
   */
  @State jdkImporting: boolean = false

  // ==================== 下载状态（v6.5 2026-05-22 重构）====================
  // 所有任务状态（MC 整版 / mod / jdk）现由 DownloadTaskRegistry 管。
  // 以下仅保留 UI 局部 state（FAB 位置 / sheet 可见性 / 监听 tick）。

  // v5.1: FAB 浮动圆位置
  @State fabOffsetX: number = 16    // aboutToAppear 里根据当前窗口 drawableRect 算初始值
  @State fabOffsetY: number = 16
  @State fabViewportWidth: number = 360
  @State fabViewportHeight: number = 800
  /** v6.5：统一任务 sheet 可见性 */
  @State @Watch('syncDock_') showTasksSheet: boolean = false
  @State downloadTaskFocusId: string = ''
  /** v6.5：registry listener tick，每次 registry 变动 +1，driver FAB 计算 fn 重设 */
  @State private tasksRev: number = 0

  // ==================== 设置 ====================
  @State useNewWindow: boolean = false
  /** 保存选择与本进程实际路线分开；修改此值不会让已有 JVM/游戏会话热切换。 */
  @State tabletIndependentGameProcess: boolean = true
  @State tabletProcessSaving: boolean = false
  @State tabletProcessMessage: string = ''
  @State gameKeepScreenOn: boolean = true
  @State gameKeepScreenOnSaving: boolean = false
  @State versionIsolation: boolean = true
  @State virtualMemoryMode: boolean = false
  // 开屏就绪前只持安全占位值。解析出的实际根同时供独立版本设置页使用，权限失效时两页一致回退。
  // 切换由 SettingsTab 处理（权限 + 可选迁移）；这里仅持有当前会话生效值。
  @StorageLink('amclActiveGameStorage') storageLocation: StorageLocation = StorageLocation.SANDBOX
  @State themeMode: ThemeMode = ThemeMode.SYSTEM
  /** 有效预览与持久确认态分开；其他设置的saveAll不能保存这两个临时显示值。 */
  @State themeAccent: ThemeAccent = ThemeAccent.ROSE
  @State confirmedThemeSelection: ThemeSelection = new ThemeSelection()
  @State themeSaving_: boolean = false
  /** 多次即时选择共用偏好队列；计数控制保存反馈，序号防止旧完成覆盖最新显示。 */
  private themeSaveCount_: number = 0
  private themeSaveSequence_: number = 0
  private themePreview_: ThemeSelection | undefined = undefined
  private themeRevisionPending_: boolean = false
  @StorageProp('appThemeRevision') @Watch('onThemeRevision_') appThemeRevision_: number = 0
  /** 全部 Sheet 宿主观察同一确认值；仅在偏好耐久保存成功后发布。 */
  @StorageProp('screenWidthVp') private sheetWindowWidth_: number = 0;
  @StorageProp('screenHeightVp') private sheetWindowHeight_: number = 0;
  @StorageProp('phoneSheetHeightPercent') private phoneSheetHeightPercent_: number = DEFAULT_PHONE_SHEET_HEIGHT_PERCENT
  /** 整组光感配置只发布已确认值；总关闭保留两模块及档位偏好。 */
  @State @Watch('syncDock_') private immersiveLight: ImmersiveLightPreferences = new ImmersiveLightPreferences()
  @State private immersiveLightSaving: boolean = false
  @State private immersiveLightSaveError: string = ''
  private settingsSectionBack_: (() => boolean) | undefined = undefined
  @State systemIsDark: boolean = false
  @State selectedJdkVersion: string = JDK_AUTO
  /** 当前 MC 版本【实际生效】的 JDK 版本（由 updateJdkReadyState 经 LaunchCoordinator.resolveJdk 算出）。
   *  全局选"自动"时这里是真正会用的版本号，供首页 Hero chip 展示，比直接显示 'auto' 更有意义。 */
  @State effectiveJdkVersion: string = '17'
  /** 全局游戏语言（options.txt lang code）。默认简体中文；单版本可在版本详情覆盖。 */
  @State gameLanguage: string = 'zh_cn'
  /** 仅发布已确认的全局 JVM 参数；编辑草稿留在设置页，持久提交成功后才更新此值。 */
  @State private customJvmArgs: string = ''
  /** OHOS XComponent 调度帧率：0 = 自动跟随当前显示刷新率；正值固定 min/max/expected 为该值。 */
  @State ohosFrameRateCap: number = 0
  @State ohosFixedRefreshRate: number = 0
  // P1-MODS §6.4: 模组下载偏好
  @State modSource: string = 'auto'
  @State cacheRemoteMeta: boolean = true
  @State modConcurrentDownloads: number = 3
  /** 加速下载开关（经 AMCL 加速网关；打开后强制官方源、忽略镜像偏好） */
  @State accelDownload: boolean = false
  /** 加速状态：''=连接中，'ok'=就绪，其它=错误原因（展示给用户） */
  @State accelStatus: string = ''
  /** JDK 下载源偏好：'auto'|'github'|'gitee'|'mirror'。同步注入 launch.setJdkDownloadSource。 */
  @State jdkSource: string = 'auto'
  @State jdkChannel: string = 'stable'
  @State jdkWebEnabled: boolean = false
  @State jdkAutoCheck: boolean = true
  @State jdkChecking: boolean = false
  @State jdkHasUpdate: boolean = false
  @State jdkCatalogStatus: string = ''
  private runtimeAutoCheckStarted_: boolean = false
  private pendingRuntimePrompt_: boolean = false
  /** 本会话明确选择暂不游戏后不反复抢焦点；再次启动受影响游戏仍必须提示修复。 */
  private runtimeRequiredDismissed_: boolean = false
  private pendingRuntimePromptManual_: boolean = false
  private pendingRuntimeCheck_: boolean = false
  /** 清单、原始来源代次和手动意图一起排队；展示时不得重新猜测当前全局测试来源。 */
  private pendingAppUpdate_: SideloadUpdatePromptCandidate | null = null
  /** 返回手动更新页后重新采样订阅；旧队列与旧节流不能跨通道。 */
  private shownAppUpdateChannel: string = 'stable'
  /**
   * MC 版本下载源偏好：'auto'|'mirror'|'official'。同步注入 feature_core.setMcSourcePreference。
   * 2026-08-04 新增 —— 在此之前版本下载的源顺序只由 RTT 探测决定，设置页那个开关只管模组。
   */
  @State mcSource: string = 'auto'
  // ==================== Sheet 弹窗状态 ====================
  @State @Watch('syncDock_') showVersionConfig: boolean = false
  @State configGameVersion: string = ''
  /**
   * 选中版本的子类别（从 DownloadTab manifest 推出），透传给 VersionConfigPanel。
   * '' = 未识别，让 VersionConfigPanel fallback 到按 versionId 推断。
   */
  @State configGameCategory: string = ''
  @State @Watch('syncDock_') showLogDialog: boolean = false
  @State launcherLog: string = ''
  @State @Watch('syncDock_') showVersionManager: boolean = false
  /**
   * 导出内容嵌入版本管理 Sheet 后，系统返回、下拉及遮罩关闭也必须经过草稿保护。
   * 回调只在导出组件存活期间注册；普通版本管理仍交给系统原有关闭行为。
   * 这里仅转交交互，不持有导出选择，也不因宿主收起而取消协调器任务。
   */
  private versionExportDismiss_: ((back?: boolean) => void) | undefined = undefined
  // M2 Phase B：账户管理 Sheet
  @State @Watch('syncDock_') showAccountListSheet: boolean = false
  @State private openLoginFirst_: boolean = false
  /** 只消费用户在消息详情主动点按的本机意图。离开消息页后若首页不可用，不在稍后突然唤起授权。 */
  private requestPlayerLogin_(): void {
    if (!this.readyForNotice_() || this.showAccountListSheet || this.showMessages_ ||
      this.updateDialogCtrl_ !== null || this.remoteDialog_ !== null) return;
    const manager = getAccountManager();
    if (!manager.isReady()) { this.safeToast_('正在读取账号，请稍后重试'); return; }
    const current = manager.getAvailableSelection();
    if (current instanceof MicrosoftAccount && !current.requiresSignIn()) return;
    this.showAppearanceFirst_ = false;
    this.openLoginFirst_ = manager.loginMigrationKind() !== 'choose' &&
      !(manager.hasUnavailableAccounts && !current) && !(manager.list().length > 0 && !current);
    this.showAccountListSheet = true;
  }

  private consumeLoginNotice_(): void {
    const at = AppStorage.get<number>('amclPlayerLoginIntent') ?? 0;
    if (!at || !this.readyForNotice_() || this.showMessages_) return;
    AppStorage.setOrCreate<number>('amclPlayerLoginIntent', 0);
    const age = Date.now() - at;
    if (age >= 0 && age < 10000 && getAccountManager().loginMigrationKind()) this.requestPlayerLogin_();
  }
  @State accountUsername: string = '未登录'
  @State accountTypeLabel: string = '点击登录以验证游戏资格'
  /** 当前账户的 MC UUID（36 位 dash 格式）；HomeTab 拼 Crafatar 头像 URL 用。 */
  @State accountUuid: string = ''
  /** 当前账户皮肤 URL（textures.minecraft.net）；HomeTab 头像优先从皮肤本地裁头。 */
  @State accountSkinUrl: string = ''

  // 已装资源管理统一收敛进"版本管理 Sheet"的第三步（同 sheet 横滑），不再单独弹窗。
  // 下面三个 state 作为打开版本管理 sheet 时的"深链初始参数"传给 VersionManagerSheet。
  /** 打开版本管理 sheet 落在哪一步：'list'（默认）/ 'detail' / 'resources' */
  @State versionManagerInitialStep: string = 'list'
  /** 深链目标版本（resources/detail 步用；默认与 mcVersion 同步） */
  @State installedResourcesTargetVersion: string = ''
  /** 深链目标资源类型（resources 步用） */
  @State installedResourcesKind: ResourceKind = ResourceKind.MOD
  /** 当前选中版本的已装模组数（含禁用），由 scanInstalledModsCount() 维护 */
  @State installedModsCount: number = 0
  /** 上次成功启动 MC 的 wall-clock 时间戳（ms），由 launchMC 写入 PreferenceManager 同步 */
  @State lastPlayedAt: number = 0

  // ==================== 系统状态 ====================
  @StorageProp('currentColorMode') @Watch('onColorModeChange') currentColorMode: number = 0
  @State @Watch('syncDock_') isLandscape: boolean = false
  @State theme: ThemeColors = resolveTheme(ThemeMode.SYSTEM, false)
  /** 上次下发给 ApplicationContext 的 colorMode，避免重复 setColorMode 触发多余配置更新。 */
  private lastAppliedColorMode_: number = -999
  @StorageProp('topRectHeight') topSafeHeight: number = 0
  @StorageProp('bottomRectHeight') bottomSafeHeight: number = 0

  // v6.5: 取消对话框 已由 DownloadTasksSheet 内部接管，这里不再需要。

  // ==================== 私有成员 ====================
  // 2026-05-23 API NEXT 迁移：getContext(this) 已弃用（API 18+）。改成从
  // EntryAbility.onCreate 缓存到 AppStorage 的 'uiAbilityContext' 取。
  // 字段初始化时 EntryAbility 已经跑完 onCreate（顺序由 onWindowStageCreate
  // → loadContent 保证），非空断言 ! 安全。详见 docs/guides/api-migration-2026-05.md。
  private context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('uiAbilityContext')!;
  /** 三个业务服务惰性建立，避免目录/偏好同步加载挡住开屏首帧。 */
  private jdkManager_: JdkManager | null = null;
  private launchCoordinator_: LaunchCoordinator | null = null;
  private prefManager_: PreferenceManager | null = null;

  private getJdkManager_(): JdkManager {
    if (this.jdkManager_ === null) this.jdkManager_ = new JdkManager(this.context);
    return this.jdkManager_;
  }
  private getLaunchCoordinator_(): LaunchCoordinator {
    if (this.launchCoordinator_ === null) this.launchCoordinator_ = new LaunchCoordinator(this.getJdkManager_());
    return this.launchCoordinator_;
  }
  private getPrefManager_(): PreferenceManager {
    if (this.prefManager_ === null) this.prefManager_ = new PreferenceManager(this.context);
    return this.prefManager_;
  }
  private landscapeListener: mediaquery.MediaQueryListener | null = null
  /** 启动器主窗口；同时是 FAB 坐标空间与 windowSizeChange 监听的所有者。 */
  private launcherWindow_: window.Window | null = null
  private fabPositionInitialized_: boolean = false
  private rootViewportUpdateTimer_: number = -1
  private launcherWindowSizeListener_: (size: window.Size) => void =
    (size: window.Size): void => {
      this.refreshLauncherViewport_(size.width, size.height)
    }
  private themeInitialized: boolean = false
  @StorageProp('desktopSessionRevision') @Watch('onDesktopSessionChanged') private desktopSessionRevision: number = 0
  @StorageProp('desktopLaunchError') @Watch('onDesktopLaunchError') private desktopLaunchError: string = ''
  @StorageProp('graphicsRecoverySignal') @Watch('onGraphicsRecoverySignal_') private graphicsRecoverySignal_: number = 0
  // 只有当前装载的页面可在父侧完成派发。待处理尝试和启动授权由进程内的原受理者保存。
  private recoveryViewEpoch_: number = 0
  private graphicsPreferenceStamp_(): string {
    const preferences = new PreferenceManager(this.context)
    return GraphicsRecoveryStore.preferenceHash(preferences.graphicsProfile + ':' + preferences.graphicsProfileExplicit
      + ':' + preferences.devRendererOverride + ':' + JSON.stringify(preferences.resolveLaunch(this.mcVersion)))
  }
  /** 复用普通启动上下文，再核对真实游戏目录、有效内存及物理 JDK 槽。票据只保存摘要。 */
  private graphicsLaunchStamp_(gameDir: string, jdk: string, xmx: number): string {
    try {
      const player = getAccountManager().getSelectedForLaunch()
      const root = this.mcRoot()
      const selected = this.getPrefManager_().resolveLaunch(this.mcVersion)
      const resolvedJdk = this.getLaunchCoordinator_().resolveJdk(this.mcVersion, root, selected.jdkVersion, this.selectedJdkVersion)
      if (selected.xmx !== xmx || resolvedJdk !== jdk || !player.id || !player.uuid ||
        resolveInstanceGameDir(root, this.mcVersion, this.versionIsolation) !== gameDir ||
        !ProductInputProfile.selection().isolatedGameProcess) return ''
      const slot = this.getJdkManager_().installedSlotIdentity(resolvedJdk)
      if (!slot) return ''
      return GraphicsRecoveryStore.preferenceHash(JSON.stringify([this.launchScopeKey_(), player.id, player.uuid,
        gameDir, resolvedJdk, slot, String(xmx)]))
    } catch (_) { return '' }
  }

  /** 旧进程退出、同步布局和准备私有快照都可能让出执行权。任何一次重新核对失败都结束自动重试。 */
  private assertGraphicsRetry_(retry: GraphicsRecoveryDispatch): void {
    if (!retry.launchStamp || retry.launchStamp !== this.graphicsLaunchStamp_(
      this.preLaunchGameDir, this.preLaunchJdkVersion, this.preLaunchXmx)) {
      throw new Error('玩家、实例或启动设置已变化，请手动重新启动游戏')
    }
  }

  private onGraphicsRecoverySignal_(): void {
    this.recoverGraphics_().catch((error: Error) => {
      AppLogger.warn(TAG, 'Graphics recovery stopped; original attempt remains in history', error, LOG_DOMAIN_LAUNCH)
      this.safeToast_('图形恢复未能完成：' + error.message)
    })
  }
  /** 入口只提供当前设置和原业务派发。页面被替换后，旧异步结果不能启动另一局。 */
  private async recoverGraphics_(): Promise<void> {
    const epoch = this.recoveryViewEpoch_
    await getGraphicsRecoveryOwner().wake(this.context, {
      current: (): boolean => epoch === this.recoveryViewEpoch_ && this.launcherWorkVisible_ &&
        this.launcherWorkForeground_ && this.launcherInitializationComplete_,
      launchStamp: (ticket: GraphicsRecoveryTicket): string => {
        if (ticket.mcDir !== this.mcRoot() || ticket.version !== this.mcVersion) return ''
        return this.graphicsLaunchStamp_(ticket.gameDir, ticket.jdk, ticket.xmx)
      },
      rejected: (): void => { this.safeToast_('玩家、实例或启动设置已变化，请手动重新启动游戏') },
      dispatch: async (ticket: GraphicsRecoveryTicket, retry: GraphicsRecoveryDispatch, admission: string): Promise<void> => {
        if (epoch !== this.recoveryViewEpoch_) return
        if (this.pendingDesktopSnapshot === ticket.id) {
          DesktopLaunchSnapshot.discard(this.context, ticket.id)
          this.pendingDesktopSnapshot = ''
        }
        this.preLaunchGameDir = ticket.gameDir
        this.preLaunchJdkVersion = ticket.jdk
        this.preLaunchXmx = ticket.xmx
        this.safeToast_('图形初始化失败，正在新进程尝试兼容后端')
        await this.performLaunch(retry, admission)
      }
    })
  }
  @StorageProp('gameLayoutSyncNotice') @Watch('onGameLayoutSyncNotice') private gameLayoutSyncNotice: string = ''
  /** 布局保存的冲突/暂失败不伪装成游戏启动失败；原文保留，用户知道去哪里查看。 */
  private onGameLayoutSyncNotice(): void {
    if (!this.startupFinished_) return;
    if (this.gameLayoutSyncNotice.length === 0) return
    this.safeToast_(this.gameLayoutSyncNotice)
    AppStorage.setOrCreate<string>('gameLayoutSyncNotice', '')
  }
  private onDesktopSessionChanged(): void { this.lastSessionShown = false; this.consumeLastSession() }
  /** 错误通知只负责展示；启动快照由确认撤回的交接或child消费，不凭一条错误通知提前删除。 */
  private onDesktopLaunchError(): void {
    if (!this.startupFinished_) return;
    if (this.desktopLaunchError.length === 0) return
    this.getUIContext().getPromptAction().showToast({ message: this.desktopLaunchError, duration: 3500 })
    AppStorage.setOrCreate<string>('desktopLaunchError', '')
  }
  private lastSessionShown: boolean = false  // SessionMarker Sheet 去重
  /** 恢复串行闸门，防止冷启动/前台两个通知同时为同一活动写历史。 */
  private recoveringSessions_: boolean = false
  /** 页面只拥有结果展示资格；离页后完成的owner恢复仍继续，旧UI回调不得确认展示。 */
  private recoveryPresentationEpoch_: number = 0
  /** 首次可见首页的准入条件：本地初始化与整批历史恢复完成，不能把同步续作留给首次点击。 */
  @State private launcherStartupReady_: boolean = false
  /** 初始化、首页揭示与最终输入资格独立，避免 onFinish 被系统提前触发时越过准备。 */
  @State private launcherInitialized_: boolean = false;
  @State private startupRevealed_: boolean = false;
  @State @Watch('syncDock_') private startupFinished_: boolean = false;
  @State private startupTarget_: StartupTargetRect = new StartupTargetRect();
  @State private startupHomeLaidOut_: boolean = false;
  // 账号尚未回读与确定无皮肤是两种状态。首帧信号只参与本次开场，不提前开放首页业务。
  @State private startupAccountReady_: boolean = false;
  @State private startupSceneReady_: boolean = false;
  @State @Watch('syncDock_') private startupRouteVisible_: boolean = true;
  @State private startupReduced_: boolean = false;
  private startupAlive_: boolean = false;
  private launcherPreparationStarted_: boolean = false;
  @State private launcherInitializationComplete_: boolean = false;
  /** 首次挂载只扫描一次；普通路由返回仍按旧行为刷新。 */
  private startupInitialPageShow_: boolean = true;
  private recoveryPresentationDeferred_: boolean = false;
  private versionScanEpoch_: number = 0;
  /** 库存异步刷新时禁止按上一个存储根的选择派发游戏。 */
  private versionScanPending_: boolean = false;
  /** Sheet 动画完成后的呈现回执，必须与当前会话及页面代次匹配。 */
  private errorSheetVisibleKey_: number = 0;
  private errorSheetVisibleEpoch_: number = -1;
  private errorSheetWaitKey_: number = 0;
  private errorSheetWaitEpoch_: number = 0;
  private errorSheetWait_: ((shown: boolean) => void) | null = null;
  private errorSheetWaitTask_: Promise<boolean> | null = null;
  private errorSheetWaitTimer_: number = -1;

  /** 显示失败、离页或销毁都必须收口 Promise；无法证明呈现就保留恢复义务。 */
  private finishErrorSheetWait_(shown: boolean): void {
    if (this.errorSheetWaitTimer_ >= 0) clearTimeout(this.errorSheetWaitTimer_);
    this.errorSheetWaitTimer_ = -1;
    const finish = this.errorSheetWait_;
    this.errorSheetWait_ = null;
    this.errorSheetWaitTask_ = null;
    if (finish !== null) finish(shown);
  }

  /** SheetOptions.onAppear 在显示动画结束后触发，而非设置 show=true 的时刻。 */
  private recoverySheetOptions_(): SheetOptions {
    const options: SheetOptions = this.adaptiveSheetOptions(this.theme.bgPrimary);
    options.onAppear = (): void => {
      if (!this.startupAlive_ || !this.startupRouteVisible_ || !this.startupFinished_
        || this.errorSheetWaitEpoch_ !== this.recoveryPresentationEpoch_) return;
      this.errorSheetVisibleKey_ = this.mcErrorSessionKey;
      this.errorSheetVisibleEpoch_ = this.recoveryPresentationEpoch_;
      if (this.startupAlive_ && this.startupRouteVisible_ && this.startupFinished_
        && this.errorSheetWaitKey_ === this.mcErrorSessionKey
        && this.errorSheetWaitEpoch_ === this.recoveryPresentationEpoch_) this.finishErrorSheetWait_(true);
    };
    options.onDisappear = (): void => {
      this.errorSheetVisibleKey_ = 0;
      this.finishErrorSheetWait_(false);
      this.resumeRecoveryPresentation_();
      this.onOpenErrorSheetReq();
      this.drainUpdateDialogs_();
    };
    return options;
  }

  /** 同一已显示会话可复用；不同会话必须等上一张 Sheet 关闭，避免覆盖后误 ack。 */
  private waitForErrorSheet_(key: number): Promise<boolean> {
    if (this.startupAlive_ && this.startupRouteVisible_ && this.errorSheetVisibleKey_ === key
      && this.errorSheetVisibleEpoch_ === this.recoveryPresentationEpoch_) return Promise.resolve(true);
    if (this.errorSheetWaitKey_ === key && this.errorSheetWaitTask_ !== null) return this.errorSheetWaitTask_;
    this.finishErrorSheetWait_(false);
    this.errorSheetWaitTask_ = new Promise<boolean>((resolve: (shown: boolean) => void): void => {
      this.errorSheetWaitKey_ = key;
      this.errorSheetWaitEpoch_ = this.recoveryPresentationEpoch_;
      this.errorSheetWait_ = resolve;
      this.errorSheetWaitTimer_ = setTimeout((): void => { this.finishErrorSheetWait_(false); }, 4000);
    });
    return this.errorSheetWaitTask_;
  }

  /** 隐私优先，错误结果逐张展示；原件只在匹配的实际呈现之后才确认。 */
  private resumeRecoveryPresentation_(): void {
    if (!this.startupFinished_ || !this.startupRouteVisible_ || this.showPrivacy || this.showMcErrorSheet
      || this.recoveringSessions_) return;
    if (this.recoveryPresentationDeferred_) {
      this.recoveryPresentationDeferred_ = false;
      this.lastSessionShown = false;
      this.consumeLastSession();
    }
  }

  /** 收到真实窗口内品牌矩形后才允许归位；页面尺寸变化沿用同一启动轮次。 */
  private onStartupTarget_(rect: StartupTargetRect): void {
    if (!this.startupAlive_) return;
    this.startupTarget_ = rect;
    if (rect.valid) this.startupHomeLaidOut_ = true;
  }

  /** 退场时显示首页但保留输入遮挡，header 图像由飞行斧占位。 */
  private revealStartupHome_(): void {
    if (!this.startupAlive_ || !this.launcherStartupReady_ || !this.startupHomeLaidOut_) return;
    AppLogger.info(TAG, 'Launcher splash reveal; sceneReady=' + this.startupSceneReady_ +
      ' unavailable=' + this.shoreUnavailable_, LOG_DOMAIN_UI);
    this.startupRevealed_ = true;
  }

  /** 最后一帧才交还原图、触控与可见事实；自动弹窗和外部导入从这里排队交接。 */
  private finishStartup_(): void {
    if (!this.startupAlive_ || this.startupFinished_ || !this.launcherStartupReady_) return;
    this.startupRevealed_ = true;
    this.startupFinished_ = true;
    this.onHomeTabVisibilityChanged_();
    this.resumeRecoveryPresentation_();
    this.onDesktopLaunchError();
    this.onGameLayoutSyncNotice();
    if (AppStorage.get<boolean>('amclSideloadUpdateCompleted') === true) {
      AppStorage.setOrCreate<boolean>('amclSideloadUpdateCompleted', false);
      this.safeToast_('AMCL 已更新完成');
    }
    // AppStorage仅提示UI；每次冷首页都可从原事务恢复必要收尾及已经耐久确认的JDK意图。
    this.markRuntimeAppVerified_();
    this.onOpenErrorSheetReq();
    this.onPendingToast();
    this.onOpenNetDiagReq();
    this.tryConsumeLayoutImport();
    this.drainUpdateDialogs_();
    this.showUpdateRecovery_();
    this.remoteWake_();
    AppLogger.info(TAG, 'Launcher splash handoff completed; home input enabled', LOG_DOMAIN_UI);
  }
  /** 基础启动失败保留准备页；历史诊断另行推进。 */
  @State private launcherStartupFailed_: boolean = false
  /** 只等待现有本地存储/账户初始化，联网更新与目录请求不阻止应用进入首页。 */
  private launcherStartupJobs_: Promise<void>[] = []
  /** 上一次诊断恢复错误仅供单项重试与状态查询。 */
  private sessionRecoveryError_: Error | null = null
  /** 组件销毁或重试会推进代次，旧异步回调不能开放已退出的页面。 */
  private launcherStartupAttempt_: number = 0

  // v6.5: 统一任务 registry + listener
  private registry: DownloadTaskRegistry = getDownloadTaskRegistry();
  private registryListener: RegistryListener = (progressOnly?: boolean): void => {
    // 进度不改变任务清单、版本和退出状态。保留浮钮百分比刷新，避免每帧触发业务扫描和商店准入检查。
    if (progressOnly) {
      if (this.launcherWorkVisible_ && this.launcherWorkForeground_) this.tasksRev++
      else this.tasksProjectionDirty_ = true
      return
    }
    this.onRegistryChanged_();
  };
  /** 本页生命周期与Ability前台共同决定视觉/网络观察资格，不能仅凭组件尚存活。 */
  private launcherWorkVisible_: boolean = false
  @StorageProp('appInForeground') @Watch('onLauncherWorkVisibilityChanged_')
  private launcherWorkForeground_: boolean = false
  private tasksProjectionDirty_: boolean = false

  /** 业务终态/活动封账始终处理；隐藏页的每次进度事件只记一次待投影标记。 */
  private onRegistryChanged_(): void {
    if (this.launcherWorkVisible_ && this.launcherWorkForeground_) this.tasksRev++
    else this.tasksProjectionDirty_ = true
    this.syncStatusFromRegistry_()
    this.refreshStoreManager_()
  }

  /** 前台或页面边沿停止自动网络复检，返回后合并刷新视觉投影，不补跑历史定时tick。 */
  private onLauncherWorkVisibilityChanged_(): void {
    if (!this.launcherInitialized_) return;
    if (this.dockBehavior_) this.syncDock_()
    if (!this.launcherWorkVisible_ || !this.launcherWorkForeground_) {
      this.remoteStop_();
      this.netCheckEpoch_++
      this.stopNetRecheck_()
      return
    }
    this.remoteWake_();
    // 页面先可见、Ability 后回前台时也必须重新核验原请求，不能只有单一信号来源。
    this.onGraphicsRecoverySignal_()
    if (this.tasksProjectionDirty_) {
      this.tasksProjectionDirty_ = false
      this.tasksRev++
    }
    if (this.netInitialCheckPending_) this.runNetCheck_(true)
    this.onNetBannerChange()
  }

  /** 最近活动记录（活动时间线 · 阶段4）：传给 HomeTab 最近活动卡展示，最新在前。 */
  @State recentActivities: ActivityRecord[] = []
  @State @Watch('syncDock_') showMcErrorSheet: boolean = false

  /** 当前 Sheet 展示的会话主键（= ActivityRecord.startedAt）；0 = 无。 */
  @State private mcErrorSessionKey: number = 0
  /** 分类、技术原文和处理目标来自同一条活动；用户当前选中的版本可能已经改变。 */
  @State private mcErrorDiagnosis: McDiagnosis = classifyMcError('', '', '')
  @State private mcErrorVersion: string = ''
  @State private mcErrorLogTail: string = ''
  private mcErrorRoot_: string = ''
  /** 设置页可晚于这次导航挂载，由设置页在可见时消费一次内存定位。 */
  @State private openMemoryRequested: boolean = false
  /** 其它页面把 sessionKey 写进这里请求打开错误 Sheet（活动记录「查看详情」/ 消息中心 / 通知）。 */
  @StorageLink('amcl_open_error_sheet_session') @Watch('onOpenErrorSheetReq')
  openErrorSheetSession: number = 0

  // M4/M5 — 消息中心与灵动弹窗
  /** 未读消息数（驱动铃铛角标）。由 AppNotifier 写入 AppStorage。 */
  @StorageLink('amcl_message_unread') unreadCount: number = 0
  /** 待展示的灵动弹窗消息 id（前台收到消息时由 AppNotifier 写入）。 */
  @StorageLink('amcl_pending_toast_msg_id') @Watch('onPendingToast') pendingToastMsgId: string = ''
  @State private toastVisible: boolean = false
  @State private toastTitle: string = ''
  @State private toastBody: string = ''
  /** 弹窗点击后要打开的会话；0 = 无动作。 */
  private toastSessionKey: number = 0
  private toastMsgId: string = ''
  private toastMessage_: AppMessage | undefined = undefined;

  // 「打开方式」导入布局：EntryAbility 在冷/热启动收到 .json viewData Want 时写入本 key。
  // 冷启动由 onPageShow 消费（初值），热启动由 @Watch 消费（app 已在前台时点文件）。
  @StorageLink('pendingLayoutImportUri') @Watch('onPendingLayoutImport') pendingLayoutImportUri: string = ''
  private layoutImportOpening_: boolean = false

  // 网络诊断（2026-07-04）：顶部「网络异常」横幅 + 网络环境检测 Sheet。
  // 横幅可见性/文案放 AppStorage，供任意页面（模组/版本/JDK 下载失败处）触发。
  @StorageLink('amcl_net_banner_visible') @Watch('onNetBannerChange') netBannerVisible: boolean = false
  @StorageLink('amcl_net_banner_text') netBannerText: string = '网络连接异常，部分功能可能不可用'
  @State @Watch('syncDock_') showNetDiagSheet: boolean = false
  // 其它页面把此 nonce 置为时间戳即可请求打开诊断 Sheet（@Watch 触发）。
  @StorageLink('amcl_open_netdiag_nonce') @Watch('onOpenNetDiagReq') openNetDiagNonce: number = 0
  // 横幅显示时的周期性复检定时器（网络恢复后自动隐藏横幅）。-1 = 未运行。
  private netRecheckTimer: number = -1
  /** 请求不重叠；离页代次使旧结果失效。初次检查可延后到真实可见时执行。 */
  private netCheckBusy_: boolean = false
  private netCheckEpoch_: number = 0
  private netInitialCheckPending_: boolean = false

  // 启动前硬校验 Sheet（JIT / 运行时环境 / 版本文件完整性）。
  // launchMC 点击后先弹此 Sheet 校验，三项全通过才 doLaunchAfterChecks 真正创建 JVM。
  @State @Watch('syncDock_') private showPreLaunchSheet: boolean = false
  @State private preLaunchGameDir: string = ''
  @State private preLaunchJdkVersion: string = ''
  /**
   * 启动前 JDK 校验用的**可用区间**（下限来自游戏纪元、上限实读该版本自带的 ASM）。
   * 与 JDK 路由同源；区间内任何已装 JDK 都能启动，纪元理想只是推荐（施工记录 §S12）。
   */
  @State private preLaunchJdkRange: JdkRange = { minMajor: 0, maxMajor: 0, preferredJdk: '',
    ceilingSource: 'none', ceilingEvidence: '', generation: '', displayName: '' }
  @State private preLaunchXmx: number = 0

  /** 检查更新红点：目标满足code/发行名/通道准入时为true，升级后同code的旧预览也会清除。 */
  @State private updateDot: boolean = false

  /**
   * 更新弹窗控制器。每次弹之前重建（内容随 manifest 变化，@CustomDialog 的入参在
   * 构造时固化），持有引用只为让实例活到弹窗关闭。
   */
  private exitPresentedUpdate: () => boolean = (): boolean => true
  // 远程消息只属于真实可见的启动器首页。打开计数和持久规则由进程唯一服务持有。
  private announcements_: AnnouncementService = AnnouncementService.shared();
  private remoteOwner_:string='message-'+util.generateRandomUUID();
  private remoteTimer_:number=-1;
  private remoteRefreshAt_:number=0;
  private shownUpdateKey_:string='';
  private shownUpdateRequired_:boolean=false;
  private remoteEligibleAt_:number=0;
  private remoteQueued_:string='';
  private remoteDialog_:CustomDialogController|null=null;
  private remoteDecision_:UpgradeDecision|null=null;
  private remoteDisplayed_:MessageRule|null=null;
  @State private remoteBanner_:MessageRule|null=null;
  private remoteBannerUntil_:number=0;

  private readyForNotice_():boolean {
    return this.startupAlive_ && this.startupFinished_ && this.startupRouteVisible_ && this.launcherWorkForeground_ &&
      this.launcherWorkVisible_ && !this.showPrivacy && !this.isRunning && !this.storeHasSession_ && !this.desktopPreparing &&
      !this.launchDispatching_ && existingGameSessionHost()?.isRunning()!==true;
  }
  private idleForNotice_():boolean {
    return this.readyForNotice_() && this.versionActionBlock_()==='' && this.currentTab===0 && !this.shoreWatch_ &&
      !this.shoreOverview_ && !this.recoveringSessions_ && !this.recoveryPresentationDeferred_ && !this.toastVisible &&
      !this.pendingAppUpdate_ && !this.pendingRuntimePrompt_ && !this.showPreLaunchSheet && !this.showVerifyOverlay &&
      !this.registry.listAll().some(view=>!isTerminalState(view.state));
  }
  private remoteStop_():void {
    if(this.remoteTimer_>=0)clearTimeout(this.remoteTimer_);
    this.remoteTimer_=-1;this.remoteEligibleAt_=0;this.remoteQueued_='';this.remoteBanner_=null;
    // 打开独立消息页只停止首页展示，手动刷新仍可在前台执行。
    this.announcements_.setPaused(this.isRunning || this.desktopPreparing || this.storeHasSession_ ||
      this.launchDispatching_ || existingGameSessionHost()?.isRunning()===true);
    this.closeRemote_();
  }
  private remoteWake_():void {
    if(!this.readyForNotice_())return;
    try{
      if(getAccountManager().isReady())this.announcements_.syncLoginReminder(getAccountManager().loginMigrationKind());
      const fresh=this.announcements_.enter(this.context,false);
      this.consumeLoginNotice_();
      if(fresh){this.remoteRefreshAt_=0;this.gameLaunchedThisSession=false;this.shownUpdateKey_='';this.shownUpdateRequired_=false;}
      this.remoteLater_(350);
    }catch(_){ /* 存储不可用不改变原本启动器的就绪条件。 */ }
  }
  private remoteLater_(delay:number):void {
    if(this.remoteTimer_>=0)clearTimeout(this.remoteTimer_);
    this.remoteTimer_=-1;
    if(!this.readyForNotice_())return;
    this.remoteTimer_=setTimeout(():void=>{
      this.remoteTimer_=-1;
      try{this.remoteStep_();}catch(_){this.remoteLater_(30000);}
    },delay);
  }
  private remoteStep_():void {
    if(!this.readyForNotice_()){this.remoteStop_();return;}
    const now=Date.now();
    if(now>=this.remoteRefreshAt_ || this.remoteRefreshAt_-now>60000){
      this.remoteRefreshAt_=now+60000;
      this.announcements_.refresh(false).catch(()=>{}).finally(():void=>{
        if(this.readyForNotice_())this.remoteLater_(300);
      });
    }
    if(this.remoteDialog_!==null){
      if(this.remoteDecision_!==null&&!this.announcements_.upgrade.stillCurrent(this.remoteDecision_,now) ||
        this.remoteDisplayed_!==null&&!this.announcements_.same(this.remoteDisplayed_))this.closeRemote_();
      this.remoteLater_(3000);return;
    }
    if(!this.idleForNotice_()){
      this.remoteEligibleAt_=0;this.remoteBanner_=null;this.remoteLater_(3000);return;
    }
    const upgrade=this.announcements_.upgrade;
    const decision=upgrade.active(now);
    if(decision&&decision.manifest)this.updateDot=true;
    if(decision&&upgrade.shouldAlert(now)&&!this.gameLaunchedThisSession){
      this.remoteBanner_=null;
      // 即使更新检查先完成，匹配原件也不连弹两张发现卡。真正点击启动时仍强制核验。
      if(decision.manifest&&this.shownUpdateKey_===UpdateChecker.targetKey(decision.manifest,ProductBuildProfile.product)&&
        (!decision.required(now)||this.shownUpdateRequired_)){
        upgrade.acknowledge(decision);
      }else this.openUpgradeRequirement_(decision,decision.required(now));
      this.remoteLater_(3000);return;
    }
    if(this.remoteBanner_){
      if(now>=this.remoteBannerUntil_||!this.announcements_.same(this.remoteBanner_))this.remoteBanner_=null;
      this.remoteLater_(this.remoteBanner_?1200:15000);return;
    }
    const item=this.announcements_.next();
    if(!item||this.gameLaunchedThisSession){this.remoteLater_(15000);return;}
    if(this.remoteQueued_!==item.id||!this.remoteEligibleAt_){
      this.remoteQueued_=item.id;this.remoteEligibleAt_=now+item.delay*1000;
    }
    if(this.remoteEligibleAt_>now){this.remoteLater_(Math.min(this.remoteEligibleAt_-now,1000));return;}
    if(item.style==='dialog')this.openRemote_(item,null,true);
    else{this.remoteBanner_=item;this.remoteBannerUntil_=item.style==='toast'?now+6000:Number.MAX_SAFE_INTEGER;}
    this.remoteLater_(1200);
  }
  /** 侧载产品直接复用原更新面板及其签名、安装、退出保护。商店只能交给市场。 */
  private openUpgradeRequirement_(decision:UpgradeDecision,manual:boolean):void {
    if(decision.manifest&&!ProductBuildProfile.storeChannel)this.showUpdateDialog(decision.manifest,manual);
    else if(ProductBuildProfile.storeChannel)this.openRemote_(null,decision,!manual);
  }
  /** 页面和更新提示共用一个展示席位。只有实际出现的面板才消耗次数。 */
  private openRemote_(item:MessageRule|null,decision:UpgradeDecision|null,automatic:boolean):void {
    if(this.remoteDialog_!==null || (!item&&!decision) || !this.readyForNotice_() || this.updateDialogCtrl_!==null ||
      !UpdatePromptPresenter.claim(this.remoteOwner_))return;
    this.remoteDecision_=decision;this.remoteDisplayed_=item;this.remoteBanner_=null;
    try{
      const controller=new CustomDialogController({
        builder:AnnouncementCard({item:item??new MessageRule(),upgrade:decision,theme:this.theme,en:this.announcements_.english(),
          onChoice:(choice:string):void=>{this.remoteChoice_(choice);}}),
        customStyle:true,alignment:DialogAlignment.Center,autoCancel:!decision?.required(Date.now()),
        onWillDismiss:(event:DismissDialogAction):void=>{if(!decision?.required(Date.now()))event.dismiss();},
        onWillAppear:():void=>{this.dockBehavior_?.dialog(true);},
        onDidAppear:():void=>{
          if(this.remoteDialog_!==controller)return;
          try{
            if(decision){this.announcements_.upgrade.acknowledge(decision);this.announcements_.suppress();}
            if(item&&automatic&&!this.announcements_.visible(item))this.closeRemote_();
          }catch(_){this.closeRemote_();}
        },
        onDidDisappear:():void=>{this.dockBehavior_?.dialog(false);if(this.remoteDialog_===controller)this.releaseRemote_();}
      });
      this.remoteDialog_=controller;controller.open();
    }catch(_){this.releaseRemote_();}
  }
  private releaseRemote_():void {
    this.remoteDialog_=null;this.remoteDecision_=null;this.remoteDisplayed_=null;
    UpdatePromptPresenter.release(this.remoteOwner_);
  }
  private closeRemote_():void {
    const controller=this.remoteDialog_;
    if(!controller)return;
    this.releaseRemote_();
    try{controller.close();}catch(_){}
  }
  private async remoteChoice_(choice:string):Promise<void>{
    const decision=this.remoteDecision_,item=this.remoteDisplayed_;
    this.closeRemote_();
    try{
      if(decision&&choice==='primary'){
        if(!this.announcements_.upgrade.stillCurrent(decision,Date.now())){this.safeToast_('更新要求已变化，请重新检查');return;}
        if(ProductBuildProfile.storeChannel){
          if(!await marketUpgrade(this.context,decision.rule.storeCode,true))this.safeToast_('应用市场暂无合适的更新');
        }else if(decision.manifest && decision.channel===this.getPrefManager_().appUpdateChannel){
          this.showUpdateDialog(decision.manifest,true);
        }
      }else if(item){
        if(choice==='primary'&&item.action==='microsoftLogin'){
          if(!this.announcements_.same(item)||!getAccountManager().loginMigrationKind())return;
          // 标读失败不阻断玩家主动登录。等待期间若已切换账号或撤回，不能重新打开窗口。
          try{await this.announcements_.act(item,choice);}catch(_){}
          if(this.announcements_.same(item)&&getAccountManager().loginMigrationKind())this.requestPlayerLogin_();
          return;
        }
        if(choice==='primary'&&!await takeAction(this.context,this.getUIContext(),item)){this.safeToast_('消息已失效或目标暂不可用');return;}
        await this.announcements_.act(item,choice);
      }
    }catch(_){this.safeToast_('操作暂未完成，请在消息中心重试');}
  }

  private updatePresenterOwner: string = 'index-' + util.generateRandomUUID()
  private updateDialogCtrl_: CustomDialogController | null = null

  /**
   * 本次 app 会话（进程）是否已点击过「启动游戏」。
   * 已启动游戏后，自动检查更新即使发现新版也只刷红点、不弹提示框，避免打扰游戏体验。
   * 进程级标志（非 @State，不参与渲染），随进程销毁自然重置。
   */
  private gameLaunchedThisSession: boolean = false

  /** aboutToAppear 可能在同一进程重复进入；自动更新检查每个进程最多启动一次。 */
  @StorageProp('amclSideloadUpdateAttentionRevision') @Watch('onUpdateAttentionChanged_') private updateAttentionRevision_: number = 0
  @StorageProp('amclSideloadUpdateCompleted') @Watch('onUpdateCompleted_') private updateCompleted_: boolean = false
  private onUpdateAttentionChanged_(): void {
    this.recoveryPromptShown = false; this.showUpdateRecovery_()
  }
  private onUpdateCompleted_(): void {
    if (this.startupFinished_ && this.updateCompleted_ && AppStorage.get<boolean>('amclHostPageVisible') === true) {
      AppStorage.setOrCreate<boolean>('amclSideloadUpdateCompleted', false)
      this.getUIContext().getPromptAction().showToast({ message: 'AMCL 已更新完成' })
      this.markRuntimeAppVerified_();
    }
  }
  private recoveryPromptShown: boolean = false
  private autoUpdateCheckStarted: boolean = false
  /** 新签名器不依赖 JDK。旧事务或 App/JDK 联合计划仍可能需要运行时修复，直接定位下载页对应分类。 */
  @StorageProp('amclUpdateOpenSettings') @Watch('onUpdateOpenSettings_') private updateOpenSettings_: number = 0
  // 更新服务独立于本页面封账；成功/失败/取消都刷新最近活动，不能只等待路由再次显示。
  @StorageProp('amclUpdateActivityRevision') @Watch('refreshRecentActivities_') private updateActivityRevision_: number = 0
  /** 普通任务只在耐久开账/封账边沿刷新历史，进度tick不再承担存储事务。 */
  @StorageProp('amclTaskActivityRevision') @Watch('refreshRecentActivities_') private taskActivityRevision_: number = 0
  private onUpdateOpenSettings_(): void { this.jumpToDownloadSub(5); }
  @StorageProp('amclUpdateRecoveryRequested') @Watch('onUpdateRecoveryRequested_') private updateRecoveryRequested_: number = 0
  private handledUpdateRecovery_: number = 0
  private onUpdateRecoveryRequested_(): void {
    if (AppStorage.get<boolean>('amclHostPageVisible') !== true || this.updateRecoveryRequested_ === this.handledUpdateRecovery_) return
    this.handledUpdateRecovery_ = this.updateRecoveryRequested_; this.checkForUpdate()
  }

  // 版本文件全量校验（SHA1）覆盖层：版本详情手动触发，跑 VersionFileVerifier.verifyAll。
  @State @Watch('syncDock_') private showVerifyOverlay: boolean = false
  @State private verifyRunning: boolean = false       // true=校验中（显示进度），false=已出结果
  @State private verifyTitle: string = ''             // 校验的版本 id
  @State private verifyText: string = ''              // 进度文案 / 结果摘要
  @State private verifyProblemCount: number = 0       // 缺失+损坏总数（>0 才显示"重新下载"按钮）

  // ==================== 生命周期 ====================

  /**
   * 应用一次窗口内 viewport（vp），并把 FAB 重排回当前窗口可见区。
   *
   * 这里不读 display：PC 浮动窗口与物理屏幕不是同一个坐标空间。
   */
  private applyLauncherViewportVp_(viewportWidth: number, viewportHeight: number): void {
    if (!Number.isFinite(viewportWidth) || !Number.isFinite(viewportHeight) ||
        viewportWidth <= 0 || viewportHeight <= 0) return

    let position: DownloadFabPosition
    if (this.fabPositionInitialized_) {
      position = DownloadFabLayoutPolicy.reflow(
        this.fabOffsetX, this.fabOffsetY,
        this.fabViewportWidth, this.fabViewportHeight,
        viewportWidth, viewportHeight,
        this.bottomSafeHeight)
    } else {
      position = DownloadFabLayoutPolicy.initial(
        viewportWidth, viewportHeight, this.bottomSafeHeight)
      this.fabPositionInitialized_ = true
    }

    this.fabViewportWidth = viewportWidth
    this.fabViewportHeight = viewportHeight
    this.fabOffsetX = position.x
    this.fabOffsetY = position.y
    this.isLandscape = viewportWidth > viewportHeight
    this.appBreakpoint = DeviceProfile.breakpointOf(viewportWidth)
  }

  /**
   * 读取当前窗口可绘制区域。drawableRect 是 ArkUI 内容坐标；回调 size 只作平台异常兜底。
   */
  private refreshLauncherViewport_(fallbackWidthPx: number, fallbackHeightPx: number): void {
    let widthPx: number = fallbackWidthPx
    let heightPx: number = fallbackHeightPx
    if (this.launcherWindow_ !== null) {
      try {
        const properties: window.WindowProperties =
          this.launcherWindow_.getWindowProperties()
        const rect: window.Rect = properties.drawableRect
        if (rect.width > 0 && rect.height > 0) {
          widthPx = rect.width
          heightPx = rect.height
        } else if (properties.windowRect.width > 0 && properties.windowRect.height > 0) {
          widthPx = properties.windowRect.width
          heightPx = properties.windowRect.height
        }
      } catch (e) { /* 窗口切换瞬间允许回退到 windowSizeChange 的 size */ }
    }
    if (widthPx <= 0 || heightPx <= 0) return
    const uiCtx = this.getUIContext()
    this.applyLauncherViewportVp_(uiCtx.px2vp(widthPx), uiCtx.px2vp(heightPx))
  }

  /**
   * 根 Stack 的布局尺寸是首帧最终兜底，也是 drawableRect 与真实 ArkUI 内容区的交叉校验。
   * 延后一帧写 @State，避免在 onSizeChange 的同步布局阶段把坐标更新卷入其它动画闭包。
   */
  private queueRootViewportUpdate_(viewportWidth: number, viewportHeight: number): void {
    if (!Number.isFinite(viewportWidth) || !Number.isFinite(viewportHeight) ||
        viewportWidth <= 0 || viewportHeight <= 0) return
    if (this.rootViewportUpdateTimer_ >= 0) {
      clearTimeout(this.rootViewportUpdateTimer_)
    }
    this.rootViewportUpdateTimer_ = setTimeout(() => {
      this.rootViewportUpdateTimer_ = -1
      this.applyLauncherViewportVp_(viewportWidth, viewportHeight)
    }, 0)
  }

  /**
   * 首次出现只确定主题。仅读新主题键与旧明暗兼容键，不执行loadAll、JDK检查或整棵首页构建；
   * 真正业务准备由开屏提交空背景并开始入场后触发。系统启动窗不能预读私有主题。
   */
  /** Skill 仅向活着的启动器及合法前台页面投递。隐私门未完成时只允许询问状态。 */
  private bindLayoutSkill_(): void {
    LauncherSkillBus.bindOpener('layouts', this, (): boolean => {
      if (this.versionActionBlock_() !== '' || !GameRunAdmission.isAllowed() || !ProductInputProfile.supportsTouchLayouts()) return false;
      this.getUIContext().getRouter().pushUrl({ url:'pages/LayoutListPage' }).catch((): void => {});
      return true;
    });
  }

  private bindShellSkills_(): void {
    LauncherSkillBus.attach(this, (domain: string, method: string): boolean => {
      if (!this.startupAlive_) return false;
      // 系统选择器可能暂占前台；仍允许按原引用读取内存回执，无需导航或执行新的业务。
      if (domain === 'handoffReceipt' && method === 'getLauncherHandoff') return true;
      // 原 HAP 选择器可能占用系统前台，只读回执沿用渠道及隐私准入，不依赖调用时的路由。
      if (domain === 'updatePackageReceipt' && method === 'readUpdatePackageSelection') {
        return !DistributionPolicy.isStore() && this.launcherInitializationComplete_ && this.startupFinished_ && !this.showPrivacy;
      }
      if (AppStorage.get<boolean>('appInForeground') !== true) return false;
      if (domain === 'shell' && (method === 'getLauncherState' || method === 'retryLauncherInitialization')) {
        return this.startupRouteVisible_;
      }
      if (domain === 'policy' && method === 'readLocalPolicy' && this.showPrivacy) return DistributionPolicy.isStore();
      return this.launcherInitializationComplete_ && this.startupFinished_ && !this.showPrivacy;
    }, (): string => util.generateRandomUUID());
    this.bindLayoutSkill_();
    LauncherSkillBus.bind('updatePackageReceipt', this, async (_method: string, args: SkillFields): Promise<SkillFields> =>
      UpdatePackageSelection.read(this.context.filesDir, args));
    LauncherSkillBus.bind('evidenceReceipt',this,async (_method: string,args: SkillFields): Promise<SkillFields> =>
      EvidenceChoiceResult.read(args));
    LauncherSkillBus.bind('shell', this, (method: string, args: SkillFields): Promise<SkillFields> =>
      this.shellOperation_(method, args), (): boolean => this.startupRouteVisible_);
    for (const domain of ['messages', 'about', 'changelog', 'activity', 'shares', 'policy', 'accounts']) {
      LauncherSkillBus.bindOpener(domain, this, (method: string, args: SkillFields): boolean => {
        const readingConsent = domain === 'policy' && method === 'readLocalPolicy' && args['policy'] === 'privacy' &&
          this.showPrivacy && this.startupRouteVisible_ && DistributionPolicy.isStore();
        if (!readingConsent && this.versionActionBlock_() !== '') return false;
        if (domain === 'accounts') { this.showAccountListSheet = true; return true; }
        const route = supportRoute(domain, args);
        if (!route) return false;
        this.getUIContext().getRouter().pushUrl(route).catch((): void => {});
        return true;
      });
    }
  }

  private async shellOperation_(method: string, args: SkillFields): Promise<SkillFields> {
    if (method === 'getLauncherState' || method === 'retryLauncherInitialization') {
      if (method === 'retryLauncherInitialization' && !this.showPrivacy) {
        if (this.launcherStartupFailed_) this.retryStartup_();
        else if (this.sessionRecoveryError_ !== null) this.consumeLastSession();
      }
      const consent = this.launcherInitializationComplete_ ? this.getPrefManager_().readPrivacyConsent() : undefined;
      const state: SkillFields = { 'state': this.showPrivacy ? 'needsUser' : (this.launcherStartupFailed_ ? 'failed' :
        (this.startupFinished_ && this.launcherInitializationComplete_ ? 'ready' : 'initializing')),
        'privacyPending': this.showPrivacy, 'privacyRequired': DistributionPolicy.requiresPrivacyConsent(),
        'privacyDecision': !DistributionPolicy.requiresPrivacyConsent() ? 'notRequired' : (consent === undefined ? 'unknown' : (consent ? 'agreed' : 'pending')),
        'initialized': this.launcherInitializationComplete_,
        'recoveryState': this.recoveringSessions_ ? 'recovering' : (this.sessionRecoveryError_ === null ? 'idle' : 'deferred'),
        'product': ProductBuildProfile.product };
      if (consent !== undefined) state['privacyAgreed'] = consent;
      return state;
    }
    if (method === 'readLauncherDiagnostics' && (this.showLogDialog || this.versionActionBlock_() === '')) {
      const summary = this.launcherDiagnosticSummary_();
      return { 'state':'ready', 'version':this.appVersionLabel(), 'summaryCharacters':summary.length,
        'logPanelVisible':this.showLogDialog };
    }
    if (this.versionActionBlock_() !== '') return { 'state': 'unavailable', 'reason': 'launcherNotInteractive' };
    if (method === 'readSystemBackupStatus') return readSystemBackupStatus(this.context.cacheDir);
    if (method === 'readHomeNotification' || method === 'actOnHomeNotification') {
      if (method === 'actOnHomeNotification') {
        if (!this.toastVisible || !this.toastMsgId || args['messageId'] !== this.toastMsgId) {
          return { 'state': 'failed', 'reason': 'messageChanged' };
        }
        if (args['action'] === 'open') return this.onToastTap_();
        else if (args['action'] === 'dismiss') this.toastVisible = false;
        else return { 'state': 'failed', 'reason': 'invalidAction' };
      }
      return { 'state':'ready', 'visible':this.toastVisible, 'messageId':this.toastVisible ? this.toastMsgId : '', 'unread':this.unreadCount };
    }
    if (method === 'readActivityStorage') {
      const summary = await readActivityStorage(this.context.filesDir, (): boolean => !this.startupAlive_ || !this.startupRouteVisible_);
      if (!this.startupAlive_ || !this.startupRouteVisible_) return { 'state': 'unknown', 'reason': 'ownerChanged' };
      const alert = readConfirmedActivityAlert(this.context.filesDir);
      const info: SkillFields = { 'state': summary.issues.length > 0 || alert === undefined ? 'partial' : 'ready', 'bytes': summary.bytes,
        'issueCount': summary.issues.length + (alert === undefined ? 1 : 0), 'alertKnown': alert !== undefined,
        'groups': summary.groups.map((group): SkillFields => ({ 'title':group.title, 'bytes':group.bytes, 'count':group.items.length })) };
      if (alert !== undefined) info['alertBytes'] = alert;
      else info['reason'] = 'thresholdUnconfirmed';
      return info;
    }
    if (method === 'setActivityAlert') {
      const mib = Number(args['thresholdMiB']);
      if (![0,256,512,1024,2048].includes(mib)) return { 'state': 'failed', 'reason': 'invalidThreshold' };
      setActivityStorageAlert(this.context.filesDir,mib*1024*1024);
      const value = readConfirmedActivityAlert(this.context.filesDir,false);
      if (value === undefined) return { 'state':'unknown', 'reason':'thresholdUnconfirmed' };
      return { 'state': value === mib*1024*1024 ? 'ready' : 'unknown', 'alertBytes':value };
    }
    if (method === 'openLauncherLog') {
      this.refreshLauncherLog(); this.showLogDialog = true;
      return { 'state': 'needsUser', 'surface': 'launcherLog' };
    }
    if (method === 'openRecentGameLog') {
      await this.openLatestGameLog_();
      const page = this.getUIContext().getRouter().getState().name;
      return { 'state': page === 'ActivityLogPage' || page === 'pages/ActivityLogPage' ? 'needsUser' : 'unavailable' };
    }
    if (method === 'openPlayerSupport') {
      const route = playerSupportRoute(args);
      if (!route) return { 'state': 'unavailable', 'reason': 'channelOrTopic' };
      await this.getUIContext().getRouter().pushUrl(route);
      return { 'state': 'needsUser', 'surface': route.url };
    }
    return { 'state': 'failed', 'reason': 'unknownOperation' };
  }

  aboutToAppear(): void {
    this.recoveryViewEpoch_++
    this.startupAlive_ = true;
    this.bindShellSkills_();
    this.bindSettingsSkill_();
    // 绑定当前页面的实际产品操作；页面销毁时按原对象解绑，避免老实例接管新窗口。
    this.bindLibrarySkill_();
    ProductQa.bindSurface('management', this, (action: string, args: string, id: string): Promise<string> =>
      this.qaManagement_.run(this.managementAccess_(), action, args, id));
    ProductQa.bind(this,
      (action: string, argsJson: string, requestId: string): Promise<string> =>
        ProductQaVersions.run(this.versionAccess_(), action, argsJson, requestId, (): string => ProductQa.sessionDirectory()),
      (action: string, argsJson: string, requestId: string): Promise<string> => this.gameAction_(action, argsJson, requestId));
    this.systemIsDark = this.currentColorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    try {
      // constructor仅绑定原store与同目录队列；不触发业务初始化。即使同进程旧Index的
      // 保存尚在途或回滚未知，首帧也必须经过确认getter，而非旁路读取Preferences缓存。
      this.confirmedThemeSelection = this.getPrefManager_().themeSelection;
    } catch (_) { this.confirmedThemeSelection = new ThemeSelection(); }
    this.themeMode = this.confirmedThemeSelection.mode;
    this.themeAccent = this.confirmedThemeSelection.accent;
    this.theme = resolveTheme(this.themeMode, this.systemIsDark, this.themeAccent);
    applyNativeTheme(this.theme);
    this.startupReduced_ = UiMotion.reduced();
    this.shoreStill_ = this.startupReduced_;
    this.onHomeTabVisibilityChanged_();
  }

  /** 首个动画绘制机会以后才挂载首页并执行原有初始化；路由身份始终为 Index。 */
  private async beginLauncherPreparation_(): Promise<void> {
    if (!this.startupAlive_ || this.launcherPreparationStarted_) return;
    this.launcherPreparationStarted_ = true;
    try {
      await LauncherStartupRuntime.prepare();
      if (!this.startupAlive_) return;
      // 首装需要系统下载目录权限时，先让上架产品的隐私选择可操作，再进行实际目录准备。
      const pref = this.getPrefManager_();
      if (DistributionPolicy.requiresPrivacyConsent() && !pref.privacyAgreed) {
        this.showPrivacy = true;
        return;
      }
      this.announcements_.beforeStorage(this.context);
      await GameStorage.prepareStartupLocation(this.context, pref, (): boolean => this.startupAlive_,
        (location: StorageLocation): void => { this.storageLocation = location; });
      if (!this.startupAlive_) return;
      // 未完的改名先于首轮实例扫描恢复。无法判断时保留现场，不让无关实例丧失启动能力。
      try { await pref.recoverInstanceRename(this.mcRoot()); }
      catch (error) { AppLogger.warn(TAG, '实例改名仍待确认', error, LOG_DOMAIN_LAUNCH); this.safeToast_('存在尚未确认的实例改名，请检查原存储位置'); }
      if (!this.startupAlive_) return;
      this.launcherInitialized_ = true;
      this.initializeLauncher_();
      this.launcherInitializationComplete_ = true;
      if (this.startupRouteVisible_) this.onPageShow();
    } catch (error) {
      this.launcherStartupFailed_ = true;
      AppLogger.error(TAG, 'Launcher startup initialization failed; retry retains preparation gate', error, LOG_DOMAIN_LAUNCH);
    }
  }

  /** 同步初始化失败与恢复失败分开重试，不能用空 jobs 数组放行一个未初始化的首页。 */
  private retryStartup_(): void {
    if (this.launcherInitializationComplete_) {
      this.consumeLastSession();
      this.completeLauncherStartup_();
      return;
    }
    this.launcherStartupAttempt_++;
    this.registry.removeListener(this.registryListener);
    this.landscapeListener?.off('change');
    this.landscapeListener = null;
    if (this.launcherWindow_ !== null) {
      this.launcherWindow_.off('windowSizeChange', this.launcherWindowSizeListener_);
      this.launcherWindow_ = null;
    }
    this.launcherPreparationStarted_ = false;
    this.launcherInitialized_ = false;
    this.launcherStartupFailed_ = false;
    this.beginLauncherPreparation_();
  }

  /** 延续既有初始化及恢复所有权，不用动画结束代替真实就绪。 */
  private initializeLauncher_(): void {
    // 2026-05-23 API NEXT 迁移：全局 mediaquery / px2vp / promptAction / router /
    //   animateTo 均已弃用，本页全部改走 this.getUIContext().XXX(...)。
    //   详见 docs/guides/api-migration-2026-05.md。
    let uiCtx = this.getUIContext()
    // 三层架构重构（建层）：解析设备形态 + 初始响应式断点，下沉给全应用 UI 分支用。
    this.deviceForm = DeviceProfile.form()
    this.appBreakpoint = DeviceProfile.currentBreakpoint()
    // MediaQuery 监听横竖屏
    this.landscapeListener = uiCtx.getMediaQuery().matchMediaSync('(orientation: landscape)')
    this.isLandscape = this.landscapeListener.matches
    this.landscapeListener.on('change', (result: mediaquery.MediaQueryResult) => {
      this.isLandscape = result.matches
    })
    // v5.1: 初始化 FAB 位置（当前窗口右下角，悬浮 dock 上方）。
    // PC 浮动窗口必须用 drawableRect；物理 display 会把坐标算到窗口外。
    try {
      const win: window.Window | undefined =
        (this.context as common.UIAbilityContext).windowStage?.getMainWindowSync()
      if (win) {
        this.launcherWindow_ = win
        this.refreshLauncherViewport_(0, 0)
        win.on('windowSizeChange', this.launcherWindowSizeListener_)
      }
    } catch (e) {
      if (DiagnosticPolicy.isDeveloperBuild()) hilog.debug(0x0000, 'INDEX', 'Window size listener setup skipped: %{public}s', formatError(e))
    }

    // 深色模式
    try {
      let ctx = this.context as common.UIAbilityContext
      let config = ctx.config
      if (config && config.colorMode !== undefined) {
        this.systemIsDark = (config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK)
      }
    } catch (e) { /* ignore */ }

    this.loadPreferences()
    // 启动检查更新：先按缓存即时显示红点（无需联网），再按 24h 节流静默联网刷新。
    this.initUpdateCheck()
    // 启动轻量网络自检：疑似异常时显示顶部横幅（不阻塞、静默）。
    this.initNetworkCheck()
    // 在两处存储根（与隐藏的 .minecraft 同级）写说明 txt，引导用户开启"显示隐藏文件"。
    // 沙箱说明始终写（沙箱必然存在，从"来源"浏览到应用内目录时可见）；外部说明仅在外部激活时写。
    GameStorage.writeSandboxHint(this.context)
    if (this.storageLocation === StorageLocation.EXTERNAL) {
      GameStorage.writeExternalHint()
    }
    this.applyTheme()
    this.themeInitialized = true

    // 设备内存
    try {
      let recommended: number = testNapi.getRecommendedXmx()
      if (recommended > 0) this.mcXmx = recommended
      // 滑块上限 = 设备真实物理内存（对齐 256MB）。允许用户拉满，但 SettingsTab
      // 在超过 80% 时会弹确认框提示进程被杀风险（详见 SettingsTab.onXmxSliderChange）。
      let deviceMb: number = testNapi.getDeviceMemoryMB()
      if (deviceMb > 0) {
        let full = Math.floor(deviceMb / 256) * 256
        if (full > this.xmxSliderMax) this.xmxSliderMax = full
      }
    } catch (e) {
      this.mcXmx = 1024
    }
    // 关键兜底：避免 mcXmx 卡在 0（NAPI 返回 0 不抛错的边缘场景），
    // SettingsTab 的 Slider min=512，0 会让控件渲染异常；C 层 xmxMb=0 也需要自己兜底。
    // 默认 1024 MB 对绝大多数设备是合理保守值。
    if (this.mcXmx < 512) {
      this.mcXmx = 1024
    }

    // 独立游戏进程可能仍在读取 JAR；首页重新建立不能覆盖它使用中的运行时。
    const runtimeReady: Promise<void> = this.deployRuntimeIfIdle_(true);

    // 生命周期owner只绑定沙箱，不绑定本页；关闭/重建页面不会丢失后台任务的收尾责任。
    getTaskActivityOwner().configure(this.context.filesDir, this.context.getApplicationContext().filesDir)
    // 下载历史沿用现有初始化；其本地数据发布完成后才允许首次显示首页。
    const historyReady: Promise<void> = getDownloadHistoryStore().init(this.context).then(() => {
      this.refreshRecentActivities_()
    }).catch((e: Error) => {
      AppLogger.warn(TAG, 'DownloadHistoryStore.init failed', e, LOG_DOMAIN_DOWNLOAD)
    })

    // 消息初始化同样纳入本地就绪条件，避免准备页退出后再集中刷新角标与列表。
    const messagesReady: Promise<void> = getAppMessageStore().init(this.context).then(() => {
      refreshUnreadCount()
    }).catch((e: Error) => {
      AppLogger.warn(TAG, 'AppMessageStore.init failed', e, LOG_DOMAIN_UI)
    })

    // Phase 2.3: 元数据 TTL 缓存 — 同步 init 即可（只 mkdir）
    try {
      getMetadataCacheStore().init(this.context)
    } catch (e) {
      AppLogger.warn(TAG, 'MetadataCacheStore.init failed', e, LOG_DOMAIN_DOWNLOAD)
    }

    // JDK
    this.getJdkManager_().setStatusCallback((s: JdkStatus) => {
      this.updateJdkReadyState()
      this.jdkExtractProgress = s.progress
    })
    // v6.5：JDK 下载进度可视化全部迁到 DownloadTasksSheet（JdkInstallTask、Index 不再接管 onDownload）。
    // checkAndExtract 只会用 setStatusCallback 报完成状态，不需要 setDownloadCallback。
    this.getJdkManager_().checkAndExtract()
    // v6.5：registry listener 启动后才能接收 task 事件
    this.registry.addListener(this.registryListener)
    this.jdkVersions = this.getJdkManager_().listVersions()
    this.updateJdkReadyState()

    const versionsReady: Promise<void> = this.scanVersions();

    // 账户探测和本地加载在准备阶段完成；网络登录仍由用户进入账户界面后发起。
    const accountReady: Promise<void> = getAccountManager().init(this.context).then(() => {
      this.refreshCurrentAccount()
    }).catch((e: Error) => {
      AppLogger.warn(TAG, 'AccountManager.init failed', e, LOG_DOMAIN_ACCOUNT)
      this.refreshCurrentAccount()
    }).then((): void => {
      if (this.startupAlive_) this.startupAccountReady_ = true
    })

    // 进程恢复owner已经拥有原件、终态提交和历史投影；页面仅消费持久待展示结果。
    // 离页不取消owner，不确认尚未应用的结果。首页只等待自身初始化，历史恢复独立完成。
    this.consumeLastSession()
    this.launcherStartupJobs_ = [historyReady, messagesReady, accountReady, versionsReady, runtimeReady]
    this.completeLauncherStartup_()
  }

  private consumeLastSession(): void {
    if (this.lastSessionShown || this.recoveringSessions_) return
    this.lastSessionShown = true
    this.recoveringSessions_ = true
    this.sessionRecoveryError_ = null
    const revision: number = this.desktopSessionRevision
    const epoch: number = this.recoveryPresentationEpoch_
    this.consumeRecoveredSessions_(epoch).then((): void => {
      if (revision !== this.desktopSessionRevision || epoch !== this.recoveryPresentationEpoch_) this.lastSessionShown = false
    }).catch((error: Error) => {
      this.lastSessionShown = false
      this.sessionRecoveryError_ = error
      AppLogger.warn(TAG, 'Cannot resolve previous game outcome; evidence retained', error, LOG_DOMAIN_LAUNCH)
    }).finally((): void => {
      this.recoveringSessions_ = false
      if (revision !== this.desktopSessionRevision) this.consumeLastSession()
      // 用户可能在呈现回执落盘前就已关闭Sheet；此时没有第二个onDisappear可唤醒下一项。
      if (this.sessionRecoveryError_ === null) {
        this.resumeRecoveryPresentation_();
        this.drainUpdateDialogs_();
        this.showUpdateRecovery_();
      }
    })
  }

  /** 仅消费进程owner已经耐久提交并投影历史的结果；页面不再裁决/封账或扫描原件。 */
  private async consumeRecoveredSessions_(epoch: number): Promise<void> {
    await SessionRecoveryRuntime.wake(this.context, [], false)
    // 恢复独立于首页就绪。展示义务留到首页真实揭示后消费，
    // 不在动画下方打开系统 Sheet，也不等待退场而形成 ready/展示相互等待。
    if (!this.startupFinished_ || this.showPrivacy || this.showMcErrorSheet) {
      this.recoveryPresentationDeferred_ = true;
      return;
    }
    const coordinator = SessionRecoveryRuntime.coordinator(this.context)
    for (const result of await coordinator.results()) {
      if (epoch !== this.recoveryPresentationEpoch_ || AppStorage.get<boolean>('amclHostPageVisible') === false) return
      await this.consumeRecoveredSession_(result, epoch)
      if (epoch !== this.recoveryPresentationEpoch_) return
      await coordinator.acknowledgePresentation(result.session.startedAt, result.revision)
      if (result.outcome.state === LedgerState.CRASHED || result.outcome.state === LedgerState.FAILED) {
        this.recoveryPresentationDeferred_ = true;
        break;
      }
    }
    await SessionRecoveryRuntime.reportSettled(this.context)
  }

  /** 同结果版本只应用一次原错误Sheet和列表刷新，不拥有用户当前Tab的选择权。 */
  private async consumeRecoveredSession_(result: SessionRecoveryResult, epoch: number): Promise<void> {
    const session = result.session; const outcome = result.outcome
    if(outcome.state===LedgerState.SUCCESS){
      try{this.announcements_.finish(this.context,session.startedAt);}catch(_){ /* 消息计数不影响账本确认。 */ }
    }
    this.refreshRecentActivities_()
    // 旧会话恢复不拥有当前Tab的选择权；用户已切到设置/下载时保持其实际导航，
    // 历史结果和原错误Sheet仍展示、确认，不重启父进程或复用已退出的JVM。
    if (outcome.state === LedgerState.CRASHED || outcome.state === LedgerState.FAILED) {
      // 原入口等待历史就绪后才设置Sheet；必须等真正应用成功，不能把“已发起Promise”当展示完成。
      if (!await this.openErrorSheetBySession_(session.startedAt, epoch)) throw new Error('恢复结果尚未应用到当前页面，展示义务保留');
    }
    await writeSessionRecoveryReceiptAsync(this.context.filesDir, session.startedAt, outcome)
  }

  /** 首页只等待本地初始化和真实布局，诊断恢复由进程所有者后台推进。 */
  private async completeLauncherStartup_(): Promise<void> {
    const attempt: number = ++this.launcherStartupAttempt_
    this.launcherStartupFailed_ = false
    try {
      await Promise.all(this.launcherStartupJobs_)
      if (attempt !== this.launcherStartupAttempt_) return
      this.launcherStartupReady_ = true
      this.onHomeTabVisibilityChanged_()
      AppLogger.info(TAG, 'Launcher startup ready; local initialization completed', LOG_DOMAIN_LAUNCH)
    } catch (error) {
      if (attempt !== this.launcherStartupAttempt_) return
      this.launcherStartupFailed_ = true
      AppLogger.warn(TAG, 'Launcher local initialization failed', error, LOG_DOMAIN_LAUNCH)
    }
  }

  onPageShow() {
    this.startupRouteVisible_ = true;
    if (!this.launcherInitializationComplete_) return;
    const initialShow: boolean = this.startupInitialPageShow_;
    this.startupInitialPageShow_ = false;
    const channel=this.getPrefManager_().appUpdateChannel
    if(channel!==this.shownAppUpdateChannel) {
      this.shownAppUpdateChannel=channel; this.pendingAppUpdate_=null; this.autoUpdateCheckStarted=false
      this.initUpdateCheck()
    }
    this.updateDot=!DistributionPolicy.isStore() && UpdateChecker.hasCachedUpdate(UpdateChecker.currentVersionCode(),
      this.getPrefManager_().appUpdateLatestSeen(ProductBuildProfile.product,channel),UpdateChecker.currentVersionName(),
      this.getPrefManager_().appUpdateLatestName(ProductBuildProfile.product,channel),channel)
    this.launcherWorkVisible_ = true
    this.onLauncherWorkVisibilityChanged_()
    // 只消费新进程按版本/UID/载荷/一次性凭据核实后的成功信号，不以旧安装命令返回值报成功。
    if (this.startupFinished_ && AppStorage.get<boolean>('amclSideloadUpdateCompleted') === true) {
      AppStorage.setOrCreate<boolean>('amclSideloadUpdateCompleted', false)
      this.getUIContext().getPromptAction().showToast({ message: 'AMCL 已更新完成' })
      this.markRuntimeAppVerified_();
    }
    // 本页被覆盖期间（pushUrl 进游戏）本页组件并不销毁，仍会继续跑自己的定时器。
    // 该标志是"看不见就别占 UI 线程"的唯一权威来源，游戏内的鼠标事件与本页共用
    // 同一条 ArkUI 线程，所以这直接关系到键鼠输入延迟。
    AppStorage.setOrCreate('amclHostPageVisible', true)
    this.onHomeTabVisibilityChanged_()
    this.lastSessionShown = false; this.consumeLastSession()
    this.onUpdateRecoveryRequested_()
    if (!initialShow) {
      this.loadPreferences(true);
      this.scanVersions();
    }
    this.refreshStoreManager_(true)
    this.updateJdkReadyState()
    this.refreshRecentActivities_()  // 从下载页/活动页/游戏页返回时刷新最近活动
    // 账户可能被其他页面改过（未来扩展），重新拉一次
    if (getAccountManager().isReady()) {
      this.refreshCurrentAccount()
    }
    // 冷启动经「打开方式」拉起（EntryAbility.onCreate 已写入 uri）→ 消费并跳到导入流程。
    this.tryConsumeLayoutImport()
    this.consumeLoginNotice_()
    this.drainUpdateDialogs_()
    this.showUpdateRecovery_()
    // 路由被覆盖时保留的通知不会再次触发 Watch，返回后按真实可见资格补消费。
    if (this.startupFinished_) {
      this.onOpenErrorSheetReq();
      this.onPendingToast();
      this.onOpenNetDiagReq();
      this.onDesktopLaunchError();
      this.onGameLayoutSyncNotice();
    }
  }

  /**
   * 被其他页面覆盖（含 pushUrl 进游戏）时发布不可见，让本页的周期性动画自行停摆。
   * 各子组件订阅可见事实；本页自己拥有的网络观察由同一生命周期收口。
   */
  onPageHide() {
    this.startupRouteVisible_ = false;
    this.stopRelayObservation_();
    this.errorSheetVisibleKey_ = 0;
    this.errorSheetVisibleEpoch_ = -1;
    this.finishErrorSheetWait_(false);
    if (!this.launcherInitialized_) return;
    this.storeCheckGeneration_++
    this.storeCheckSignature_ = ''
    if (this.storeExportUnsubscribe_ !== null) this.storeExportUnsubscribe_()
    this.storeExportUnsubscribe_ = null
    this.launcherWorkVisible_ = false
    this.onLauncherWorkVisibilityChanged_()
    AppStorage.setOrCreate('amclHostPageVisible', false)
    AppStorage.setOrCreate<boolean>('amclHomeTabVisible', false)
    AppStorage.setOrCreate<boolean>('amclSettingsTabVisible', false)
    this.recoveryPresentationEpoch_++
    this.exitUpdateForRoute_(); setTimeout((): void => { this.exitUpdateForRoute_(); }, 0)
    // 页面后台只发布可见事实；系统设置往返保留原更新席位与本轮许可。
  }

  /** @Watch 回调：app 已在前台时点击 .json（onNewWant 写入 uri）→ 消费。 */
  onPendingLayoutImport(): void {
    this.tryConsumeLayoutImport()
  }

  /** 路由成功后才交出 URI。同一请求只派发一次，失败保留供回页或再次打开重试。 */
  private tryConsumeLayoutImport(): void {
    const uri = this.pendingLayoutImportUri
    if (!uri || this.layoutImportOpening_ || !this.startupFinished_ || !this.startupRouteVisible_ ||
      !GameRunAdmission.isAllowed() || !ProductInputProfile.supportsTouchLayouts()) return
    this.layoutImportOpening_ = true
    setTimeout(async (): Promise<void> => {
      try {
        if (!this.startupAlive_ || !this.startupRouteVisible_ || this.pendingLayoutImportUri !== uri ||
          !GameRunAdmission.isAllowed() || !ProductInputProfile.supportsTouchLayouts()) return
        await this.getUIContext().getRouter().pushUrl({ url: 'pages/LayoutListPage', params: { importUri: uri } })
        if (this.pendingLayoutImportUri === uri) this.pendingLayoutImportUri = ''
      } catch (_) {
        if (this.startupAlive_ && this.pendingLayoutImportUri === uri) {
          this.safeToast_('未能打开布局导入，请返回首页或重新打开文件后重试')
        }
      } finally {
        this.layoutImportOpening_ = false
        if (this.startupAlive_ && this.pendingLayoutImportUri && this.pendingLayoutImportUri !== uri) this.tryConsumeLayoutImport()
      }
    }, 0)
  }

  /** 从 AccountManager 同步当前账户名 / 类型 / UUID 到 @State，驱动 HomeTab 头部卡片刷新。 */
  private refreshCurrentAccount(): void {
    const manager = getAccountManager()
    const acc = manager.getAvailableSelection()
    if (manager.isReady()) this.announcements_.syncLoginReminder(manager.loginMigrationKind())
    if (!acc) {
      this.accountUsername = getAccountManager().hasUnavailableAccounts ? '账号暂不可用' : '未登录'
      this.accountTypeLabel = '点击登录以验证游戏资格'
      this.accountUuid = ''
      this.accountSkinUrl = ''
      this.accountSlim_ = false
      return
    }
    this.accountUsername = acc.getDisplayName()
    this.accountTypeLabel = acc instanceof MicrosoftAccount && acc.requiresSignIn() ? '需重新登录' : '微软账户'
    this.accountUuid = acc.uuid
    this.accountSkinUrl = acc.getSkinUrl() ?? ''
    this.accountSlim_ = acc.getSkinVariant() === 'SLIM'
  }

  aboutToDisappear() {
    this.recoveryViewEpoch_++
    this.dockBehavior_?.dispose()
    this.dockBehavior_ = undefined
    this.unbindSettingsSkill_();
    LauncherSkillBus.detach(this);
    this.remoteStop_();
    this.startupAlive_ = false;
    LauncherSkillBus.unbind('library', this);
    LauncherSkillBus.unbindOpener('taskPanel',this);
    LauncherSkillBus.unbindOpener('history',this);
    LauncherSkillBus.unbindOpener('versionPanel',this);
    for (const domain of ['worlds','instanceFiles','gameExport','browse','installedResources']) LauncherSkillBus.unbindOpener(domain,this);
    ProductQa.unbindSurface('management', this);
    ProductQa.unbind(this);
    this.stopRelayObservation_();
    this.errorSheetVisibleKey_ = 0;
    this.errorSheetVisibleEpoch_ = -1;
    this.versionScanEpoch_++;
    this.finishErrorSheetWait_(false);
    // 旧设置子组件的返回闭包不跨启动器实例存活。
    this.settingsSectionBack_ = undefined
    this.storeCheckGeneration_++
    if (this.storeExportUnsubscribe_ !== null) this.storeExportUnsubscribe_()
    this.storeExportUnsubscribe_ = null
    this.launcherWorkVisible_ = false
    this.onLauncherWorkVisibilityChanged_()
    // 只取消本组件发布就绪状态的资格；正在执行的耐久恢复仍按原契约完成并保留证据。
    this.launcherStartupAttempt_++
    this.recoveryPresentationEpoch_++
    AppStorage.setOrCreate<boolean>('amclHomeTabVisible', false)
    AppStorage.setOrCreate<boolean>('amclSettingsTabVisible', false)
    if (UpdatePromptPresenter.owns(this.updatePresenterOwner)) this.exitPresentedUpdate()
    this.closeUpdateDialog_()
    UpdatePromptPresenter.forget(this.updatePresenterOwner)
    if (this.landscapeListener) {
      this.landscapeListener.off('change')
    }
    if (this.launcherWindow_ !== null) {
      try {
        this.launcherWindow_.off('windowSizeChange', this.launcherWindowSizeListener_)
      } catch (e) { /* 窗口已销毁时无需继续清理 */ }
      this.launcherWindow_ = null
    }
    if (this.rootViewportUpdateTimer_ >= 0) {
      clearTimeout(this.rootViewportUpdateTimer_)
      this.rootViewportUpdateTimer_ = -1
    }
    this.registry.removeListener(this.registryListener)
  }

  onColorModeChange(): void {
    if (!this.themeInitialized) return
    this.systemIsDark = (this.currentColorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK)
    if (this.themeMode === ThemeMode.SYSTEM) {
      this.applyTheme()
    }
  }

  // ==================== 偏好与状态管理 ====================

  private applyTheme() {
    this.theme = resolveTheme(this.themeMode, this.systemIsDark, this.themeAccent)
    // 自动只投影当前有效主题，不写入晴日或月夜。手选时段跨明暗切换保持不变。
    if (this.shoreAutomatic_) this.shoreLight_ = this.theme.isDark ? 3 : 0
    applyNativeTheme(this.theme)
    // 让原生栏与应用内主题一致。下载、设置使用系统默认渐变，首页仅将渐变颜色设为透明。
    try {
      let cm = this.themeMode === ThemeMode.DARK ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
        : this.themeMode === ThemeMode.LIGHT ? ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT
        : ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET
      if (cm !== this.lastAppliedColorMode_) {
        this.lastAppliedColorMode_ = cm
        let appCtx = (this.context as common.UIAbilityContext).getApplicationContext()
        appCtx.setColorMode(cm)
      }
    } catch (e) { /* setColorMode 失败不阻断主题应用 */ }
    try {
      const isDark: boolean = resolveIsDark(this.themeMode, this.systemIsDark)
      const win: window.Window | undefined =
        (this.context as common.UIAbilityContext).windowStage?.getMainWindowSync()
      if (win) {
        ProductLauncherWindowChrome.applyTheme(win, isDark).catch((_e: Error) => {})
      }
    } catch (e) { /* ignore */ }
  }

  /** 外部页面发布确认修订时重新读取；自己的保存与局部预览不被通知回流覆盖。 */
  private onThemeRevision_(): void {
    if (!this.themeInitialized) return;
    this.themeRevisionPending_ = true;
    if (this.themeSaving_ || this.themePreview_ !== undefined) return;
    this.themeRevisionPending_ = false;
    this.confirmedThemeSelection = this.getPrefManager_().themeSelection;
    this.themeMode = this.confirmedThemeSelection.mode;
    this.themeAccent = this.confirmedThemeSelection.accent;
    this.applyTheme();
  }

  /** 即时选择先发布显示快照；确认或失败回退由保存结果负责，不触碰游戏配置。 */
  private previewTheme_(selection: ThemeSelection | undefined): void {
    if (!this.startupAlive_) { this.themePreview_ = undefined; return; }
    this.themePreview_ = selection;
    if (selection === undefined) {
      // 另一窗口可在本地预览期间确认新主题；取消恢复最新确认值，不能恢复过期缓存。
      this.confirmedThemeSelection = this.getPrefManager_().themeSelection;
      if (!this.themeSaving_) this.themeRevisionPending_ = false;
    }
    const effective: ThemeSelection = selection === undefined ? this.confirmedThemeSelection : selection;
    this.themeMode = effective.mode;
    this.themeAccent = effective.accent;
    this.applyTheme();
  }

  /**
   * 每次选择立即交给原偏好所有者排队，组件隐藏或重建均不丢失已接受的意图。
   * 确认态随真实 put/flush 推进；仅最新请求可以结束即时显示，旧完成不能造成回闪。
   */
  private async saveThemeSelection_(selection: ThemeSelection): Promise<void> {
    const sequence: number = ++this.themeSaveSequence_;
    this.themeSaveCount_++;
    this.themeSaving_ = true;
    try {
      await this.getPrefManager_().saveThemeSelection(selection);
      const confirmed: ThemeSelection = this.getPrefManager_().themeSelection;
      if (this.startupAlive_) {
        this.confirmedThemeSelection = confirmed;
        if (sequence === this.themeSaveSequence_) this.previewTheme_(undefined);
      }
      // 同明暗下换色也必须通知独立页面；不能把系统配置回调当成accent通知。
      AppStorage.setOrCreate<number>('appThemeRevision', (AppStorage.get<number>('appThemeRevision') || 0) + 1);
    } catch (error) {
      if (this.startupAlive_ && sequence === this.themeSaveSequence_) this.previewTheme_(undefined);
      throw error as Error;
    } finally {
      this.themeSaveCount_--;
      if (this.startupAlive_) {
        this.themeSaving_ = this.themeSaveCount_ > 0;
        if (!this.themeSaving_ && this.themeRevisionPending_) this.onThemeRevision_();
      }
    }
  }

  /** 手机高度只发布耐久确认结果，AppStorage 负责通知所有已挂载的 Sheet 宿主。 */
  private async savePhoneSheetHeight_(percent: number): Promise<void> {
    const preferences: PreferenceManager = this.getPrefManager_();
    await preferences.savePhoneSheetHeightPercent(percent);
    AppStorage.setOrCreate<number>(PHONE_SHEET_HEIGHT_STORAGE_KEY, preferences.phoneSheetHeightPercent);
  }

  /** 隐私政策：同意 → 落盘 + 关闭弹窗。 */
  private async onPrivacyAgree(): Promise<void> {
    if (this.savingPrivacy_ || !this.showPrivacy) return;
    this.savingPrivacy_ = true;
    try {
      if (!await this.getPrefManager_().recordPrivacyConsent()) throw new Error('consentNotConfirmed');
    } catch (_) {
      if (this.startupAlive_) this.safeToast_('隐私选择未能保存，请重试');
      return;
    } finally { this.savingPrivacy_ = false; }
    if (!this.startupAlive_) return;
    this.showPrivacy = false
    if (this.launcherInitializationComplete_ === false) {
      this.launcherPreparationStarted_ = false;
      this.beginLauncherPreparation_();
      return;
    }
    this.resumeRecoveryPresentation_();
    this.onOpenErrorSheetReq();
    this.initRuntimeUpdateCheck_()
  }

  /** 隐私政策：不同意 → 退出应用。 */
  private onPrivacyDisagree(): void {
    try {
      (this.context as common.UIAbilityContext).terminateSelf()
    } catch (e) {
      AppLogger.warn(TAG, 'terminateSelf failed', e, LOG_DOMAIN_UI)
    }
  }

  private loadPreferences(refreshStorage: boolean = false) {
    this.canRunGame_ = GameRunAdmission.isAllowed()
    if (!this.canRunGame_) this.showPreLaunchSheet = false
    let snap = this.getPrefManager_().loadAll()
    if (!this.shoreSaving_) this.readShore_()
    if (this.themePreview_ === undefined && !this.themeSaving_) {
      this.confirmedThemeSelection = this.getPrefManager_().themeSelection;
      this.themeMode = this.confirmedThemeSelection.mode;
      this.themeAccent = this.confirmedThemeSelection.accent;
      if (this.themeInitialized) this.applyTheme();
    }
    // 新记录缺失才迁移旧五档；在途保存由同目录读取屏障保证不会发布缓存中间态。
    this.immersiveLight = this.getPrefManager_().immersiveLightPreferences
    publishImmersiveLightPreferences(this.immersiveLight)
    AppStorage.setOrCreate<number>(PHONE_SHEET_HEIGHT_STORAGE_KEY, this.getPrefManager_().phoneSheetHeightPercent)
    this.mcVersion = snap.mcVersion
    // 历史 useNewWindow 不再参与进程选择；新设置独立存储，由 RuntimeProductProfile 冷启动锁存。
    this.useNewWindow = false
    this.tabletIndependentGameProcess = ProductInputProfile.canChooseTabletProcess()
      ? this.getPrefManager_().tabletIndependentGameProcess : false
    if (!this.gameKeepScreenOnSaving) this.gameKeepScreenOn = this.getPrefManager_().gameKeepScreenOn
    this.versionIsolation = snap.versionIsolation
    this.selectedJdkVersion = snap.jdkVersion
    if (snap.mcXmx > 0) this.mcXmx = snap.mcXmx
    this.modSource = this.getPrefManager_().modSource
    this.cacheRemoteMeta = this.getPrefManager_().cacheRemoteMeta
    this.modConcurrentDownloads = this.getPrefManager_().modConcurrentDownloads
    // 加速下载：读盘后若为开则后台握手（不阻塞启动；失败静默回退直连）
    this.accelDownload = DistributionPolicy.allowPublisherServices() && this.getPrefManager_().accelDownload
    if (this.accelDownload) {
      this.initRelay_()
    }
    // JDK 下载源偏好：读盘 + 注入到 launch 模块级全局（JdkInstaller 下载时读取）
    this.jdkSource = this.getPrefManager_().jdkSource
    this.jdkChannel = this.getPrefManager_().jdkChannel
    this.jdkWebEnabled = this.getPrefManager_().jdkWebEnabled
    this.jdkAutoCheck = this.getPrefManager_().jdkAutoCheck
    setJdkWebEnabled(this.jdkWebEnabled)
    setJdkDownloadSource(this.jdkSource)
    RuntimeCatalogRepository.instance(this.context).configure(this.jdkChannel,this.jdkSource,this.jdkWebEnabled)
      .then((): void => { this.updateJdkReadyState(); this.initRuntimeUpdateCheck_(); })
      .catch((e: Error): void => { this.jdkCatalogStatus = '目录加载失败：' + e.message; })
    // MC 版本下载源偏好：读盘 + 注入 feature_core 模块级全局（McDownloader 的
    // buildSortedUrls 会读它）。必须在任何下载发起之前注入，否则第一次下载仍按默认走。
    this.mcSource = this.getPrefManager_().mcSource
    setMcSourcePreference(this.mcSource)
    this.virtualMemoryMode = this.getPrefManager_().virtualMemoryMode
    this.gameLanguage = this.getPrefManager_().gameLanguage
    this.customJvmArgs = this.getPrefManager_().customJvmArgs
    this.ohosFrameRateCap = this.getPrefManager_().ohosFrameRateCap
    this.ohosFixedRefreshRate = this.getPrefManager_().ohosFixedRefreshRate
    this.lastPlayedAt = this.getPrefManager_().lastPlayedAt

    // 冷启动已验证目录，只有离页后返回才复核可能撤回的权限，并让之后的扫描使用实际根。
    if (refreshStorage) {
      const preferred = parseStorageLocation(this.getPrefManager_().mcStorageLocation);
      this.storageLocation = GameStorage.currentLocation(this.context, preferred);
    }

    // 新窗口模式已停用：历史偏好若仍为开启，落盘退回 false（只在首次命中时写一次，后续 load 不再触发）。
    if (snap.useNewWindow) {
      this.saveLauncherChange_({'useNewWindow':false}, (): void => {})
    }
  }

  /**
   * 当前激活的 .minecraft 根（沙箱 filesDir/.minecraft 或外部 Download/com.amcl.launcher/.minecraft）。
   * 全页所有 .minecraft 路径的唯一来源。storageLocation 变化时 @State 触发 build → 各处自动更新。
   */
  private mcRoot(): string {
    return GameStorage.resolveMcDir(this.context, this.storageLocation)
  }

  // ==================== 存储位置切换 ====================

  private toast_(msg: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: msg, duration: 2200 })
    } catch (e) { /* UI 实例已销毁，忽略 */ }
    this.statusMsg = msg
  }

  /**
   * 用户在设置里切换"游戏数据位置"。切到外部时按设备准备外部根（平板申请权限 / 手机 picker 学路径），
   * 准备好后两端复用同一套"迁移意图确认 → 落盘 → 重部署 → 重扫"。
   * migrate 未提供时保留旧入口的迁移询问；新版面板提供 true/false 时仅透传意图，
   * 不能因 false 是假值就再次询问，也不能绕过外部目录的准备和权限校验。
   * 任一步失败都不破坏现状（保持原位置 + Toast）。
   */
  private handleStorageLocationChange(loc: string, migrate?: boolean, report: (outcome: string) => void = (): void => {}): void {
    if (this.storageSwitching_) { report('failed'); return; }
    let target = parseStorageLocation(loc)
    if (target === this.storageLocation) {
      const prefs=this.getPrefManager_();
      if (prefs.launcherPreferencesConfirmed() && prefs.mcStorageLocation === target) { report('saved'); return; }
      // 外部失权后用户可以明确留在当前沙箱；仅持久化位置，不复制/重部署同一个根。
      this.saveLauncherChange_({ 'mcStorageLocation': target }, (): void => {},
        (): boolean => this.startupAlive_ && this.storageLocation === target).then((saved: boolean): void => {
        report(saved ? 'saved' : 'unconfirmed');
      });
      return;
    }

    if (target === StorageLocation.SANDBOX) {
      this.promptSwitchStorage(StorageLocation.SANDBOX, migrate, report)  // 沙箱永远可用
      return
    }

    // 手动重试和首装使用同一授权、旧目录兼容与实际读写检查，准备成功后才询问/执行复制。
    GameStorage.prepareExternal(this.context, this.getPrefManager_(), true).then((result) => {
      if (!this.startupAlive_) { report('cancelled'); return; }
      if (result !== 'ready') {
        this.toast_(result === 'permissionDenied' ? '未授予下载目录权限，已保持原位置' : '外部游戏目录不可读写，已保持原位置');
        report(result); return;
      }
      GameStorage.writeExternalHint();
      this.promptSwitchStorage(StorageLocation.EXTERNAL, migrate, report);
    }).catch((error: Error) => {
      AppLogger.warn(TAG, 'External game storage preparation failed', error, LOG_DOMAIN_LAUNCH);
      this.toast_('准备外部游戏目录失败，已保持原位置'); report('failed');
    });
  }

  /** 明确的迁移意图包括只有共享存档的根；旧入口仅在确认目录为空时直接切换。 */
  private promptSwitchStorage(target: StorageLocation, migrate?: boolean, report: (outcome: string) => void = (): void => {}): void {
    if (migrate !== undefined) {
      this.applyStorageSwitch(target, migrate, report)
      return
    }
    if (!GameStorage.mayHaveData(this.mcRoot())) {
      this.applyStorageSwitch(target, false, report)
      return
    }
    try {
      this.getUIContext().getPromptAction().showDialog({
        onWillAppear: (): void => { this.dockBehavior_?.dialog(true) }, onDidDisappear: (): void => { this.dockBehavior_?.dialog(false) },
        title: '切换游戏数据位置',
        message: '当前位置已有游戏数据（版本/存档/模组）。\n\n'
          + '· 迁移数据：复制全部数据到新位置（版本多时可能较大、耗时；旧数据仍保留）。\n'
          + '· 仅切换：新位置从空白开始，旧数据留在原位置。',
        buttons: [
          { text: '仅切换', color: this.theme.actionText as string },
          { text: '迁移数据', color: this.theme.errorText as string },
        ],
      }).then((res: promptAction.ShowDialogSuccessResponse) => {
        this.applyStorageSwitch(target, res.index === 1, report)
      }).catch(() => { report('cancelled') })
    } catch (e) {
      report('cancelled')
    }
  }

  /**
   * 首页与存储切换共用的运行时部署入口。已有游戏持有 OS 锁、或无法核验锁时，
   * 推迟部署并记录原因，绝不把只读失败解释成空闲。完整匹配槽由部署器只读复用。
   * 这不是完整跨进程部署租约：本批只防止已运行的游戏被首页重建覆盖，后续事务另验。
   */
  private async deployRuntimeIfIdle_(startup: boolean = false): Promise<void> {
    try {
      const state: number = testNapi.desktopGameProcessState(this.context.filesDir, 0)
      if (state !== 0) {
        AppLogger.warn(TAG, 'Runtime deployment deferred: active game or unknown process state=' + state,
          undefined, LOG_DOMAIN_LAUNCH)
        return
      }
      // 只有开屏入口采用异步准备并由 startupJobs 封住输入。存储切换仍在同一
      // UI 调用内同步完成旧部署契约，不能因 await 引入用户提前启动的窗口。
      if (startup) await new RuntimeDeployer(this.context).deployAllForStartup(this.mcRoot());
      else new RuntimeDeployer(this.context).deployAll(this.mcRoot());
    } catch (e) {
      AppLogger.warn(TAG, 'Runtime deployment deferred: process check or deployment failed', e, LOG_DOMAIN_LAUNCH)
    }
  }

  private storageSwitching_: boolean = false;
  /** 迁移前冻结来源，位置保存和最终复核与复制共用一次独占预约。 */
  private applyStorageSwitch(target: StorageLocation, migrate: boolean, report: (outcome: string) => void = (): void => {}): void {
    if (this.storageSwitching_ || this.launchDispatching_ || this.showPreLaunchSheet ||
        this.managementAccess_().gameBusy() || DesktopLaunchSnapshot.pending(this.context,this.pendingDesktopSnapshot)) {
      this.toast_('请先结束游戏、启动准备或正在进行的存储切换'); report('failed'); return;
    }
    const original=this.storageLocation;
    const from=GameStorage.resolveMcDir(this.context,original), to=GameStorage.resolveMcDir(this.context,target);
    const active=(): boolean=>this.startupAlive_ && this.storageLocation===original && !this.managementAccess_().gameBusy() &&
      this.mcRoot()===from && GameStorage.resolveMcDir(this.context,target)===to;
    this.storageSwitching_=true;
    const commit=(): Promise<boolean>=>this.saveLauncherChange_({'mcStorageLocation':target},(): void=>{
      this.storageLocation=this.getPrefManager_().mcStorageLocation as StorageLocation;
    },active);
    const label=(original===StorageLocation.EXTERNAL?'外部':'沙箱')+' → '+(target===StorageLocation.EXTERNAL?'外部':'沙箱');
    if (migrate) this.toast_('正在复制并核对游戏数据，请勿修改两侧文件…');
    const task=migrate ? getTaskActivityOwner().run<boolean>({category:ActivityCategory.STORAGE,title:'存储迁移'},
      async (activity: BusinessActivity): Promise<boolean>=>{
        activity.event(label);
        if(!active()) throw new Error('存储位置或游戏状态已变化');
        await GameStorage.migrate(from,to);
        if(!active()) throw new Error('存储位置或游戏状态已变化');
        return await commit();
      },(saved: boolean): BusinessActivityResult=>({
        state:saved?LedgerState.SUCCESS:LedgerState.FAILED,summary:saved?label:'复制已完成，但位置保存未确认'
      })) : commit();
    task.then((saved: boolean): void=>{
      this.storageSwitching_=false;
      if (!saved) { report('unconfirmed'); return; }
      if (migrate) this.toast_('数据迁移完成');
      // 位置已经确认，刷新失败也必须让请求收口，不能再报告仍使用旧位置。
      try {
        this.deployRuntimeIfIdle_();
        this.scanVersions();
        this.updateJdkReadyState();
      } catch (e) { AppLogger.warn(TAG,'refresh after storage switch failed',e,LOG_DOMAIN_LAUNCH); }
      this.toast_('已切换到'+(target===StorageLocation.EXTERNAL?'外部存储':'沙箱存储'));
      report('saved');
    },(e: Error): void=>{
      this.storageSwitching_=false;
      AppLogger.error(TAG,'migrate failed',e,LOG_DOMAIN_LAUNCH);
      this.toast_('迁移失败：'+e.message+'（已保持原位置）');report('failed');
    });
  }

  /** 先退出首页临时视图，其余返回仍交给设置二级分区或原路由。 */
  onBackPress(): boolean {
    if (this.currentTab === 0 && this.shoreWatch_) { this.shoreWatch_ = false; return true }
    if (this.currentTab === 0 && this.shoreOverview_) { this.shoreOverview_ = false; return true }
    if (this.currentTab !== 2 || this.settingsSectionBack_ === undefined) return false
    try { return this.settingsSectionBack_() }
    catch (error) { AppLogger.warn(TAG, '设置分区返回暂不可用', error, LOG_DOMAIN_UI); return false }
  }

  /** 只允许一个设置写入在途；失败重新发布已确认副本，复位原生开关的内部状态。 */
  private async changeImmersiveLight_(next: ImmersiveLightPreferences): Promise<boolean> {
    if (this.immersiveLightSaving) return false
    this.immersiveLightSaving = true
    this.immersiveLightSaveError = ''
    try {
      await this.getPrefManager_().saveImmersiveLightPreferences(next)
      this.immersiveLight = this.getPrefManager_().immersiveLightPreferences
      publishImmersiveLightPreferences(this.immersiveLight)
      return true;
    } catch (error) {
      this.immersiveLight = copyImmersiveLightPreferences(this.getPrefManager_().immersiveLightPreferences)
      this.immersiveLightSaveError = '保存失败，请重试：' + formatError(error)
      AppLogger.warn(TAG, '沉浸光感保存失败', error, LOG_DOMAIN_UI)
      return false;
    } finally {
      this.immersiveLightSaving = false
    }
  }

  /** 初始化与跨窗口刷新走相同的已确认值，避免壁纸首帧使用上一个时段。 */
  private readShore_(): void {
    const manager = this.getPrefManager_()
    this.shoreBoat_ = manager.homeSceneBoat
    this.shoreAutomatic_ = manager.homeSceneAutomatic
    this.shoreLight_ = this.shoreAutomatic_ ? (this.theme.isDark ? 3 : 0) : manager.homeSceneLight
    this.shorePlain_ = manager.homeScenePlain
    if (this.shorePlain_) {
      this.shoreWatch_ = false
      this.shoreUnavailable_ = false
      this.startupSceneReady_ = false
    }
  }

  /** 页面菜单和具名操作共用同一个写入者。只提交被选择的字段，确认落盘后给壁纸发送一次快照。 */
  private async configureShore_(choice: string): Promise<Record<string, Object>> {
    const lightKeys = ['day', 'sunset', 'mist', 'night']
    const index = lightKeys.indexOf(choice)
    if (!['read', 'meadow', 'boat', 'none', 'auto'].includes(choice) && index < 0) {
      return { 'state': 'failed', 'reason': 'invalidSceneChoice' }
    }
    if (this.shoreSaving_) return { 'state': 'busy', 'reason': 'sceneSaving' }
    const manager = this.getPrefManager_()
    if (choice !== 'read') {
      this.shoreSaving_ = true
      try {
        const patch: Record<string, string | number | boolean> = {}
        if (index >= 0) {
          // 当前恰好是白天也要记录手选晴日，否则下次进入深色主题会错误变成月夜。
          patch['homeSceneLight'] = index
          patch['homeSceneFollow'] = false
        } else if (choice === 'auto') {
          patch['homeSceneFollow'] = true
        } else {
          patch['homeScenePlain'] = choice === 'none'
          if (choice !== 'none') patch['homeSceneBoat'] = choice === 'boat'
        }
        if (!await this.saveLauncherChange_(patch, (): void => { this.readShore_() },
          (): boolean => this.startupAlive_)) return { 'state': 'failed', 'reason': 'sceneNotSaved' }
      } finally {
        this.shoreSaving_ = false
      }
    }
    try {
      const boat = manager.strictLauncherField('homeSceneBoat') as boolean
      const plain = manager.strictLauncherField('homeScenePlain') as boolean
      const automatic = manager.strictHomeSceneAutomatic()
      const saved = manager.strictLauncherField('homeSceneLight') as number
      const light = automatic ? (this.theme.isDark ? 3 : 0) : saved
      return { 'state': 'ready', 'theme': plain ? 'none' : (boat ? 'boat' : 'meadow'),
        'light': lightKeys[light], 'automatic': automatic }
    } catch (_) {
      return { 'state': 'failed', 'reason': 'sceneUnconfirmed' }
    }
  }

  /** 隐式扫描、旧按键等调用原来批量保存全部运行项；现在仅更新当前实例，避免覆盖正在保存的其他偏好。 */
  private savePreferences(): void {
    const expected = this.mcVersion;
    this.saveLauncherChange_({'mcVersion':expected}, (): void => {}).then((saved: boolean): void => {
      if (!saved && this.mcVersion === expected) this.mcVersion = this.getPrefManager_().mcVersion;
    });
  }

  /** 真实业务 owner 先确认写盘并回读，再发布 UI 或切换 Native 运行策略。 */
  private async saveLauncherChange_(values: Record<string,string | number | boolean>, publish: () => void,
    active: () => boolean = (): boolean => true): Promise<boolean> {
    try {
      await this.getPrefManager_().saveLauncherFields(values,active);
      publish();
      return true;
    } catch (error) {
      AppLogger.warn(TAG,'启动器偏好未提交',error,LOG_DOMAIN_LAUNCH);
      this.safeToast_('设置保存失败，请重试');
      return false;
    }
  }

  private updateJdkReadyState() {
    let validVersions: string[] = []
    let versions = this.getJdkManager_().listVersions()
    for (let v of versions) validVersions.push(v.version)
    // 只迁移无效槽位语法。离线/下架/新增版本都不能悄悄覆盖用户保存的选择。
    if (this.selectedJdkVersion !== JDK_AUTO &&
        !isJdkSlotVersion(this.selectedJdkVersion)) {
      AppLogger.warn(TAG, `Force selected JDK ${this.selectedJdkVersion} -> ${JDK_AUTO} (not a known version)`, null, LOG_DOMAIN_LAUNCH)
      this.saveLauncherChange_({'jdkVersion':JDK_AUTO}, (): void => { this.selectedJdkVersion = JDK_AUTO })
    }
    // jdkReady = 当前 MC 版本【实际生效】的 JDK 是否已安装（单版本覆盖 > 全局 hint > 纪元路由）。
    // 复用 LaunchCoordinator.resolveJdk，与真正启动时的路由一致，避免就绪态与实际不符。
    let pvJdk = this.getPrefManager_().getVersionOverride(this.mcVersion).jdkVersion
    let effJdk = this.getLaunchCoordinator_().resolveJdk(
      this.mcVersion, this.mcRoot(), pvJdk, this.selectedJdkVersion)
    this.jdkReady = this.getJdkManager_().isInstalled(effJdk)
    this.effectiveJdkVersion = effJdk
    this.jdkVersions = versions
    this.jdkHasUpdate = versions.some((version: JdkVersionInfo): boolean => version.updateAvailable && !version.userImported)
  }

  /**
   * 设备已安装的 JDK 大版本集合（如 [17, 25]），供 VersionConfigPanel 做 Forge/NeoForge
   * 安装器 JDK 的自动匹配与「需安装 JDK X」选择时提示。从 jdkManager.listVersions() 过滤已装。
   */
  private installedJdkMajors_(): number[] {
    let out: number[] = []
    for (let v of this.getJdkManager_().listVersions()) {
      if (!v.installed) continue
      let n = parseInt(v.version, 10)
      if (!isNaN(n)) out.push(n)
    }
    return out
  }

  private versionService_: McVersionService = new McVersionService();
  private versionLoaders_: ModLoaderManager = new ModLoaderManager();

  /** 提交时重核真实安装器能力，避免停留面板期间 JDK 被撤销或 JIT 准入变化。 */
  private loaderAdmission_(game: string, loader: ModLoaderType | null): string {
    const required = installerJdkMajor(game, loader);
    if (!required) return '';
    if (!pickInstalledJdkMajor(required, this.installedJdkMajors_())) return 'INSTALLER_JDK_REQUIRED';
    try { if (testNapi.checkJitAvailable()) return ''; }
    catch (_) {
      // 无法查询和确认不可用都拒绝进入安装器，前者单独保留诊断。
      try { AppLogger.warn(TAG, '无法核验安装器的 JIT 能力', undefined, LOG_DOMAIN_LAUNCH); }
      catch (_) { return 'INSTALLER_JIT_REQUIRED'; }
    }
    return 'INSTALLER_JIT_REQUIRED';
  }

  /** 明确区分需人操作的窗口/隐私门与可重试的启动、扫描等待。 */
  private versionActionBlock_(confirmingDelete: boolean = false, controllingTask: boolean = false): string {
    if (!this.startupAlive_ || !this.startupRouteVisible_ || this.showPrivacy || this.showMcErrorSheet
      || this.showPreLaunchSheet || (this.showDeleteConfirm && !confirmingDelete) || this.showVerifyOverlay || this.showVersionConfig
      || this.showVersionManager || this.showAccountListSheet || this.showMessages_ || this.showNetDiagSheet
      || this.showLogDialog || this.updateDialogCtrl_ !== null || AppStorage.get<boolean>('appInForeground') === false
      || AppStorage.get<boolean>('amclHostPageVisible') === false) return 'LAUNCHER_NOT_INTERACTIVE';
    if (!this.startupFinished_ || !this.launcherInitializationComplete_) return 'LAUNCHER_INITIALIZING';
    if (this.versionScanPending_) return 'VERSION_SCAN_PENDING';
    if (this.showTasksSheet && !controllingTask) return 'DOWNLOAD_TASKS_OPEN';
    return AppStorage.get<boolean>('amclHostPageVisible') === true && AppStorage.get<boolean>('appInForeground') === true
      ? '' : 'LAUNCHER_NOT_INTERACTIVE';
  }

  /** 版本操作使用当前首页的存储、任务和选中态；无法交互的页面不能替用户提交修改。 */
  private versionAccess_(): LauncherVersionAccess {
    return {
      filesDir: this.context.filesDir, root: (): string => this.mcRoot(),
      initialized: (): boolean => this.startupAlive_ && this.launcherInitializationComplete_,
      ready: (): boolean => this.versionActionBlock_() === '',
      blockReason: (): string => this.versionActionBlock_(),
      taskBlock: (): string => this.versionActionBlock_(false, true),
      selected: (): string => {
        const pref=this.getPrefManager_();
        const selected = pref.strictLauncherField('mcVersion') as string;
        if (selected!==this.mcVersion) throw new Error('当前实例选择尚未确认');
        return this.availableVersions.includes(selected) ? selected : '';
      },
      inventory: (): Promise<LocalVersionInventory> => readLocalVersionInventory(this.mcRoot(), (): string[] => this.getPrefManager_().strictVersionOrder()),
      catalog: this.versionService_, loaders: this.versionLoaders_, registry: this.registry,
      supportedLoaders: (): ModLoaderType[] => panelLoaderTypes(this.versionLoaders_),
      loaderAdmission: (game: string, loader: ModLoaderType | null): string => this.loaderAdmission_(game, loader),
      suggestedName: suggestedVersionName,
      companion: async (game: string): Promise<VersionCompanionSelection | null> => {
        if (!DownloadManager.instance().isCaBundleInitialized()) return null;
        const repo = fabricApiRepository(() => this.modSource, () => this.cacheRemoteMeta);
        const selection = await loadFabricApiSelection(repo, game);
        if (selection.version === null) return null;
        return { version: selection.version, iconUrl: await loadFabricApiIcon(repo) };
      },
      select: (version: string): Promise<boolean> => this.selectManagedVersion_(version),
      install: (gameVersion: string, versionName: string, loader: ModLoaderType | null,
        loaderVersion: string, api: RemoteVersion | null, apiIcon: string = ''): VersionInstallation =>
        this.beginDownload(gameVersion, loader, loaderVersion, versionName, api, apiIcon)
    };
  }

  /** 系统脚本绑定本窗口的实际业务所有者；异步操作复查目标与准入。 */
  private bindLibrarySkill_(): void {
    const ui: LibraryUi={
      current: (): boolean => this.startupAlive_ && !this.showPrivacy && AppStorage.get<boolean>('appInForeground') === true,
      configureScene: (choice: string): Promise<Record<string, Object>> => this.configureShore_(choice),
      homeSummary: (): Record<string,Object> => ({ 'state':'ready',
        'selected':this.availableVersions.includes(this.mcVersion) ? this.mcVersion : '', 'accountType':this.accountTypeLabel,
        'jdk':this.effectiveJdkVersion,'memoryMiB':this.mcXmx,'jdkReady':this.jdkReady,
        'isolation':this.versionIsolation || isIsolatedModpackInstance(this.mcRoot(),this.mcVersion),
        'instanceCount':this.availableVersions.length,'installedModCount':this.installedModsCount,'lastPlayedAt':this.lastPlayedAt,
        'recentActivities':this.recentActivities.map((r):Record<string,Object>=>({'activityId':r.startedAt,'title':r.title ?? '', 'status':r.status})),
        'storeAction':DistributionPolicy.isStore()?this.storeManagerAction_:'' }),
      open:(page:string,name:string):Promise<boolean>=>this.openLibrarySection_(page,name),
      loader:(version:string):string=>resolveInstalledLoaderInfo(this.mcRoot(),version).key,
      showCatalogVersion:(game:string,category:string):void=>this.showCatalogVersion_(game,category),
      graphicsResult:(activity:number):Record<string,Object>=>this.graphicsAttempts_(activity),
      effectiveSettings:(version:string):Record<string,Object>=>{
        const prefs=this.getPrefManager_(), raw=prefs.strictVersionOverride(version), conf=prefs.resolveLaunch(version,true);
        const isolated=prefs.strictLauncherField('versionIsolation') as boolean, jdk=prefs.strictLauncherField('jdkVersion') as string;
        const applied=this.getLaunchCoordinator_().resolvePlan({mcVersion:version,mcDir:this.mcRoot(),versionIsolation:isolated,
          userPreferredJdk:jdk,overrideJdkVersion:conf.jdkVersion,effectiveXmx:conf.xmx});
        return {'effectiveJdk':applied.jdkVersion,'memoryMiB':conf.xmx,'effectiveResolution':resolveResolutionPercent(conf.renderScalePercent,splitJvmArguments(conf.customJvmArgs)),
          'effectiveLanguage':conf.gameLanguage,'isolated':isolated || isIsolatedModpackInstance(this.mcRoot(),version),
          'hasCustomJvmArgs':raw.customJvmArgs.length>0,'jvmRevision':GraphicsRecoveryStore.preferenceHash(raw.customJvmArgs)};
      },
      reorder:(order:string[]):Promise<boolean>=>this.onReorderVersions(order),
      currentOrder:():string[]=>{
        const pref=this.getPrefManager_();
        return pref.strictVersionOrder();
      },
      launch:(target:string,observer:LaunchAttemptObserver):Promise<void>=>this.startObservedGame_(target,observer),
      focus:():Promise<boolean>=>this.returnExistingGame_(),
      window:(activity:number,ownerPid:number):Record<string,Object>=>{
        const host=existingGameSessionHost()
        return {'ownerPid':ownerPid,'ownerAlive':ownerPid>0?testNapi.desktopProcessAlive(ownerPid):-1,
          'windowId':host?.runningWindow(activity) ?? 0,'visibility':host?.runningWindow(activity)?'attached':'unobserved'}
      },
      storeAction:():string=>DistributionPolicy.isStore()?this.storeManagerAction_:'',
      performStoreAction:(awaitUser:()=>void):Promise<SkillFields>=>this.handleStoreManagerAction_(awaitUser),
      runningAllowed:():boolean=>this.canRunGame_,
      repair:(version:string):Record<string,Object>=>this.repairVersionFiles(version),
      verify:async(version:string):Promise<Record<string,Object>>=>{
        const report=await this.verifyVersionFilesFull(version);
        if (!report) return {'state':'failed','reason':'verificationFailed'};
        return {'state':report.hadMeta?'ready':'unknown','metadataAvailable':report.hadMeta,'checked':report.total,
          'missing':report.missing.length,'corrupt':report.corrupted.length,'missingAssets':report.assetsMissing,'totalAssets':report.assetsTotal};
      },
      cleanOrphans:(names:string[],all:boolean,method:string):Promise<Record<string,Object>>=>this.cleanOrphans_(names,all,method),
      confirm:async(message:string):Promise<boolean>=>{
        const decision=await this.getUIContext().getPromptAction().showDialog({
          onWillAppear: (): void => { this.dockBehavior_?.dialog(true) }, onDidDisappear: (): void => { this.dockBehavior_?.dialog(false) },
          title:message,buttons:[
          {text:'取消',color:this.theme.textSecondary as string},{text:'确认',color:this.theme.errorText as string}]}).catch(():undefined=>undefined)
        return decision?.index===1
      }
    }
    const library=new LauncherLibrary(():LauncherVersionAccess=>this.versionAccess_(),():LauncherManagementAccess=>this.managementAccess_(),ui)
    LauncherSkillBus.bind('library',this,(method:string,args:Record<string,Object>):Promise<Record<string,Object>>=>library.run(method,args))
    LauncherSkillBus.bindOpener('versionPanel',this,(_method:string,args:Record<string,Object>):boolean=>{
      const instance=args['instance']
      if (typeof instance!=='string' || !this.availableVersions.includes(instance) || this.versionActionBlock_() || !ui.current()) return false
      this.versionManagerInitialStep='detail'; this.installedResourcesTargetVersion=instance; this.showVersionManager=true;return true
    })
    LauncherSkillBus.bindOpener('history',this,(method:string,_args:Record<string,Object>):boolean=>{
      if (method!=='listActivityHistory' || this.versionActionBlock_() || !ui.current()) return false
      this.openLibrarySection_('history','').catch(()=>{})
      return true
    })
    LauncherSkillBus.bindOpener('taskPanel',this,(method:string,_args:Record<string,Object>):boolean=>{
      if ((method!=='listDownloadQueue' && method!=='listModpackRecovery') || this.versionActionBlock_() || !ui.current()) return false
      this.showTasksSheet=true;return true
    })
    for (const domain of ['worlds','instanceFiles','gameExport','browse','installedResources']) {
      LauncherSkillBus.bindOpener(domain,this,(method:string,args:Record<string,Object>):boolean=>{
        if (this.versionActionBlock_() || !ui.current()) return false
        if (domain==='browse') {
          const local=method==='chooseLocalModpack';
          const kind=local?'modpack':args['kind']
          if ((!local && method!=='searchResources' && method!=='listResourceTargets') || typeof kind!=='string' || !['mod','resourcepack','shader','modpack'].includes(kind)) return false
          this.jumpToDownloadSub(this.resourceKindToDlSubTab(kind as ResourceKind))
          return true
        }
        const instance=args['instance']
        if (domain==='gameExport' && method==='getExportTask' && typeof args['taskId']==='string') {
          const task=getGameExportCoordinator().getTask();
          if (!task || task.id!==args['taskId'] || task.request.versionId!==instance) return false;
          this.openStoreExport_(task.request.versionId,task.id); return true;
        }
        if (typeof instance!=='string' || !this.availableVersions.includes(instance)) return false
        if (domain==='installedResources'){
          const kind=args['kind']
          if (method!=='listInstalledResources' || typeof kind!=='string' || !['mod','shader','resourcepack','datapack'].includes(kind)) return false
          this.openInstalledResourcesSheet(instance,kind as ResourceKind); return true
        }
        if (domain==='gameExport') {
          if (method!=='getExportPlan') return false
          this.openStoreExport_(instance); return true
        }
        if (method!=='listWorlds' && method!=='listInstanceFiles') return false
        this.versionManagerInitialStep=domain==='worlds'?'saves':'files'
        this.installedResourcesTargetVersion=instance; this.showVersionManager=true
        return true
      })
    }
  }

  /** 只接受具名业务目的地和已核实的本地实例，文件路径不来自脚本参数。 */
  private async openLibrarySection_(page:string,name:string):Promise<boolean> {
    if (name) {
      if (!this.availableVersions.includes(name)) return false
      if (page==='export') {
        await this.getUIContext().getRouter().pushUrl({url:'pages/GameExportPage',params:{'mcRoot':this.mcRoot(),'versionId':name,'versionIsolation':this.versionIsolation}})
        return true
      }
      if (['detail','saves','files','jvm','language','resolution','jdk'].includes(page)) {
        if (!this.canRunGame_ && ['jvm','jdk','resolution','language'].includes(page)) return false
        this.versionManagerInitialStep=page; this.installedResourcesTargetVersion=name; this.showVersionManager=true
        return true
      }
      if (['mod','shader','resourcepack','datapack'].includes(page)) {
        this.openInstalledResourcesSheet(name,page as ResourceKind); return true
      }
      return false
    }
    if (page==='home') return this.managementAccess_().home()
    else if (page==='accounts') this.showAccountListSheet=true
    else if (page==='versions') { this.versionManagerInitialStep='list'; this.showVersionManager=true }
    else if (page==='installedMods') this.openInstalledResourcesSheet(this.mcVersion,ResourceKind.MOD)
    else if (page==='download') this.jumpToDownloadSub(0)
    else if (['mod','modpack','shader','resourcepack'].includes(page)) this.jumpToDownloadSub(this.resourceKindToDlSubTab(page as ResourceKind))
    else if (page==='settings') { this.tabController.changeIndex(2); this.currentTab=2 }
    else if (page==='tasks') this.showTasksSheet=true
    else if (page==='network') this.showNetDiagSheet=true
    else if (page==='history') await this.getUIContext().getRouter().pushUrl({url:'pages/DownloadHistoryPage'})
    else if (page==='messages') this.showMessages_=true
    else return false
    return true
  }

  /** 残留清理共用写租约、库存复验与目录保护。玩家入口保留原生确认。 */
  private orphanCleanupAccess_(method:string=''):OrphanCleanupAccess {
    return {
      root:():string=>this.mcRoot(),
      current:():boolean=>this.startupAlive_ && this.startupRouteVisible_ && !this.showPrivacy && !this.showDeleteConfirm &&
        !this.versionScanPending_ && !this.managementAccess_().gameBusy() && AppStorage.get<boolean>('appInForeground')===true,
      inventory:():Promise<LocalVersionInventory>=>this.versionAccess_().inventory(),
      reserved:(root:string,targets:string[]):boolean=>listMcInstallRecovery(this.context.filesDir,root).some(record=>targets.includes(record.versionName)) ||
        this.registry.listAll().some(view=>!isTerminalState(view.state) && view.activityMcDir===root &&
          targets.some(target=>view.id==='mc:'+target || view.id==='repair:'+target || view.title===target)),
      confirm:async(message:string):Promise<boolean>=>{
        if (method) LauncherSkillBus.awaitingUser(method);
        const choice=await this.getUIContext().getPromptAction().showDialog({
          onWillAppear: (): void => { this.dockBehavior_?.dialog(true) }, onDidDisappear: (): void => { this.dockBehavior_?.dialog(false) },
          title:'清理残留实例',message:message,buttons:[
          {text:'取消',color:this.theme.textSecondary as string},{text:'清理',color:this.theme.errorText as string}]}).catch(():undefined=>undefined)
        return choice?.index===1
      }
    }
  }

  private async cleanOrphans_(names:string[],all:boolean=true,method:string=''):Promise<Record<string,Object>> {
    return this.publishOrphanCleanup_(await clearOrphanInstances(this.orphanCleanupAccess_(method),names,all));
  }

  /** 完成后回读真实库存，界面与 QA 使用同样的清理结果。 */
  private async publishOrphanCleanup_(answer:Record<string,Object>):Promise<Record<string,Object>> {
    if (answer['state']!=='cancelled') {
      this.statusMsg=answer['state']==='ready'?'已清理已确认的残留目录':
        answer['reason']==='userContentPresent'?'残留实例含其他文件，请在版本文件夹中核对后逐项处理。':
        answer['state']==='partial'?'部分目录未清理，请重新检查。':'目录已变化或正在使用，本次未清理。'
      await this.scanVersions()
    }
    return answer
  }

  private showCatalogVersion_(version:string,category:string):void {
    this.configGameVersion=version;this.configGameCategory=category;this.showVersionConfig=true
  }

  /** 自恢复是否真的派发，从同一根活动的保留票据核对，不触发任何重试。 */
  private graphicsAttempts_(activity:number):Record<string,Object> {
    const folder=this.context.filesDir+'/graphics-recovery'
    if (!fs.accessSync(folder)) return {'state':'unavailable','reason':'noGraphicsTicket'}
    const attempts:Record<string,Object>[]=[]
    for (const filename of fs.listFileSync(folder)) {
      if (!/^[a-f0-9-]{36}\.request\.json$/.test(filename)) continue
      const id=filename.split('.')[0]
      const ticket=GraphicsRecoveryStore.ticket(this.context.filesDir,id)
      if (!ticket || ticket.rootActivityId!==activity || ticket.mcDir!==this.mcRoot()) continue
      const outcome=GraphicsHistoryStore.outcome(this.context.filesDir,id)
      // 领取文件和下一次实际尝试是独立证据。读取不会重开票据，也不会把领取推断为成功。
      const claimed=GraphicsRecoveryStore.claimed(this.context.filesDir,ticket)
      const failure=claimed ?? GraphicsRecoveryStore.failure(this.context.filesDir,id)
      attempts.push({'activityId':ticket.activityId,'rootActivityId':ticket.rootActivityId,'attempt':ticket.attempt,'instance':ticket.version,
        'retryProfile':ticket.retryProfile, 'failureCode':failure?.code ?? outcome?.code ?? '',
        'outcome':outcome?.status ?? 'unknown', 'stage':outcome?.stage ?? failure?.stage ?? '',
        'profile':outcome?.profile ?? failure?.profile ?? '', 'savedOutcome':outcome!==undefined,
        'retryClaimed':claimed!==undefined})
    }
    return attempts.length?{'state':'ready','attempts':attempts}:{'state':'unavailable','reason':'noRetainedTickets'}
  }

  private async scanVersions(): Promise<void> {
    const epoch: number = ++this.versionScanEpoch_;
    this.versionScanPending_ = true;
    this.storeScanError_ = ''
    // 版本集合可能变化（新装/删除/重命名整合包等）→ 清 loader 解析缓存，避免读到旧结果
    invalidateInstalledLoaderCache()
    let versionsDir = this.mcRoot() + '/versions'
    const inventory = await readLocalVersionInventory(this.mcRoot(), (): string[] => this.getPrefManager_().versionOrder)
    if (!this.startupAlive_ || epoch !== this.versionScanEpoch_ || versionsDir !== this.mcRoot() + '/versions') {
      if (epoch === this.versionScanEpoch_) this.versionScanPending_ = false;
      return;
    }
    const previousVersion: string = this.mcVersion;
    // 首页扫描已识别的提交尾部才需收尾；正常旧实例无需额外遍历安装历史。
    for (const name of inventory.committedPending ?? []) {
      try { finishCommittedMcInstall(this.context.filesDir, this.mcRoot(), name); }
      catch (e) { AppLogger.warn(TAG, '已提交安装记录稍后重试', e as Error, LOG_DOMAIN_DOWNLOAD); }
    }
    // 排序：用户拖拽自定义顺序优先；新下载（未在自定义顺序里）按 mtime 倒序排在最上面。
    this.storeScanError_ = inventory.error
    this.availableVersions = inventory.installed
    const orphans = inventory.orphans
    this.orphanVersionDirs = orphans
    if (this.availableVersions.length > 0 && this.availableVersions.indexOf(this.mcVersion) < 0) {
      this.mcVersion = this.availableVersions[0]
    } else if (DistributionPolicy.isStore() && this.availableVersions.length === 0 && orphans.length > 0 && !orphans.includes(this.mcVersion)) {
      this.mcVersion = orphans[0]
    }
    this.versionScanPending_ = false;
    this.updateJdkReadyState();
    if (previousVersion !== this.mcVersion) this.savePreferences();
    this.scanInstalledModsCount()
    this.refreshStoreManager_()
  }

  /** 管理态仅消费异步真实核验；代次和源身份绑定，旧响应不能把切换后的版本标为完整。 */
  private forceStoreSourceRecheck_(): void {
    if (!DistributionPolicy.isStore()) return
    // 文件内容变化不一定改变版本ID库存。先撤销旧资格；隐藏页不启动检查，返回时再核验。
    this.storeCheckSignature_ = ''
    this.storeReadyVersions_ = []
    if (!this.launcherWorkVisible_) { this.storeCheckGeneration_++; return }
    this.refreshStoreManager_(true)
  }

  /** 文件浏览器及资源面板共用这一真实回调，不额外重扫版本目录或复制修改源文件。 */
  private onVersionFilesChanged_(): void {
    this.scanInstalledModsCount()
    this.forceStoreSourceRecheck_()
  }

  private configureConfirmedJdkSource_(): void {
    RuntimeCatalogRepository.instance(this.context).configure(this.jdkChannel,this.jdkSource,this.jdkWebEnabled)
      .then((): void => { this.updateJdkReadyState(); this.checkRuntimeUpdates_(true); })
      .catch((error: Error): void => { this.jdkCatalogStatus = '更新 JDK 来源失败：'+error.message; });
  }

  private async selectManagedVersion_(version: string): Promise<boolean> {
    const root = this.mcRoot();
    return this.saveLauncherChange_({'mcVersion':version}, (): void => {
      this.mcVersion = this.getPrefManager_().mcVersion;
      this.updateJdkReadyState();
      this.scanInstalledModsCount();
      this.forceStoreSourceRecheck_();
    }, (): boolean => this.mcRoot() === root);
  }

  private async changeManagedIsolation_(enabled: boolean): Promise<boolean> {
    return this.saveLauncherChange_({'versionIsolation':enabled}, (): void => {
      this.versionIsolation = this.getPrefManager_().versionIsolation;
      // 工作目录随已保存开关改变，立即从当前版本重算首页模组数和商店导出资格。
      this.onVersionFilesChanged_();
    });
  }

  /**
   * 可见首页在所有产品订阅进程内导出通知。内嵌Sheet关闭不会触发onPageShow，
   * 因此终态及历史add耐久完成后的稳定通知都须重新投影LRU；每个字节的活动进度
   * 只读取内存任务，不读历史、不盘点源。store额外消费原有管理行动，其余产品不进入源扫描。
   * 注册幂等，生命周期继续由既有onPageHide/aboutToDisappear解除，不创建第二套监听或轮询。
   */
  private observeExportActivities_(): void {
    if (!this.launcherWorkVisible_ || this.storeExportUnsubscribe_ !== null) return
    this.storeExportUnsubscribe_ = getGameExportCoordinator().subscribe((): void => {
      if (!this.launcherWorkVisible_) return
      const task = getGameExportCoordinator().getTask()
      if (task !== null && (task.state === 'succeeded' || task.state === 'failed' || task.state === 'cancelled')) {
        this.refreshRecentActivities_()
      }
      if (DistributionPolicy.isStore()) this.refreshStoreManager_()
    })
  }

  private refreshStoreManager_(force: boolean = false): void {
    // 挂载首页共用的轻量订阅后才判断store策略，default仍在下方guard返回，不做源检查。
    this.observeExportActivities_()
    if (!DistributionPolicy.isStore() || !this.launcherWorkVisible_) return
    const root: string = this.mcRoot()
    const version: string = this.mcVersion
    const tasks = this.registry.listAll()
    const task = getGameExportCoordinator().getTask()
    const exporting: boolean = task !== null && (task.state === 'running' || task.state === 'cancelling')
    let session = false
    let unknownSession = false
    try {
      const remote: number = testNapi.desktopGameProcessState(this.context.filesDir, 0)
      session = testNapi.mcIsRunning() || remote === 1
      unknownSession = remote < 0
    } catch (_) { unknownSession = true }
    this.storeHasSession_ = session
    const busy: boolean = session || unknownSession || tasks.some((view): boolean => !isTerminalState(view.state))
    if (exporting) {
      this.storeCheckGeneration_++
      this.storeCheckSignature_ = ''
      this.storeManagerAction_ = 'progress'
      this.storeManagerStatus_ = '导出任务进行中，点击查看进度。'
      return
    }
    if (this.storeScanError_.length > 0) {
      this.storeCheckGeneration_++
      this.storeCheckSignature_ = ''
      this.storeReadyVersions_ = []
      this.storeManagerAction_ = 'storage'
      this.storeManagerStatus_ = '无法读取游戏目录：' + this.storeScanError_
      return
    }
    if (busy) {
      this.storeCheckGeneration_++
      this.storeCheckSignature_ = ''
      this.storeReadyVersions_ = []
      this.storeManagerAction_ = session ? 'session' : unknownSession ? 'check' : 'downloads'
      this.storeManagerStatus_ = session ? '已有游戏运行；返回游戏退出后重新检查并导出。' : unknownSession ? '暂时无法确认游戏空闲，请稍后重新检查。' : '下载或资源任务尚未结束，请先处理任务。'
      return
    }
    const candidates: string[] = this.availableVersions.concat(this.orphanVersionDirs)
    const signature: string = root + '\n' + version + '\n' + String(this.versionIsolation) + '\n' + candidates.join('\n')
      + '\n' + tasks.map((view): string => view.id + ':' + view.state).join('|')
    if (!force && signature === this.storeCheckSignature_) return
    this.storeCheckSignature_ = signature
    const generation: number = ++this.storeCheckGeneration_
    this.storeReadyVersions_ = []
    this.storeManagerAction_ = candidates.length > 0 ? 'checking' : 'download'
    this.storeManagerStatus_ = candidates.length > 0 ? '正在核验游戏文件；无需登录或安装运行时。' : '下载游戏版本后，可管理文件并导出到电脑。'
    if (candidates.length === 0) return
    const ordered: string[] = candidates.includes(version) ? [version].concat(candidates.filter((id: string): boolean => id !== version)) : candidates
    this.checkStoreVersions_(root, version, ordered, generation)
  }

  private async checkStoreVersions_(root: string, selected: string, candidates: string[], generation: number): Promise<void> {
    const ready: string[] = []
    let selectedIssue = ''
    let selectedMissing = false
    for (const version of candidates) {
      if (generation !== this.storeCheckGeneration_) return
      try {
        const source = await getGameExportCoordinator().inspectSource(root, version, this.versionIsolation)
        // 标准包只核源就绪；Windows完整包补依赖和接收端限制留给用户选择后的导出向导。
        source.request.format = 'modrinth'
        source.request.launcher = 'hmcl'
        const preview = await getGameExportCoordinator().checkPlan(source.request, false)
        const errors = preview.issues.filter((issue): boolean => issue.severity === 'error')
        if (errors.length === 0) ready.push(version)
        else if (version === selected) {
          selectedIssue = errors[0].message
          selectedMissing = errors.some((issue): boolean => issue.code === 'SOURCE_FILE_INVALID')
        }
      } catch (error) {
        if (version === selected) {
          selectedIssue = (error as Error).message
          selectedMissing = (error as BusinessError).code === 13900002
        }
      }
      if (generation !== this.storeCheckGeneration_ || root !== this.mcRoot() || selected !== this.mcVersion) return
      this.storeReadyVersions_ = ready.slice()
      this.storeManagerAction_ = storeManagerAction({ checking: true, currentReady: ready.includes(selected),
        otherReady: ready.length > 0, hasCandidates: true, busy: false, failed: false, exporting: false })
      if (ready.includes(selected)) {
        this.storeManagerStatus_ = '版本文件核验通过，可选择完整包或标准整合包。'
        return
      }
      if (ready.length > 0) {
        this.storeManagerStatus_ = '当前版本尚未就绪，可选择其他已核验版本。'
        return
      }
    }
    if (generation !== this.storeCheckGeneration_) return
    this.storeManagerAction_ = storeManagerAction({ checking: false, currentReady: ready.includes(selected),
      otherReady: ready.length > 0, hasCandidates: true, busy: false, failed: selectedMissing, exporting: false })
    this.storeManagerStatus_ = ready.includes(selected) ? '版本文件核验通过，可选择完整包或标准整合包。' : ready.length > 0 ? '当前版本尚未就绪，可选择其他已核验版本。' : selectedIssue || '请选择版本并检查必需文件。'
  }

  private async openStoreExport_(version: string, taskId: string = ''): Promise<boolean> {
    try {
      const task = taskId.length > 0 ? getGameExportCoordinator().getTask() : null
      if (taskId && (!task || task.id !== taskId || task.request.versionId !== version)) return false
      await this.getUIContext().getRouter().pushUrl({ url: 'pages/GameExportPage', params: {
        'mcRoot': task?.request.mcRoot ?? this.mcRoot(), 'versionId': version,
        'versionIsolation': this.versionIsolation, 'taskId': taskId } })
      return true
    } catch (error) { this.safeToast_('无法打开导出：' + (error as Error).message); return false }
  }

  /** 两个入口等待原会话、路由或偏好所有者的结果；系统菜单弹出后交还原引用以便稍后取回决定。 */
  private async handleStoreManagerAction_(awaitUser: () => void = (): void => {}): Promise<SkillFields> {
    const action = this.storeManagerAction_
    const rejected:SkillFields = {'state':'failed','reason':'actionUnavailable'}
    const accepted:SkillFields = {'state':'accepted','action':action}
    if (!canPerformStoreManagerAction(action)) return rejected
    try {
      if (action === 'progress') {
        const task = getGameExportCoordinator().getTask()
        if (!task || (task.state !== 'running' && task.state !== 'cancelling')) return rejected
        return await this.openStoreExport_(task.request.versionId,task.id) ? accepted : rejected
      }
      if (action === 'export') return await this.openStoreExport_(this.mcVersion) ? accepted : rejected
      if (action === 'session') return await this.returnExistingGame_() ? accepted : rejected
      if (action === 'choose' || action === 'repair') {
        const version = this.mcVersion, root = this.mcRoot(), epoch = this.recoveryPresentationEpoch_
        const choices: string[] = action === 'choose' ? this.storeReadyVersions_.slice(0,6) : ['查看版本与文件','补全当前版本文件']
        if (!choices.length) { this.refreshStoreManager_(true); return rejected }
        const buttons: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
          {text:choices[0],color:this.theme.actionText as string}]
        for (let i=1; i<choices.length; i++) buttons.push({text:choices[i],color:this.theme.actionText as string})
        const menu = this.getUIContext().getPromptAction().showActionMenu({
          onWillAppear: (): void => { this.dockBehavior_?.dialog(true) }, onDidDisappear: (): void => { this.dockBehavior_?.dialog(false) },
          title:action === 'choose' ? '选择可导出的版本' : '版本文件需要补全',buttons:buttons})
        awaitUser()
        let index: number
        try { index=(await menu).index }
        catch (error) {
          // ArkUI 的取消拒绝携带 cancel，平台/上下文错误仍交给下方失败分支。
          if ((error as Error).message === 'cancel') return {'state':'cancelled'}
          throw error as Error
        }
        if (this.versionActionBlock_() || this.storeManagerAction_ !== action || this.mcRoot() !== root ||
          this.mcVersion !== version || this.recoveryPresentationEpoch_ !== epoch) return rejected
        if (!Number.isInteger(index) || index < 0 || index >= choices.length) return rejected
        if (action === 'choose') {
          const target = choices[index]
          return this.storeReadyVersions_.includes(target) && await this.selectManagedVersion_(target) ? accepted : rejected
        }
        if (index === 1) {
          const outcome = this.repairVersionFiles(version)
          return outcome['state'] === 'accepted' ? accepted : outcome
        }
        this.versionManagerInitialStep = 'list'; this.showVersionManager = true
      } else if (action === 'downloads') this.showTasksSheet = true
      else if (action === 'check') {
        // 强制检查在可见店版分支更新核验代次；隐藏/已退出的首页没有发起检查。
        const generation = this.storeCheckGeneration_
        this.refreshStoreManager_(true)
        if (this.storeCheckGeneration_ === generation) return rejected
      } else if (action === 'storage') { this.tabController.changeIndex(2); this.currentTab = 2 }
      else if (action === 'download' && !this.jumpToDownloadSub(0)) return rejected
      return accepted
    } catch (error) { this.safeToast_('无法打开管理操作：' + (error as Error).message); return rejected }
  }

  /** 既有Host可重新挂接；不能为了“返回”创建新的Host/JVM，真实新派发仍由服务收口。 */
  private async returnExistingGame_(observer?: LaunchAttemptObserver): Promise<boolean> {
    try {
      const host=existingGameSessionHost()
      if (host!==undefined && host.isRunning()) {
        // 前端重建前核对运行宿主和账本，实例可以使用自定义目录名，不能用 MC 基础版本替代。
        if (observer!==undefined) {
          const id=host.sessionActivity()
          const manifest=ledgerManifest(this.context.filesDir,id)
          if (manifest===null || manifest.state!==LedgerState.RUNNING || manifest.category!=='launch' ||
            manifest.activityId!==id || manifest.mcDir!==this.mcRoot() || manifest.gameVersionId!==this.mcVersion ||
            manifest.ownerPid!==testNapi.desktopProcessId()) { observer.stop('blocked','existing-session-identity-unverified'); return false }
          observer.bind(id,false)
          if (!observer.current()) return false
        }
        await this.getUIContext().getRouter().pushUrl({ url: 'pages/McGamePage' })
        observer?.sent(true)
        return true
      } else if (testNapi.desktopGameProcessState(this.context.filesDir, 0) === 1) {
        // 现有跨进程锁只告知被占用，没有返回持锁活动身份；定向操作不能认领任意现存子进程。
        if (observer!==undefined) { observer.stop('blocked','existing-session-identity-unverified'); return false }
        await this.context.startAbility({ bundleName: 'com.amcl.launcher', abilityName: 'GameAbility' })
        return true
      } else { observer?.stop('blocked','existing-session-ended'); this.safeToast_('原游戏会话已结束'); this.refreshStoreManager_(true); return false }
    } catch (error) { observer?.stop('unknown','focus-outcome-unknown'); this.safeToast_('无法返回游戏：' + (error as Error).message); return false }
  }

  /**
   * 合并"用户自定义拖拽顺序"与磁盘实际版本，产出版本列表显示顺序。
   * 纯排序逻辑已下沉到 feature_core 的 mergeVersionOrder（三层架构第4步）；本页只负责取
   * prefManager.versionOrder 传入并落 @State。
   */

  /** 用户在版本列表拖拽排序后：持久化新顺序并即时应用到 availableVersions。 */
  private async onReorderVersions(newOrder: string[]): Promise<boolean> {
    // 只保留当前确实存在的版本（防御：传入脏数据）
    let cleaned: string[] = []
    for (let v of newOrder) {
      if (this.availableVersions.indexOf(v) >= 0 && cleaned.indexOf(v) < 0) cleaned.push(v)
    }
    // 补回任何遗漏的现存版本（理论上不会发生）
    for (let v of this.availableVersions) {
      if (cleaned.indexOf(v) < 0) cleaned.push(v)
    }
    return this.saveLauncherChange_({'versionOrder':JSON.stringify(cleaned)}, (): void => {
      this.availableVersions = this.getPrefManager_().versionOrder;
    });
  }

  /**
   * 扫描当前选中版本的 mods/ 目录，仅取文件总数（含 .jar / .jar.disabled）。
   *
   * 跟 LocalModScanner 不同：
   *   - 不算 sha1，不调 Modrinth 反查 — 这里只为 HomeTab Quick Stats 的"已装模组"
   *     卡片提供一个数字，需要极快返回（每次 onPageShow / scanVersions 都要重算）。
   *   - 不读文件大小，不打开 jar — 单次磁盘 listFile + 字符串后缀判断即可。
   *
   * 实现走 utils/FileUtils.countFilesWithExtensions，与 VersionManagerSheet 详情资源格
   * 共用同一份扫描逻辑，避免两处统计结果不一致。
   *
   * 失败语义：目录不存在 / 权限错误 → 0；不抛异常。
   */
  private scanInstalledModsCount(): void {
    if (!this.availableVersions.includes(this.mcVersion)) {
      this.installedModsCount = 0
      return
    }
    let mcDir = this.mcRoot()
    let dir = resolveInstanceGameDir(mcDir, this.mcVersion, this.versionIsolation) + '/mods'
    this.installedModsCount = countFilesWithExtensions(dir, ['.jar', '.jar.disabled'])
    if (DiagnosticPolicy.isDeveloperBuild()) hilog.debug(0x0000, 'INDEX',
      'scanInstalledModsCount ver=%{public}s dir=%{public}s count=%{public}d',
      this.mcVersion, dir, this.installedModsCount)
  }

  private detectVersionType(versionId: string): string {
    // 整合包/重命名版本名无 loader 关键字，读 version.json 内容判定（名字判得出时零 IO）。
    return resolveInstalledLoaderInfo(this.mcRoot(), versionId).displayName
  }

  /** 详情页与其他具名调用共享同一份版本覆盖。已选择的实例立即更新就绪提示。 */
  private async setManagedJdk_(version: string, choice: string): Promise<boolean> {
    try {
      const pref = this.getPrefManager_();
      await pref.saveVersionChoice(version,'jdk',choice);
      if (version === this.mcVersion) this.updateJdkReadyState();
      return pref.strictVersionOverride(version).jdkVersion === choice;
    } catch (error) {
      AppLogger.warn(TAG,'单版本 Java 设置保存失败',error,LOG_DOMAIN_LAUNCH);
      return false;
    }
  }

  /** 打开输入框或确认框时就冻结根、名称和物理目录，稍后换根或出现同名新目录必须重新选择。 */
  private prepareManagedRename_(version: string): VersionRenameConfirmation | undefined {
    const root = this.mcRoot()
    if (!this.availableVersions.includes(version) || this.managementAccess_().gameBusy()) return undefined
    const original = captureFileEntry(root, root + '/versions', 'versions', version)
    if (!original) return undefined
    return async (from: string, to: string): Promise<boolean> => from === version && await this.renameManagedVersion_(root, from, to, original)
  }

  /** 人与机器都在源和目标安装租约内复核原件，成功后维持相同的选中项和账本更新。 */
  private async renameManagedVersion_(root: string, oldVer: string, newVer: string, original: FileEntryCheck): Promise<boolean> {
    const directory=root+'/versions'
    if (!this.startupAlive_ || !this.startupRouteVisible_ || AppStorage.get<boolean>('appInForeground') !== true ||
      this.mcRoot()!==root || this.managementAccess_().gameBusy() || !this.availableVersions.includes(oldVer) ||
      newVer===oldVer || newVer!==newVer.trim() || validateVersionName(newVer)) return false
    const owner=newVersionInstallOwner()
    let releaseSource: (() => void) | undefined
    let releaseTarget: (() => void) | undefined
    let error=''
    try {
      releaseSource=claimVersionInstall(root,oldVer,owner)
      releaseTarget=claimVersionInstall(root,newVer,owner)
      if (this.managementAccess_().gameBusy() || !original(root,directory,'versions',oldVer) ||
        fs.accessSync(directory+'/'+newVer)) return false
      // 双租约直到目录和偏好全部确认后才释放。等待偏好队列期间再核实原件及用户当前选择。
      const selected = this.mcVersion === oldVer
      await this.getPrefManager_().renameInstance(root, oldVer, newVer, selected, (): boolean =>
        this.startupAlive_ && this.startupRouteVisible_ && AppStorage.get<boolean>('appInForeground') === true &&
        this.mcRoot() === root && (this.mcVersion === oldVer) === selected && !this.managementAccess_().gameBusy() &&
        original(root,directory,'versions',oldVer) && !fs.accessSync(directory+'/'+newVer))
    } catch (cause) { error=(cause as Error).message || '版本正在使用，无法重命名' }
    finally { releaseTarget?.(); releaseSource?.() }
    if (error) {
      // 失败：toast 具体原因；sheet 保持浮层让用户修改后重试。
      this.getUIContext().getPromptAction().showToast({ message: error, duration: 2000 })
      getTaskActivityOwner().recordSummary(ActivityCategory.VERSION_MANAGE, oldVer + ' → ' + newVer, ActivityStatus.FAILED, error)
      return false
    }
    // 若重命名的是当前选中版本，先把 mcVersion 指向新名再重扫——
    // 否则 scanVersions 发现"旧名已不在列表"会把当前版本回退到列表首项。
    if (!this.startupAlive_ || this.mcRoot() !== root) return true
    if (this.mcVersion === oldVer) this.mcVersion = newVer
    this.scanVersions()
    this.scanInstalledModsCount()
    this.getUIContext().getPromptAction().showToast({ message: '已重命名为「' + newVer + '」', duration: 1800 })
    getTaskActivityOwner().recordSummary(ActivityCategory.VERSION_MANAGE, oldVer + ' → ' + newVer, ActivityStatus.SUCCESS, '重命名版本')
    return true
  }

  /** 只交出具名页面操作，确认必须属于同一页面、同一目录与同一轮弹窗。 */
  private bindSettingsSkill_(): void {
    LauncherSkillBus.bindOpener('settingsNetwork',this,(): boolean => {
      if (this.versionActionBlock_() !== '') return false;
      AppStorage.setOrCreate('amcl_open_netdiag_nonce', Date.now());
      return true;
    });
    LauncherSkillBus.bindOpener('settings', this, (): boolean => {
      if (this.versionActionBlock_() !== '') return false;
      this.tabController.changeIndex(2);
      this.currentTab = 2;
      return true;
    });
    LauncherSkillBus.bindOpener('runtimeSlots', this, (): boolean => {
      if (this.versionActionBlock_() !== '') return false;
      this.jumpToDownloadSub(5);
      return true;
    });
    LauncherSkillBus.bindOpener('softwareUpdate', this, (): boolean => {
      if (this.versionActionBlock_() !== '' || DistributionPolicy.isStore()) return false;
      this.getUIContext().getRouter().pushUrl({url: 'pages/SoftwareUpdatePage'}).catch((): void => {});
      return true;
    });
  }

  private unbindSettingsSkill_(): void {
    LauncherSkillBus.unbindOpener('settingsNetwork',this);
    LauncherSkillBus.unbindOpener('settings', this);
    LauncherSkillBus.unbindOpener('runtimeSlots', this);
    LauncherSkillBus.unbindOpener('softwareUpdate', this);
  }

  private managementAccess_(): LauncherManagementAccess {
    return {
      root: (): string => this.mcRoot(),
      block: (pending: boolean, closingDownloads?: boolean): string => this.versionActionBlock_(pending, closingDownloads === true),
      inventory: (): Promise<LocalVersionInventory> => this.versionAccess_().inventory(),
      gameBusy: (): boolean => this.isRunning || this.storeHasSession_ || this.desktopPreparing ||
        existingGameSessionHost()?.isRunning() === true ||
        ((ProductInputProfile.selection().desktopWindow || ProductInputProfile.canChooseTabletProcess()) &&
          testNapi.desktopGameProcessState(this.context.filesDir, 0) !== 0),
      prepareOrphan: (version: string): Promise<OrphanCleanupPlan> =>
        prepareOrphanCleanup(this.orphanCleanupAccess_(), [version], false),
      removeOrphan: async (plan: OrphanCleanupPlan): Promise<Record<string,Object>> =>
        this.publishOrphanCleanup_(await applyOrphanCleanup(this.orphanCleanupAccess_(), plan)),
      prepareRename: (from: string): VersionRenameConfirmation | undefined => this.prepareManagedRename_(from),
      prompt: (version: string): number => this.confirmDeleteVersion(version),
      pending: (version: string, epoch: number): boolean =>
        this.showDeleteConfirm && this.pendingDeleteVersion === version && this.deleteEpoch_ === epoch,
      cancel: (): void => { this.showDeleteConfirm = false; this.pendingDeleteVersion = '' },
      remove: (): Promise<boolean> => this.executeDeleteVersion(),
      browse: (kind: ResourceKind): boolean => this.jumpToDownloadSub(this.resourceKindToDlSubTab(kind)),
      library: (version: string, kind: ResourceKind): void => this.openInstalledResourcesSheet(version, kind),
      accounts: (): void => { this.showAccountListSheet = true },
      home: (): boolean => {
        // 普通任务面板可收起。待确认的整合包、任务对话框继续归原所有者。
        if (this.showTasksSheet && (LauncherSkillBus.hasPendingDecision() ||
          this.registry.listAll().some(view => view.requiresConfirmation))) return false;
        this.closeDownloadTasks_();
        this.tabController.changeIndex(0); this.currentTab = 0;
        return true;
      },
      settings: (version: string): VersionLaunchOverride => {
        const pref=this.getPrefManager_();
        return pref.strictVersionOverride(version);
      },
      jdkChoices: (): string[] => this.jdkVersions.map((jdk: JdkVersionInfo): string => jdk.version),
      saveJdk: (version: string, value: string): Promise<boolean> => this.setManagedJdk_(version,value),
      saveResolution: (version: string, percent: number): Promise<void> =>
        this.getPrefManager_().saveResolutionScalePercent(percent, version)
    }
  }

  // 每次首页挂载拥有独立的破坏性操作确认域。
  private qaManagement_: ProductQaManagement = new ProductQaManagement()
  private deleteEpoch_: number = 0
  private deleteTarget_: FileEntryCheck | undefined = undefined
  private deletingVersion_: boolean = false
  @State pendingDeleteVersion: string = ''
  @State @Watch('syncDock_') showDeleteConfirm: boolean = false

  private confirmDeleteVersion(version: string): number {
    if (this.orphanVersionDirs.includes(version)) {
      this.cleanOrphans_([version],false)
      return -1
    }
    const root = this.mcRoot()
    const target = captureFileEntry(root, root + '/versions', 'versions', version)
    if (!target || this.deletingVersion_ || this.managementAccess_().gameBusy() || !this.availableVersions.includes(version)) {
      this.statusMsg = '无法删除：实例已改变或正在使用'
      return -1
    }
    this.deleteTarget_ = target
    this.deleteEpoch_++
    this.pendingDeleteVersion = version
    this.showDeleteConfirm = true
    return this.deleteEpoch_
  }

  private async executeDeleteVersion(): Promise<boolean> {
    const version = this.pendingDeleteVersion
    const target = this.deleteTarget_
    if (!version || !target || !this.showDeleteConfirm || this.deletingVersion_) return false
    const epoch = this.deleteEpoch_
    this.deletingVersion_ = true
    let removed = false
    const root = this.mcRoot()
    const dir = root + '/versions'
    const versionDir = dir + '/' + version
    try {
      // 玩家、开发 QA 与系统 Skill 的最后一次确认都在原实例的安装租约内执行。
      const release = claimVersionInstall(root, version, newVersionInstallOwner())
      try {
        const inventory = await this.versionAccess_().inventory()
        if (this.deleteEpoch_ !== epoch || !this.showDeleteConfirm || this.pendingDeleteVersion !== version ||
          !this.startupAlive_ || !this.startupRouteVisible_ || AppStorage.get<boolean>('appInForeground') !== true ||
          this.managementAccess_().gameBusy() || this.mcRoot() !== root || inventory.error ||
          !inventory.installed.includes(version) || !target(root, dir, 'versions', version)) {
          throw new Error('实例已改变或正在使用，请重新选择')
        }
        removeDirRecursive(versionDir)
        if (fs.accessSync(versionDir)) throw new Error('目录仍然存在，请检查文件占用或存储权限')
      } finally { release() }
      removed = true
      this.statusMsg = version + ' 已删除'
      await getTaskActivityOwner().recordSummary(ActivityCategory.VERSION_MANAGE, version, ActivityStatus.SUCCESS, '删除版本')
    } catch (e) {
      this.statusMsg = '删除失败: ' + (e as Error).message
      await getTaskActivityOwner().recordSummary(ActivityCategory.VERSION_MANAGE, version, ActivityStatus.FAILED, (e as Error).message)
    } finally {
      this.deletingVersion_ = false
      if (this.deleteEpoch_ === epoch) { this.pendingDeleteVersion = ''; this.showDeleteConfirm = false; this.deleteTarget_ = undefined }
    }
    await this.scanVersions()
    this.savePreferences()
    return removed
  }

  private deleteInstalledVersion(version: string) {
    this.confirmDeleteVersion(version)
  }

  /**
   * 打开"版本管理 Sheet"并直达资源管理步（同 sheet 第三步），目标版本 + 资源类型显式传入。
   *
   * 来源：HomeTab Quick Stats "已装模组" 卡 → kind=MOD, version=mcVersion。
   * （VersionManagerSheet 详情资源格的四个 cell 改为 sheet 内部横滑，不再走父组件回调。）
   *
   * 防御：版本 id 为空 / 没有任何已装版本时仍打开（让用户看到空态引导文案），不静默吞掉。
   */
  private openInstalledResourcesSheet(version: string, kind: ResourceKind): void {
    this.installedResourcesTargetVersion = version || ''
    this.installedResourcesKind = kind
    this.versionManagerInitialStep = 'resources'
    this.showVersionManager = true
  }

  // ==================== 业务逻辑 ====================

  /** 可选观察只绑定这次首页校验；同一校验结束后迟到的结果不能认领下一次派发。 */
  private launchObservation_: LaunchAttemptObserver | undefined = undefined
  private launchScope_: string = ''
  @State @Watch('syncDock_') private launchDispatching_: boolean = false

  private launchScopeKey_(): string {
    return JSON.stringify([this.mcRoot(), this.mcVersion, getAccountManager().getSelectedId(),
      this.graphicsPreferenceStamp_(), this.selectedJdkVersion, String(this.versionIsolation)])
  }

  private launchStillCurrent_(observer: LaunchAttemptObserver): boolean {
    return observer.current() && observer===this.launchObservation_ && this.launcherWorkVisible_ &&
      this.launcherWorkForeground_ && this.launchScopeKey_()===this.launchScope_ && this.canRunGame_ &&
      !this.versionScanPending_ && this.availableVersions.includes(this.mcVersion) && this.currentTab===0
  }

  /** 由产品别名选择开发适配器；普通页面入口保持同一启动方法。 */
  private async gameAction_(action: string, args: string, requestId: string): Promise<string> {
    return ProductQaGame.handle(this.context.filesDir, action, args, requestId,
      (target: string, observer: LaunchAttemptObserver): Promise<void> => this.startObservedGame_(target,observer))
  }

  private async startObservedGame_(target: string, observer: LaunchAttemptObserver): Promise<void> {
        if (!this.launcherWorkVisible_ || !this.launcherWorkForeground_ || this.currentTab!==0) { observer.stop('needsUser','launcher-not-foreground'); return }
        if (this.showPreLaunchSheet || this.launchDispatching_ || this.launchObservation_!==undefined || this.desktopPreparing) { observer.stop('blocked','launch-busy'); return }
        // 与选版、安装共用同一可交互条件，隐私确认、账号或错误弹窗都由用户先完成。
        if (!this.versionAccess_().ready()) { observer.stop('needsUser','launcher-unavailable'); return }
        if (!this.canRunGame_ || !getAccountManager().isReady()) { observer.stop('needsUser','launch-admission'); return }
        if (this.isMcDownloading_() || target!==this.mcVersion || !this.availableVersions.includes(target)) {
          observer.stop('blocked','target-not-ready'); return
        }
        if (this.isRunning || this.storeHasSession_ || existingGameSessionHost()?.isRunning()) {
          await this.returnExistingGame_(observer); return
        }
        this.launchMC(observer)
  }

  private launchMC(observer?: LaunchAttemptObserver) {
    // 一个已在预检或派发的启动只认领自己的回调。重复点击原按钮不抢走这笔意图。
    if (this.launchObservation_!==undefined || this.launchDispatching_) { observer?.stop('blocked','launch-busy'); return }
    if (!this.startupFinished_ || this.versionScanPending_) {
      observer?.stop('blocked','version-scan-pending'); this.safeToast_('正在刷新本地版本，请稍候');
      return;
    }
    if (this.storeHasSession_) {
      this.returnExistingGame_(observer)
      return
    }
    // 只拒绝新游戏，已运行会话由前面的原回流路径处理。
    if(MessageLifecycle.limit(this.context)){
      observer?.stop('blocked','app-update-required');
      const decision=this.announcements_.upgrade.active(Date.now());
      if(decision)this.openUpgradeRequirement_(decision,true);
      else{this.safeToast_('需要更新 AMCL 后再启动，请在消息与提醒中检查');this.announcements_.refresh(true).catch(()=>{});}
      return;
    }
    // 面向所有入口给出可操作的早期提示；真正的联网校验在游戏准备流程执行。
    const player = getAccountManager().getAvailableSelection();
    if (!(player instanceof MicrosoftAccount) || player.requiresSignIn()) {
      observer?.stop('needsUser', 'launch-admission')
      // 机器入口只返回等待用户；直接点启动则就地带回登录，不自动续启游戏。
      if (!observer) this.requestPlayerLogin_();
      else this.safeToast_('请在账号管理中登录微软账号')
      return
    }
    try { this.pendingRunAdmission_ = GameRunAdmission.capture(this.context) }
    catch (error) { observer?.stop('needsUser','launch-admission'); this.safeToast_((error as Error).message); return }
    // 标记本次会话已启动游戏：之后自动检查更新只刷红点、不再弹提示框（不打扰）。
    this.remoteStop_();
    this.announcements_.setPaused(true);
    MessageLifecycle.internalReturn();
    this.gameLaunchedThisSession = true
    let mcDir = this.mcRoot()
    // JDK 路由（按当前 MC 版本纪元）。注意：不再在此直接拦"JDK 未安装"并跳转——
    // 改由启动前校验 Sheet 统一呈现（JIT / 运行时环境 / 版本文件完整性三项），
    // 任一不过都不启动；全部通过才在 doLaunchAfterChecks 真正创建 JVM。
    //
    // 单版本设置：先解析该版本【实际生效】的启动配置（单版本覆盖 or 沿用全局），
    // 得到生效的 xmx / jdk / customJvmArgs（customJvmArgs 由 McGamePage 按 mcVersion 自行解析）。
    // 启动计划（版本隔离 gameDir + JDK 路由）下沉到 launch HAR 的 LaunchCoordinator（三层架构第四步）。
    let eff = this.getPrefManager_().resolveLaunch(this.mcVersion)
    let plan = this.getLaunchCoordinator_().resolvePlan({
      mcVersion: this.mcVersion,
      mcDir: mcDir,
      versionIsolation: this.versionIsolation,
      userPreferredJdk: this.selectedJdkVersion,
      overrideJdkVersion: eff.jdkVersion,
      effectiveXmx: eff.xmx,
    })
    const runtimeState = this.getJdkManager_().inspect(plan.jdkVersion);
    if (runtimeState.repairRequired && runtimeState.state !== 'user-import') {
      observer?.stop('needsUser','runtime-repair'); this.updateJdkReadyState();
      this.showRuntimeUpdateDialog_(true);
      return;
    }
    this.preLaunchGameDir = plan.gameDir
    this.preLaunchJdkVersion = plan.jdkVersion
    // 区间与"选了哪个 JDK"无关（单版本硬覆盖会绕过路由），所以独立取一次。
    this.preLaunchJdkRange = this.getJdkManager_().jdkRangeFor(this.mcVersion, mcDir)
    this.preLaunchXmx = plan.xmx
    this.launchScope_ = observer!==undefined ? this.launchScopeKey_() : ''
    this.launchObservation_ = observer
    this.showPreLaunchSheet = true
  }

  /**
   * "改用自动 JDK"（启动前 JDK 版本匹配警告里的一键修复）：把当前版本的单版本 JDK 覆盖改为
   * 自动，重新按纪元路由出兼容的 JDK，更新启动计划用的 preLaunchJdkVersion 并返回新版本号
   * （供 PreLaunchCheckSheet 用新值重跑校验）。
   */
  private async switchCurrentVersionJdkToAuto(): Promise<string> {
    const instance=this.mcVersion, root=this.mcRoot()
    if (!await this.setManagedJdk_(instance,JDK_AUTO) || this.mcVersion!==instance || this.mcRoot()!==root) return ''
    let newJdk = this.getLaunchCoordinator_().resolveJdk(this.mcVersion, this.mcRoot(), JDK_AUTO, this.selectedJdkVersion)
    this.preLaunchJdkVersion = newJdk
    this.updateJdkReadyState()
    AppLogger.info(TAG, `switchCurrentVersionJdkToAuto: ${this.mcVersion} -> ${newJdk}`, LOG_DOMAIN_LAUNCH)
    return newJdk
  }

  /**
   * 启动前校验里「一同下载 JDK」：enqueue JdkInstallTask 到统一下载系统（registry），
   * **不弹 DownloadTasksSheet**——进度由 PreLaunchCheckSheet 内联轮询 'jdk:<ver>' 显示。
   * jdkVersion 由 PreLaunchCheckSheet 传入（= 当前 MC 版本自动匹配出的版本，高版本=25）。
   * 装好后刷新 jdkReady；Sheet 侧 DONE 会自动重跑校验并继续启动。
   */
  private startInlineJdkDownload(jdkVersion: string): void {
    // 空区间没有可下载的推荐 JDK；也拒绝未知槽，避免把策略错误转成空任务 ID。
    if (!LaunchCoordinator.isSpecificJdk(jdkVersion)) {
      AppLogger.warn(TAG, 'Refusing inline download without a supported JDK selection', undefined, LOG_DOMAIN_LAUNCH)
      return
    }
    // 先定 activityId 再造任务：任务要拿它去绑 native 下载日志的归属
    let startedAt = Date.now()
    let task = new JdkInstallTask(jdkVersion, this.getJdkManager_(), startedAt)
    this.registry.enqueue(task).then(() => {
      this.updateJdkReadyState()
    }).catch((e: Error) => {
      AppLogger.warn(TAG, `inline JDK download failed: ${jdkVersion}`, e, LOG_DOMAIN_LAUNCH)
    })
  }

  /** 手机横屏只改变可见外框与宿主尺寸，原有锚点和专属返回拦截不随方向重建。 */
  private adaptiveSheetOptions(bgColor: ResourceColor): SheetOptions {
    const center: boolean = centerSheetForLayout(this.deviceForm, this.appBreakpoint)
    return fitPhoneSheet({
      height: detailSheetHeightForLayout(this.deviceForm, this.appBreakpoint, this.bottomSafeHeight, this.topSafeHeight, this.phoneSheetHeightPercent_),
      width: sheetWidthForLayout(this.deviceForm, this.appBreakpoint),
      dragBar: !center,
      showClose: false,
      backgroundColor: bgColor,
      blurStyle: BlurStyle.NONE,
      preferType: center ? SheetType.CENTER : SheetType.BOTTOM,
    }, phoneSheetCard(this.deviceForm, this.sheetWindowWidth_, this.sheetWindowHeight_,
      this.topSafeHeight, this.bottomSafeHeight, this.phoneSheetHeightPercent_))
  }

  /**
   * 仅版本管理宿主增加关闭接缝，其余 Sheet 继续使用统一的尺寸与系统交互。
   * onWillDismiss 自 API 12 提供，涵盖系统 Back、手势及遮罩；注册后由内容确认
   * 是否关闭。历史名称虽为Export，实际承接版本管理当前编辑器/导出层的统一退出
   * handler；JVM草稿、保存中及导出选择均须先由内容确认，不能先销毁再补询问。
   */
  private versionManagerSheetOptions_(): SheetOptions {
    const options: SheetOptions = this.adaptiveSheetOptions(this.theme.bgCard)
    options.onWillDismiss = (action: DismissSheetAction): void => {
      const dismissExport: ((back?: boolean) => void) | undefined = this.versionExportDismiss_
      if (dismissExport !== undefined) dismissExport(action.reason === DismissReason.PRESS_BACK)
      else action.dismiss()
    }
    return options
  }

  /**
   * 启动前三项校验全通过后真正启动游戏（导航 / 创建 JVM）。
   *
   * 交互：先收起校验 Sheet（失败时不会走到这里，所以"失败不收回"天然成立），
   * 等收回动画播放完（~300ms）再真正拉起游戏，避免 Sheet 还没缩回去就被
   * McGamePage 盖住的突兀感。
   *
   * 从旧 launchMC 提取：把"记录上次游戏 + startAbility/pushUrl"延后到校验通过之后，
   * 这样校验失败时不会误记一次"已游玩"（lastPlayedAt 只在真正进游戏时写）。
   */
  private doLaunchAfterChecks(observer?: LaunchAttemptObserver) {
    if (observer!==this.launchObservation_) return
    if (observer!==undefined && !this.launchStillCurrent_(observer)) {
      observer.stop('blocked','launch-context-changed'); this.launchObservation_=undefined; this.showPreLaunchSheet=false; return
    }
    const admission: string = this.pendingRunAdmission_
    try { GameRunAdmission.assertToken(this.context, admission) }
    catch (error) { observer?.stop('blocked','launch-admission'); this.launchObservation_=undefined; this.showPreLaunchSheet = false; this.safeToast_((error as Error).message); return }
    // 先通知壁纸交回渲染资源，再收起预检。即使派发到另一个前台窗口也不保留场景线程。
    this.shoreInput_.stopForGame()
    this.launchDispatching_ = true
    observer?.stop('dispatching','')
    this.showPreLaunchSheet = false
    // 2) 等收回动画播放完再启动。300ms ≈ bindSheet 默认收起时长。
    setTimeout(() => { this.performLaunch(undefined, admission, observer).catch((e: Error) => {
      observer?.stop('unknown','dispatch-outcome-unknown')
      AppLogger.error(TAG, 'Launch dispatch failed', e, LOG_DOMAIN_LAUNCH)
      this.getUIContext().getPromptAction().showToast({ message: '启动准备失败：' + e.message })
    }).finally((): void => { if (observer===this.launchObservation_) { this.launchObservation_=undefined; this.launchDispatching_=false } }) }, 300)
  }

  /**
   * 保存派发失败原文并请求owner核验父意图能否撤回。错误保存失败不能继续删除
   * 快照或消费义务，也不能覆盖原始派发异常；调用方仍向用户报告该次启动失败。
   */
  private async retainLaunchDispatchFailure_(activityId: number, intentToken: string, stage: string,
    error: Error): Promise<boolean> {
    try {
      return await SessionRecoveryRuntime.reportLaunchDispatchFailure(this.context, activityId, intentToken, stage, error)
    } catch (persistenceError) {
      AppLogger.warn(TAG, 'Launch dispatch evidence persistence deferred; original intent retained', persistenceError, LOG_DOMAIN_LAUNCH)
      return false
    }
  }

  /** 派发前立即发布本局内存边界。诊断持久化的失败和等待都不能占用玩家的启动操作。 */
  private observeGameDispatch_(id: number, token: string): void {
    // 图形恢复等路径可跳过预检，交接处再次幂等停止。生命周期回调核对游戏锁后才允许重开。
    this.shoreInput_.stopForGame()
    try {
      SessionRecoveryRuntime.coordinator(this.context).trackLaunch(id, token).catch((error: Error): void => {
        try { AppLogger.warn(TAG, 'Game launch diagnostics deferred', error, LOG_DOMAIN_LAUNCH, id); } catch (_) {}
      });
    } catch (error) {
      try { AppLogger.warn(TAG, 'Game launch diagnostics unavailable', error, LOG_DOMAIN_LAUNCH, id); } catch (_) {}
    }
  }

  /** 真正拉起游戏（新窗口 startAbility 或内嵌 pushUrl McGamePage）。 */
  @State @Watch('syncDock_') private desktopPreparing: boolean = false
  private pendingDesktopSnapshot: string = ''
  private async performLaunch(recovery: GraphicsRecoveryDispatch | undefined = undefined,
    admission: string = this.pendingRunAdmission_, observer?: LaunchAttemptObserver): Promise<void> {
    if (recovery !== undefined) this.assertGraphicsRetry_(recovery)
    if (observer!==undefined && !this.launchStillCurrent_(observer)) { observer.stop('blocked','launch-context-changed'); return }
    if (this.storageSwitching_) throw new Error('游戏存储位置正在切换，请完成后再启动');
    if (this.desktopPreparing || DesktopLaunchSnapshot.pending(this.context, this.pendingDesktopSnapshot)) { observer?.stop('blocked','launch-busy'); return }
    if (getGameSessionHost().isRunning()) {
      await this.returnExistingGame_(observer)
      return
    }
    // 新的用户启动取消尚未消费的旧恢复请求；恢复自身则携带一次性的明确候选。
    // 无论用户保存了开启还是关闭，只要旧的独立游戏仍活着，就只能聚焦现有会话。
    // 尤其父进程重启并应用关闭值后，不得绕过隔离分支而在启动器里再建第二个 JVM。
    // 手机不进入此设备能力路径；未知锁状态准确拒绝，不当作“没有游戏”。
    if (ProductInputProfile.selection().desktopWindow || ProductInputProfile.canChooseTabletProcess()) {
      const existingGame: number = testNapi.desktopGameProcessState(this.context.filesDir, 0)
      if (existingGame < 0) throw new Error('无法核验现有游戏进程，请稍后重试')
      if (existingGame === 1) {
        if (observer!==undefined) { observer.stop('blocked','existing-session-identity-unverified'); return }
        const focusWant: Want = { bundleName: 'com.amcl.launcher', abilityName: 'GameAbility' }
        await this.context.startAbility(focusWant)
        return
      }
      GameRunAdmission.assertToken(this.context, admission)
      // 切回兼容模式也要先接收旧独立会话的布局，不能只在 prepare 独立快照时同步。
      // 活跃草稿/未持久化提交保留原文并阻止本次新启动，避免把“同步尚未完成”当已保存。
      const layouts: GameLayoutImportReport = await GameLayoutJournal.importPending(this.context)
      if (layouts.deferred || layouts.pending > 0) {
        throw new Error('游戏内布局尚未同步，请先关闭布局编辑器后重试')
      }
      if (layouts.conflicts.length > 0) {
        this.safeToast_('布局存在同时修改，已保留双方方案，可在布局管理中查看')
      }
    }
    if (recovery !== undefined) this.assertGraphicsRetry_(recovery)
    // 在前面的布局同步 await 期间也可能收到存储切换请求。
    if (this.storageSwitching_) throw new Error('游戏存储位置正在切换，请完成后再启动');
    let mcDir = this.mcRoot()
    let gameDir = this.preLaunchGameDir
    let jdkVer = this.preLaunchJdkVersion
    let xmx = this.preLaunchXmx
    // R-5：记录"上次启动"时间，给 HomeTab Quick Stats "上次游戏" 卡用。
    let now = Date.now()
    // U08：启动活动主键在派发前确定，内嵌页和 desktop 独立进程必须复用同一个值。
    const launchActivityId: number = now
    if (observer!==undefined) {
      if (!this.launchStillCurrent_(observer)) { observer.stop('blocked','launch-context-changed'); return }
      observer.bind(launchActivityId, ProductInputProfile.selection().isolatedGameProcess)
      if (!observer.current()) return
    }
    // 父意图token仅区分本次派发；游戏进程的runNonce由自己的RUNNING基线发布，不能伪造为同值。
    const launchIntentToken: string = util.generateRandomUUID().toLowerCase()
    this.lastPlayedAt = now
    this.getPrefManager_().lastPlayedAt = now
    this.getPrefManager_().lastPlayedVersion = this.mcVersion
    // 私有进程与桌面交互是独立决策。平板验证仍使用真实 tablet 身份和触控输入，
    // 这里只决定启动边界，不通过伪造 desktopWindow 强制改变渲染或窗口样式。
    GameRunAdmission.assertToken(this.context, admission)
    GameRunAdmission.installTicket(this.context, admission)
    if (ProductInputProfile.selection().isolatedGameProcess) {
      let wantParams: Record<string, string | number> = {
        'parentPid': testNapi.desktopProcessId(),
        'filesDir': this.context.filesDir,
        'mcDir': mcDir,
        'gameDir': gameDir,
        'mcVersion': this.mcVersion,
        'mcXmx': xmx,
        'jdkVersion': jdkVer,
        'activityId': launchActivityId
      }
      let want: Want = {
        bundleName: 'com.amcl.launcher',
        abilityName: 'GameAbility',
        parameters: wantParams
      };
      // 独立游戏派发失败继续向用户报告，不在启动器进程静默回退创建JVM。
      this.desktopPreparing = true
      let dispatchedSnapshot: string = ''
      try {
        const state: number = testNapi.desktopGameProcessState(this.context.filesDir, 0)
        if (state < 0) throw new Error('无法核验游戏进程状态')
        if (state === 1 && observer!==undefined) { observer.stop('blocked','existing-session-identity-unverified'); return }
        if (state === 0) {
          // 聚焦仍在运行的GameAbility不能清掉其待消费回执；只有确实新建一局才替换身份。
          if (recovery === undefined) getGraphicsRecoveryOwner().replace('', '')
          // 核验账号和持久化快照期间也可能换人或换设置，不得把变化后的身份贴回原启动票据。
          const stamp = this.graphicsLaunchStamp_(gameDir, jdkVer, xmx)
          const snapshot: DesktopLaunchSnapshotRef = await DesktopLaunchSnapshot.prepare(this.context,
            wantParams['parentPid'] as number, wantParams['mcVersion'] as string, launchActivityId)
          this.pendingDesktopSnapshot = snapshot.id
          if (recovery !== undefined) this.assertGraphicsRetry_(recovery)
          const stableStamp = stamp && stamp === this.graphicsLaunchStamp_(gameDir, jdkVer, xmx) ? stamp : ''

          const recoveryTicket: GraphicsRecoveryTicket = { id: snapshot.id,
            parentPid: wantParams['parentPid'] as number, activityId: launchActivityId,
            rootActivityId: recovery === undefined ? launchActivityId : recovery.rootActivityId,
            attempt: recovery === undefined ? 0 : recovery.attempt, createdAt: Date.now(),
            version: this.mcVersion, mcDir: mcDir, gameDir: gameDir, jdk: jdkVer, xmx: xmx,
            preferenceStamp: stableStamp, retryProfile: recovery === undefined ? '' : recovery.profile,
            diagnosticInjected: recovery !== undefined && recovery.diagnosticInjected === true }
          try {
            GraphicsRecoveryStore.create(this.context.filesDir, recoveryTicket)
            // 票据提交之后才做有界维护；当前启动身份排除，缓存清理失败不能改变启动结果。
            try { testNapi.graphicsRecoveryMaintain(this.context.filesDir + '/graphics-recovery', snapshot.id) }
            catch (maintenanceError) { AppLogger.warn(TAG, 'Graphics ticket maintenance deferred', maintenanceError, LOG_DOMAIN_LAUNCH) }
            getGraphicsRecoveryOwner().replace(snapshot.id, admission)
          } catch (recoveryError) {
            getGraphicsRecoveryOwner().replace('', '')
            // 首次正常启动的可选恢复记录失败，不应阻断已经准备好的游戏启动。
            // 重试则必须携带明确候选；票据失败时拒绝派发，防止又回到原自动后端。
            if (recovery !== undefined) throw recoveryError as Error
            AppLogger.warn(TAG, 'Graphics recovery disabled for this attempt; ticket persistence failed',
              recoveryError, LOG_DOMAIN_LAUNCH)
          }
          wantParams['snapshotId'] = snapshot.id
          wantParams['accountSnapshot'] = snapshot.account
          // 只有原观察者可以为这一次已准备的私有快照附加只读关联标识。
          observer?.bindPrivateParams(wantParams)
        }
        if (observer!==undefined && !this.launchStillCurrent_(observer)) throw new Error('启动上下文已改变')
        GameRunAdmission.assertToken(this.context, admission)
        if (state === 0) {
          if (recovery !== undefined) this.assertGraphicsRetry_(recovery)
          dispatchedSnapshot = this.pendingDesktopSnapshot
          this.observeGameDispatch_(launchActivityId, launchIntentToken)
        }
        if (state === 0 && !ProductInputProfile.selection().desktopWindow) {
          // 平板新建独立游戏登记终局回调，注册后立即结束派发；不能 await 到整局游戏结束。
          // 既有游戏仅聚焦、电脑窗口仍保留原来的普通 startAbility 协议。
          this.startTabletGameForResult_(want, launchActivityId, this.pendingDesktopSnapshot, launchIntentToken)
        } else {
          await this.context.startAbility(want)
        }
      } catch (e) {
        // 已交给系统的快照只能按原身份撤回，迟到回调不能销毁下一次启动的快照。
        if (dispatchedSnapshot.length > 0) {
          // 系统已回报本次派发错误。保留物理快照给可能的迟到子进程，但它不能占住下一次点击。
          if (this.pendingDesktopSnapshot === dispatchedSnapshot) this.pendingDesktopSnapshot = ''
          this.retainLaunchDispatchFailure_(launchActivityId, launchIntentToken, 'ability.dispatch', e as Error)
            .then((withdrawn: boolean): void => {
              if (withdrawn) DesktopLaunchSnapshot.discard(this.context, dispatchedSnapshot)
              if (withdrawn && this.pendingDesktopSnapshot === dispatchedSnapshot) this.pendingDesktopSnapshot = ''
            })
        } else if (this.pendingDesktopSnapshot.length > 0) {
          DesktopLaunchSnapshot.discard(this.context, this.pendingDesktopSnapshot)
          this.pendingDesktopSnapshot = ''
        }
        AppLogger.error(TAG, 'startAbility failed', e, LOG_DOMAIN_LAUNCH)
        throw e as Error
      } finally {
        this.desktopPreparing = false
      }
    } else {
      let dispatched: boolean = false
      try {
        // 键必须写成引号字符串：读侧 McGamePage 用 params?.['filesDir'] 取值，而标识符键
        // 会被属性名混淆改名、字符串下标不会 —— 两者口径不一致时 release 下 6 个参数
        // 全变 undefined（debug 恒正常）。上面 startAbility 那支的 wantParams 同理，
        // 它一直是引号键，本支此前是标识符键，是这条链路上唯一的例外。
        // Promise兑现才表示本次路由派发成功；异步拒绝与同步throw走相同原件保留入口。
        if (observer!==undefined && !this.launchStillCurrent_(observer)) throw new Error('启动上下文已改变')
        GameRunAdmission.assertToken(this.context, admission)
        GameRunAdmission.installTicket(this.context, admission)
        this.observeGameDispatch_(launchActivityId, launchIntentToken)
        dispatched = true
        await this.getUIContext().getRouter().pushUrl({
          url: 'pages/McGamePage',
          params: {
            'filesDir': this.context.filesDir,
            'mcDir': mcDir,
            'gameDir': gameDir,
            'mcVersion': this.mcVersion,
            'mcXmx': xmx,
            'jdkVersion': jdkVer,
            'activityId': launchActivityId
          }
        })
      } catch (e) {
        if (dispatched) this.retainLaunchDispatchFailure_(launchActivityId, launchIntentToken, 'router.dispatch', e as Error)
        AppLogger.error(TAG, 'pushUrl McGamePage failed', e, LOG_DOMAIN_LAUNCH)
        throw e as Error
      }
    }
    observer?.sent()
  }

  /**
   * 平板的独立 UI 返回控制面。系统 resultCode=-1 可以仅表示目标进程结束，绝不是 JVM
   * 退出码；只记录该结果，并在游戏锁明确空闲后请求父 EntryAbility 前台恢复。
   * 真正游戏结局仍由原生 journal 和会话证据裁决。旧回调遇到新游戏持锁时不抢前台。
   */
  private startTabletGameForResult_(want: Want, activityId: number, snapshotId: string, intentToken: string): void {
    this.context.startAbilityForResult(want, (error: BusinessError, result: common.AbilityResult): void => {
      const errorCode: number = error ? error.code : 0
      const resultCode: string = result && typeof result.resultCode === 'number'
        ? result.resultCode.toString() : 'absent'
      AppLogger.info(TAG, `AMCL_TABLET_ABILITY_RESULT activityId=${activityId}`
        + ` errorCode=${errorCode} abilityResultCode=${resultCode}`, LOG_DOMAIN_LAUNCH)
      // callback返回错误也可能迟于child开始。先保留原文并由owner核验撤回，不能先删启动快照。
      if (errorCode !== 0) {
        // 结果回调只撤销原尝试在页面内的占位，不删除尚未证明可撤回的快照。
        if (this.pendingDesktopSnapshot === snapshotId) this.pendingDesktopSnapshot = ''
        AppStorage.setOrCreate<string>('desktopLaunchError', `游戏窗口返回错误（${errorCode}），请查看本局日志。`)
        this.retainLaunchDispatchFailure_(activityId, intentToken, 'ability.result', error).then((withdrawn: boolean): void => {
          if (withdrawn) {
            DesktopLaunchSnapshot.discard(this.context, snapshotId)
            if (this.pendingDesktopSnapshot === snapshotId) this.pendingDesktopSnapshot = ''
          }
        })
      }
      Promise.resolve().then((): void => {
        try {
          if (testNapi.desktopGameProcessState(this.context.filesDir, 0) !== 0) {
            AppLogger.info(TAG, 'Tablet return deferred: game process is active or unconfirmed', LOG_DOMAIN_LAUNCH)
            return
          }
          const returnParameters: Record<string, number> = { 'gameExitActivityId': activityId }
          const returnWant: Want = { bundleName: 'com.amcl.launcher', abilityName: 'EntryAbility',
            parameters: returnParameters }
          // onNewWant 与 onForeground 都复用 Entry 的退出恢复入口；这里只请求 UI，不写历史终态。
          this.context.startAbility(returnWant).then((): void => {
            AppLogger.info(TAG, `AMCL_TABLET_RETURN_REQUESTED activityId=${activityId}`, LOG_DOMAIN_LAUNCH)
          }).catch((failure: Error) => {
            AppLogger.warn(TAG, 'Tablet return request failed; exit journal retained', failure, LOG_DOMAIN_LAUNCH)
          })
        } catch (failure) {
          AppLogger.warn(TAG, 'Tablet return control unavailable; exit journal retained', failure, LOG_DOMAIN_LAUNCH)
        }
      }).catch((failure: Error): void => {
        AppLogger.warn(TAG, 'Tablet result evidence retained; return control deferred', failure, LOG_DOMAIN_LAUNCH)
      })
    })
  }

  /** 开关只保存下次冷启动的选择；等待持久化完成，失败还原显示，不重启当前游戏或下载。 */
  private async changeTabletProcess_(enabled: boolean): Promise<boolean> {
    if (this.tabletProcessSaving || !ProductInputProfile.canChooseTabletProcess()) return false
    const previous: boolean = this.tabletIndependentGameProcess
    this.tabletProcessSaving = true
    this.tabletProcessMessage = ''
    try {
      await this.getPrefManager_().saveTabletIndependentGameProcess(enabled)
      this.tabletProcessMessage = '已保存。修改仅在重启启动器后生效。'
      this.tabletIndependentGameProcess=this.getPrefManager_().tabletIndependentGameProcess;
      return this.tabletIndependentGameProcess === enabled;
    } catch (error) {
      this.tabletIndependentGameProcess = previous
      this.tabletProcessMessage = '保存失败，请重试；本次运行方式未改变。'
      AppLogger.warn(TAG, 'Tablet process preference save failed', error, LOG_DOMAIN_LAUNCH)
      return false;
    } finally {
      this.tabletProcessSaving = false
    }
  }

  /** 开关显示已落盘的选择，独立游戏在下次启动时随快照读取该值。 */
  private async changeGameKeepScreenOn_(enabled: boolean): Promise<boolean> {
    if (this.gameKeepScreenOnSaving) return false
    this.gameKeepScreenOnSaving = true
    try {
      await this.getPrefManager_().saveGameKeepScreenOn(enabled)
      this.gameKeepScreenOn = enabled
      return this.getPrefManager_().gameKeepScreenOn === enabled;
    } catch (error) {
      AppLogger.warn(TAG, 'Game keep screen on preference save failed', error, LOG_DOMAIN_LAUNCH)
      this.showToast_('常亮设置保存失败，请重试')
      return false;
    } finally {
      this.gameKeepScreenOnSaving = false
    }
  }

  /**
   * 统一跳转到下载 Tab 的指定二级子页。所有"去下载页"的入口都应走这里，
   * 以保证不仅切到下载大 Tab，还把内部二级 Tab 定位到正确分类（避免落到上次停留的子页）。
   * subTab：0=版本 / 1=模组 / 2=光影 / 3=资源包 / 4=整合包 / 5=JDK。
   */
  private jumpToDownloadSub(subTab: number): boolean {
    let dispatched = true
    // 先提交目标命令即使本次 DownloadTab 还未挂载，也能在首次创建时收到。
    this.dlNavCounter_ += 1
    this.dlNavCommand = this.dlNavCounter_ * 10 + subTab
    this.currentTab = 1
    try { this.tabController.changeIndex(1) } catch (e) { dispatched = false }
    return dispatched
  }

  /** 资源类别 → 下载页二级子页序号（模组/光影/资源包/整合包）。未知类别兜底到"模组"。 */
  private resourceKindToDlSubTab(kind: ResourceKind): number {
    if (kind === ResourceKind.SHADER) return 2
    if (kind === ResourceKind.RESOURCE_PACK) return 3
    if (kind === ResourceKind.MODPACK) return 4
    return 1  // MOD / DATAPACK 及其他 → 模组
  }

  /** 启动前校验失败时的一键修复路由（关 Sheet + 切到对应 Tab / 触发补全）。 */
  private handlePreLaunchFix(key: string) {
    this.showPreLaunchSheet = false
    if (key === 'open_jdk_manager') {
      this.currentTab = 2   // 设置 Tab（JDK 管理）
      try { this.tabController.changeIndex(2) } catch (e) { /* ignore */ }
    } else if (key === 'redownload') {
      // 版本文件/资源校验失败 → 直接一键补全当前版本（方案 B：基于磁盘 json 增量修复）
      this.repairVersionFiles(this.mcVersion)
    } else if (key === 'open_versions') {
      this.jumpToDownloadSub(0)   // 下载 Tab → 版本子页
    }
  }

  /**
   * 版本详情触发的【全量 SHA1 校验】：主 jar + 全部依赖库逐个算 sha1 比对 version.json，
   * assets 走存在/size。带进度覆盖层，结果以摘要 + 可选"重新下载"呈现。
   *
   * 与启动前校验的分工：启动前只 hash 主 jar（快、每次启动跑）；这里是用户主动的深度
   * 体检（慢、几秒到十几秒），对齐 PCL2 的"校验/补全文件"。
   */
  private async verifyVersionFilesFull(ver: string):Promise<VerifyReport|null> {
    if (!ver || ver.length === 0) return null
    this.verifyTitle = ver
    this.verifyRunning = true
    this.verifyProblemCount = 0
    this.verifyText = '正在准备校验…'
    this.showVerifyOverlay = true
    let mcDir = this.mcRoot()
    try {
      const report = await getTaskActivityOwner().run<VerifyReport>({ category: ActivityCategory.VERIFY,
        title: '校验版本 ' + ver, mcDir: mcDir, gameVersionId: ver },
        (): Promise<VerifyReport> => VersionFileVerifier.verifyAll(mcDir, ver,
          (done: number, total: number, label: string): void => { this.verifyText = '校验中 ' + done + '/' + total + '\n' + label }),
        (value: VerifyReport): BusinessActivityResult => ({ state: value.missing.length + value.corrupted.length + value.assetsMissing > 0
          ? LedgerState.FAILED : LedgerState.SUCCESS, summary: '校验 ' + value.total + ' 个文件，缺失/损坏 '
            + (value.missing.length + value.corrupted.length + value.assetsMissing), fileCount: value.total }))
      this.verifyRunning = false
      let problems = report.missing.length + report.corrupted.length
      this.verifyProblemCount = problems
      if (!report.hadMeta) {
        this.verifyText = '该版本的 version.json 未包含官方校验信息（常见于自定义 / 模组版本），'
          + '无法做 SHA1 校验。\n已检查资源：缺失 ' + report.assetsMissing + '/' + report.assetsTotal + '。'
        return report
      }
      if (problems === 0 && report.assetsMissing === 0) {
        this.verifyText = '校验通过 ✓\n共 ' + report.total + ' 个文件，全部完整。'
        return report
      }
      let lines: string[] = []
      lines.push('共校验 ' + report.total + ' 个文件')
      if (report.missing.length > 0) {
        lines.push('缺失 ' + report.missing.length + ' 个：' + report.missing.slice(0, 3).join('、')
          + (report.missing.length > 3 ? ' 等' : ''))
      }
      if (report.corrupted.length > 0) {
        lines.push('损坏/不匹配 ' + report.corrupted.length + ' 个：' + report.corrupted.slice(0, 3).join('、')
          + (report.corrupted.length > 3 ? ' 等' : ''))
      }
      if (report.assetsMissing > 0) {
        lines.push('资源缺失 ' + report.assetsMissing + '/' + report.assetsTotal + ' 项')
      }
      this.verifyText = lines.join('\n')
      return report
    } catch (e) {
      this.verifyRunning = false
      this.verifyProblemCount = 0
      this.verifyText = '校验过程出错：' + formatError(e)
      AppLogger.error(TAG, 'verifyVersionFilesFull failed', e, LOG_DOMAIN_LAUNCH)
      return null
    }
  }

  /**
   * 一键修复某版本文件。非破坏性：普通版本只增量补全文件、绝不改写 version.json。
   *
   * Forge 生成产物（forge-<ver>-client.jar）损坏的特例 → 走 ForgeRepairTask：
   * 它会在快照保护存档/模组的前提下，重建生成产物并【重做 vanilla+forge 合并】，
   * 恢复完整的自包含 version.json（修复"清单被裸装写残"的根因）。
   */
  /** 刷新首页「最近活动」展示数据（取 store 最新前 5 条）。 */
  private refreshRecentActivities_(): void {
    let store = getDownloadHistoryStore()
    store.waitReady().then(() => {
      // 恢复owner已耐久upsert最新结局；首页小卡仅取LRU投影，不在显示回调同步合并全部账本。
      this.recentActivities = store.listStored().slice(0, 5)
    }).catch((e: Error) => {
      AppLogger.warn(TAG, 'refreshRecentActivities failed', e, LOG_DOMAIN_DOWNLOAD)
    })
  }

  /** 页面、具名操作与启动预检使用同一个修复选择和入队入口，保留真实任务对象供观察。 */
  private enqueueVersionRepair_(ver: string, mcDir: string): VersionRepairRequest {
    const fg = LaunchCoordinator.installedForge(mcDir, ver)
    const owner: UnifiedDownloadAdapter = fg !== null && LaunchCoordinator.needsForgeDeepRepair(mcDir, ver, fg)
      ? new ForgeRepairTask(ver, fg.game, fg.loader, mcDir, this.context.filesDir)
      : new RepairTask(ver, mcDir)
    return { owner, completion: this.registry.enqueue(owner) }
  }

  private repairVersionFiles(ver: string):Record<string,Object> {
    if (!ver || ver.length === 0) return {'state':'failed','reason':'unknownVersion'}
    const request = this.enqueueVersionRepair_(ver, this.mcRoot())
    const owner = request.owner
    const id = owner.view.id
    request.completion.catch((e: Error) => {
      AppLogger.warn(TAG, 'enqueue repair rejected', e, LOG_DOMAIN_DOWNLOAD)
      this.statusMsg = '修复启动失败: ' + e.message
    })
    // 关掉相关弹层 + 切到下载 Tab 展示进度
    this.showVerifyOverlay = false
    this.showVersionManager = false
    this.showPreLaunchSheet = false
    this.jumpToDownloadSub(0)   // 下载 Tab → 版本子页
    const admitted=this.registry.get(id)
    return admitted && this.registry.getAdapter(id)===owner?{'state':'accepted','taskId':id,'activityId':admitted.startedAtMs}:{'state':'unknown','taskId':id,'reason':'admissionPending'}
  }

  /**
   * 检查更新：按所选通道比对安装编号与发行名。toast提示检查中，结果分三路：
   * 失败 → toast；已是最新 → toast；有新版 → 弹窗（版本 + 更新日志 + 前往下载/稍后）。
   */
  private async checkForUpdate() {
    if (DistributionPolicy.isStore()) return
    // 开发者发行不参与普通检查；明确退出动作集中在软件更新页，原订阅不被改写。
    if (!UpdateChecker.automaticAllowed()) {
      this.getUIContext().getRouter().pushUrl({url:'pages/SoftwareUpdatePage'}).catch((): void => {})
      return
    }
    const channel = this.getPrefManager_().appUpdateChannel
    let pa = this.getUIContext().getPromptAction()
    try { pa.showToast({ message: '正在检查更新…', duration: 1500 }) } catch (e) { /* */ }
    let res: UpdateCheckResult = await UpdateChecker.checkForUpdate(undefined, ProductBuildProfile.product, channel)
    // 检查期间改变通道时，迟到的结果不能写入当前通道或占用弹窗。
    if (channel !== this.getPrefManager_().appUpdateChannel) return
    this.applyUpdateResult(res)   // 同步红点 + 持久化（节流时间戳 + latestSeen）
    if (!res.ok) {
      try { pa.showToast({ message: '检查更新失败：' + res.error, duration: 2500 }) } catch (e) { /* */ }
      return
    }
    if (!res.hasUpdate) {
      try { pa.showToast({ message: res.error || '已是最新版本', duration: 1800 }) } catch (e) { /* */ }
      return
    }
    this.showUpdateDialog(res.manifest!, true)
  }

  /**
   * 发现新版本时弹更新提示。手动检查与启动自动检查共用。
   *
   * 2026-08-08：从系统 `promptAction.showDialog`（只能显示一段纯文本）换成自绘
   * `UpdateDialog` —— 按分类渲染结构化条目 + 「查看完整更新日志」入口 + 强制更新态。
   * 条目取自 `UpdateChecker.displayEntries`（结构化优先，缺失时回退解析 notes），
   * 所以新旧 update.json 都能渲染，详见 AMCL-web/CHANGELOG-SPEC.md。
   *
   * 「稍后」记录延后时间并保留红点；24 小时内冷启动不再联网/弹框，期满后再提示。
   * 弹窗构建失败（极端情况）时退化为直接打开下载页，不能把用户卡在"什么都没发生"。
   */
  private showUpdateDialog(m: UpdateManifest, manual: boolean = true): void {
    if (!this.startupFinished_ || this.showMcErrorSheet || this.recoveringSessions_ || this.recoveryPresentationDeferred_) {
      this.pendingAppUpdate_ = SideloadUpdatePromptPolicy.queue(this.pendingAppUpdate_, { manifest: m, manual: manual });
      return;
    }

    if ((UpdateChecker.selectedChannel(m)) !== this.getPrefManager_().appUpdateChannel) return
    const key=UpdateChecker.targetKey(m,ProductBuildProfile.product);
    if(!manual&&key===this.shownUpdateKey_)return;
    const candidate = SideloadUpdatePromptPolicy.candidate(m, manual)
    if (candidate === null) return
    // 后续 builder 和回调只使用候选拥有的深复制 DTO，检查调用方不能反向修改提示身份。
    m = candidate.manifest
    // 迟到自动结果和其他页面手动controller不能占第二席；仅可见的合格宿主展示。
    if (AppStorage.get<boolean>('amclHostPageVisible') !== true || this.showPrivacy || !UpdatePromptPresenter.claim(this.updatePresenterOwner)) {
      this.pendingAppUpdate_ = SideloadUpdatePromptPolicy.queue(this.pendingAppUpdate_, candidate)
      UpdatePromptPresenter.defer(this.updatePresenterOwner, (): void => { this.drainUpdateDialogs_(); }); return;
    }
    if (this.updateDialogCtrl_ !== null) {
      this.pendingAppUpdate_ = SideloadUpdatePromptPolicy.queue(this.pendingAppUpdate_, candidate); return;
    }
    try {
      // 核对实际在架身份后才叠加策略，普通公告无法改变更新等级。
      const active=this.announcements_.upgrade.active(Date.now());
      const rule=active&&matchesTarget(active.rule,m,ProductBuildProfile.product)?active:null;
      const required=rule?.required(Date.now())===true;
      const english=this.announcements_.english();
      const entries=UpdateChecker.displayEntries(m).slice();
      if(rule&&!required){
        const date=rule.rule.level==='deadline'?'\n截止时间 '+new Date(rule.rule.deadline).toLocaleString():'';
        entries.unshift({type:'notice',text:bodyOf(rule.rule,english)+'\n'+rule.rule.consequence+date});
      }
      // 展示面固定本次清单，后续重新检查不会替换已经展示的目标。
      const selfUpdateParams: SideloadUpdatePageParams | undefined = !DistributionPolicy.allowSideloadUpdates()
        ? undefined : { manifest: m, autoStart: true }
      // 正在展示的新提示已经消费旧的延后状态；若用户再次点「稍后」，回调会写入新时间。
      // 延后由成功检查时的目标身份变化自动清理。
      let ctrl: CustomDialogController | null = null
      // 同一弹窗进入连续更新后，遮罩/返回键不能越过内容层的取消与安装状态保护。
      let allowDismiss: () => boolean = (): boolean => true
      ctrl = new CustomDialogController({
        onWillAppear: (): void => { this.dockBehavior_?.dialog(true) }, onDidDisappear: (): void => { this.dockBehavior_?.dialog(false) },
        onDidAppear:():void=>{
          this.shownUpdateKey_=key;this.shownUpdateRequired_=required||m.mandatory;
          if(rule)this.announcements_.upgrade.acknowledge(rule);
          this.announcements_.suppress();
        },
        builder: UpdateDialog({
          theme: this.theme,
          newVersion: m.versionName.length > 0 ? UpdateChecker.targetLabel(m) : m.tag,
          currentVersion: UpdateChecker.currentLabel(),
          title: rule?titleOf(rule.rule,english):(UpdateChecker.isStableReturn(m) ? '返回正式版' : ''),
          releaseDate: m.date,
          sizeLabel: m.sizeBytes > 0 ? formatBytes(m.sizeBytes) : '',
          mandatory: m.mandatory||required,
          requiredNotice:{reason:rule?bodyOf(rule.rule,english):'',consequence:rule?.rule.consequence??'',exitLabel:required?'暂不启动游戏':'暂不使用'},
          entries: entries,
          showChangelogEntry: true,
          actionLabel: DistributionPolicy.isDesktopInstaller() ? '前往官网下载直装包' :
            (UpdateChecker.isStableReturn(m) ? '返回此正式版' : '立即更新'),
          selfUpdateParams: selfUpdateParams,
          onDismissGuardReady: (guard: () => boolean): void => { allowDismiss = guard; },
          onExitGuardReady: (exit: () => boolean): void => { this.exitPresentedUpdate = exit; },
          sourceLabel: DistributionPolicy.isDesktopInstaller() ? 'AMCL 官网 · 已签名 APP' : 'GitHub 发布',
          showManualDownload: DistributionPolicy.allowSideloadUpdates(),
          onManualDownload: (): void => {
            this.closeUpdateDialog_()
            this.openExternalUrl(m.url)
          },
          onDownload: () => {
            this.closeUpdateDialog_()
            // 非侧载用途保留原下载出口；侧载立即更新已由弹窗内部连续推进。
            this.openExternalUrl(m.url)
          },
          onLater: () => {
            this.getPrefManager_().deferAppUpdate(ProductBuildProfile.product,UpdateChecker.selectedChannel(m),UpdateChecker.targetKey(m,ProductBuildProfile.product))
            // updateDot/latestSeenVersionCode 均不清除，所以下次启动红点仍在。
            this.closeUpdateDialog_()
          },
          onViewChangelog: () => {
            this.closeUpdateDialog_()
            this.openChangelogPage_()
          },
        }),
        autoCancel: !m.mandatory&&!required,
        onWillDismiss: (action: DismissDialogAction): void => { if (allowDismiss()) action.dismiss(); },
        cancel: (): void => {
          this.getPrefManager_().deferAppUpdate(ProductBuildProfile.product,UpdateChecker.selectedChannel(m),UpdateChecker.targetKey(m,ProductBuildProfile.product))
          this.updateDialogCtrl_ = null
          UpdatePromptPresenter.release(this.updatePresenterOwner)
          this.drainUpdateDialogs_()
        },
        customStyle: true,
        alignment: DialogAlignment.Center,
      })
      this.updateDialogCtrl_ = ctrl
      this.remoteBanner_=null;
      ctrl.open()
    } catch (e) {
      this.updateDialogCtrl_ = null; UpdatePromptPresenter.release(this.updatePresenterOwner)
      AppLogger.warn(TAG, 'UpdateDialog open failed, fallback to browser', e, LOG_DOMAIN_UI)
      this.openExternalUrl(m.url)
    }
  }

  /** UpdateDialog 不拥有 controller；关闭统一由创建它的父页面执行。 */
  /** 恢复入口独立于新清单；已安装latest但系统执行权未知仍能进入真实核实。 */
  private showUpdateRecovery_(): void {
    if (!this.startupFinished_ || this.showMcErrorSheet || this.recoveringSessions_ || this.recoveryPresentationDeferred_) return;
    if (!DistributionPolicy.allowSideloadUpdates() || this.recoveryPromptShown || this.updateDialogCtrl_ !== null || this.showPrivacy ||
      AppStorage.get<boolean>('amclHostPageVisible') !== true) return
    const service = SideloadUpdateService.get(this.context)
    if (!service.needsAttention() || !UpdatePromptPresenter.claim(this.updatePresenterOwner)) return
    this.recoveryPromptShown = true
    let allowDismiss: () => boolean = (): boolean => true
    try {
    this.updateDialogCtrl_ = new CustomDialogController({
      onWillAppear: (): void => { this.dockBehavior_?.dialog(true) }, onDidDisappear: (): void => { this.dockBehavior_?.dialog(false) },
      builder: UpdateDialog({ theme: this.theme, title: '核实上次更新', actionLabel: '查看更新状态',
        newVersion: service.state()?.asset.versionName ?? '', currentVersion: APP_VERSION, showChangelogEntry: false,
        sourceLabel: '上次更新', emptyNotesLabel: '上次安装仍有待核实状态。查看更新状态可以安全核实执行权，不会重复安装。',
        selfUpdateParams: { autoStart: false }, onDismissGuardReady: (guard: () => boolean): void => { allowDismiss = guard; },
          onExitGuardReady: (exit: () => boolean): void => { this.exitPresentedUpdate = exit; },
        onLater: (): void => { this.closeUpdateDialog_(); } }),
      autoCancel: true, onWillDismiss: (action: DismissDialogAction): void => { if (allowDismiss()) action.dismiss(); },
      cancel: (): void => { this.updateDialogCtrl_ = null; UpdatePromptPresenter.release(this.updatePresenterOwner); },
      customStyle: true, alignment: DialogAlignment.Center
    })
    this.updateDialogCtrl_.open()
    } catch (error) {
      this.updateDialogCtrl_ = null; UpdatePromptPresenter.release(this.updatePresenterOwner); this.recoveryPromptShown = false
      AppLogger.warn(TAG, '更新恢复提示暂无法显示，可从关于页打开', error, LOG_DOMAIN_UI)
    }
  }

  /** 路由离开与系统后台/helper往返区分，只有本实例仍持席位才退出自己的更新。 */
  private exitUpdateForRoute_(): void {
    if (this.updateDialogCtrl_ === null || !UpdatePromptPresenter.owns(this.updatePresenterOwner)) return
    try {
      const current = this.getUIContext().getRouter().getState()
      if (current.name !== 'Index' && current.name !== 'pages/Index') { this.exitPresentedUpdate(); this.closeUpdateDialog_(); }
    } catch (_) { /* 路由尚未更新时不把后台误判退出；真正销毁仍执行显式出口。 */ }
  }

  private closeUpdateDialog_(): void {
    let ctrl: CustomDialogController | null = this.updateDialogCtrl_
    this.updateDialogCtrl_ = null
    if (ctrl !== null) ctrl.close()
    UpdatePromptPresenter.release(this.updatePresenterOwner)
    this.resumeRecoveryPresentation_();
    this.onOpenErrorSheetReq();
    setTimeout((): void => { this.drainUpdateDialogs_(); }, 150)
  }

  /** 两类更新共用一个面板席位；自动提示只在启动器可见且本会话未开过游戏时排队。 */
  private drainUpdateDialogs_(): void {
    if (!this.startupFinished_ || this.showMcErrorSheet || this.recoveringSessions_ || this.recoveryPresentationDeferred_) return;
    if (this.updateDialogCtrl_ !== null || this.showPrivacy ||
      AppStorage.get<boolean>('amclHostPageVisible') !== true) return
    // 已证实的运行前提修复优先于普通App新版本提示；仅真实打开后才占用共用面板。
    if (this.pendingRuntimePrompt_ && (!this.runtimeRequiredDismissed_ || this.pendingRuntimePromptManual_) &&
      this.jdkVersions?.some((state: JdkVersionInfo): boolean => state.repairRequired === true && !state.userImported)) {
      const manual = this.pendingRuntimePromptManual_;
      this.pendingRuntimePrompt_ = false; this.pendingRuntimePromptManual_ = false;
      this.showRuntimeUpdateDialog_(manual);
      if (this.updateDialogCtrl_ !== null) return;
    }
    if (this.pendingAppUpdate_ !== null) {
      // 出队时重核通道，已过期的应用结果不能阻塞后续运行时提示。
      const candidate = SideloadUpdatePromptPolicy.select(this.pendingAppUpdate_, this.gameLaunchedThisSession)
      this.pendingAppUpdate_ = null
      if (candidate !== null && (UpdateChecker.selectedChannel(candidate.manifest)) === this.getPrefManager_().appUpdateChannel) {
        // 更新页或关于页可能在首页隐藏时完成了同通道的新查询；旧红点和旧弹窗必须一同失效。
        const latest = this.getPrefManager_().appUpdateTarget(ProductBuildProfile.product, UpdateChecker.selectedChannel(candidate.manifest));
        const key = UpdateChecker.targetKey(candidate.manifest, ProductBuildProfile.product);
        if (!latest || latest === key) {
          this.showUpdateDialog(candidate.manifest, candidate.manual);
          return;
        }
      }
    }
    if (this.pendingRuntimePrompt_) {
      const manual = this.pendingRuntimePromptManual_;
      this.pendingRuntimePrompt_ = false; this.pendingRuntimePromptManual_ = false;
      this.showRuntimeUpdateDialog_(manual);
    }
  }

  /** 运行时自动检查独立于 App/store 更新策略，只读取自己的成功时间与用户开关。 */
  private initRuntimeUpdateCheck_(): void {
    if (DistributionPolicy.isStore() && !GameRunAdmission.isAllowed()) return
    if (this.runtimeAutoCheckStarted_ || this.showPrivacy) return
    const required = this.getJdkManager_().listVersions().some((state: JdkVersionInfo): boolean =>
      state.repairRequired === true && !state.userImported);
    // 本地不兼容属于运行前提，独立于普通自动检查偏好/24小时节流；主动刷新解决旧v1缓存。
    if (!required && !this.jdkAutoCheck) return
    this.runtimeAutoCheckStarted_ = true
    if (required || runtimeCheckDue(Date.now(),this.getPrefManager_().jdkLastCheck)) this.checkRuntimeUpdates_(false)
    else if (this.jdkHasUpdate) { this.pendingRuntimePrompt_ = true; this.drainUpdateDialogs_(); }
  }

  private async checkRuntimeUpdates_(manual: boolean): Promise<RuntimeRefreshResult | undefined> {
    // 检查中切换通道/手动重查不能丢弃请求。旧请求结束后只补一次最新偏好的检查。
    if (this.jdkChecking) { this.pendingRuntimeCheck_ = this.pendingRuntimeCheck_ || manual; return; }
    const channel = this.jdkChannel; const source = this.jdkSource; const web = this.jdkWebEnabled;
    this.jdkChecking = true; this.jdkCatalogStatus = '正在检查 JDK 更新…'
    try {
      // 本地归档也服从原页面检查owner；离线/已兼容时可达，但双击不会重复创建确认面。
      if(manual){const legacy=RuntimeAppDependency.legacyIntent(this.context);if(legacy!==null){await this.showLegacyRuntimeIntent_(legacy);return;}
        const unconfirmed=RuntimeAppDependency.unconfirmedIntent(this.context);if(unconfirmed!==null){await this.showUnusableRuntimeIntent_(unconfirmed);return;}}
      const repository = RuntimeCatalogRepository.instance(this.context)
      await repository.configure(channel,source,web)
      const result: RuntimeRefreshResult = await repository.refresh()
      if (channel !== this.jdkChannel || source !== this.jdkSource || web !== this.jdkWebEnabled) return
      this.updateJdkReadyState()
      if (!result.ok) {
        this.jdkCatalogStatus = '检查未完成：' + result.error + '；保留现有运行时';
        // 网络失败不能隐去已证实的本地不兼容；无可下载目标时强提醒提供重新检查出口。
        if (this.jdkVersions.some((state: JdkVersionInfo): boolean => state.repairRequired === true && !state.userImported)) {
          this.pendingRuntimePrompt_ = true; this.pendingRuntimePromptManual_ = manual; this.drainUpdateDialogs_();
        }
        return result;
      }
      this.getPrefManager_().jdkLastCheck = Date.now()
      const hostReason = repository.hostUpgradeReason();
      this.jdkCatalogStatus = hostReason || (this.jdkHasUpdate ? '有 JDK 更新可用' : '当前通道的已装 JDK 暂无更新，版本列表已刷新')
      this.resumeRuntimeDependency_(true,manual);
      if (manual && hostReason !== '') {
        const majors = this.getJdkManager_().listVersions().filter((state: JdkVersionInfo): boolean => state.installed && !state.userImported).map((state: JdkVersionInfo): string => state.version);
        if (this.showRuntimeHostRequirement_(majors)) return result;
      }
      if (this.jdkHasUpdate || this.jdkVersions.some((state: JdkVersionInfo): boolean => state.repairRequired === true && !state.userImported)) {
        if (manual) this.showRuntimeUpdateDialog_(true)
        else { this.pendingRuntimePrompt_ = true; this.drainUpdateDialogs_(); }
      }
      return result;
    } catch (e) {
      this.jdkCatalogStatus = '检查失败：' + (e as Error).message;
      if (this.jdkVersions.some((state: JdkVersionInfo): boolean => state.repairRequired === true && !state.userImported)) {
        this.pendingRuntimePrompt_ = true; this.pendingRuntimePromptManual_ = manual; this.drainUpdateDialogs_();
      }
      return undefined;
    }
    finally {
      this.jdkChecking = false;
      if (this.pendingRuntimeCheck_) {
        this.pendingRuntimeCheck_ = false;
        setTimeout((): void => { this.checkRuntimeUpdates_(true); },0);
      }
    }
  }

  /** 只在用户选择JDK/手动检查后呈现；保存精确选择再进入软件更新页，不暗改App订阅。 */
  private showRuntimeHostRequirement_(majors: string[]): boolean {
    if (this.updateDialogCtrl_ !== null || !this.startupFinished_ || this.showPrivacy || AppStorage.get<boolean>('amclHostPageVisible') !== true) return false;
    const repository = RuntimeCatalogRepository.instance(this.context);
    const intents = RuntimeAppDependency.requirements(repository,majors);
    if (intents.length === 0 || !UpdatePromptPresenter.claim(this.updatePresenterOwner)) return false;
    try {
      this.updateDialogCtrl_ = new CustomDialogController({
        onWillAppear: (): void => { this.dockBehavior_?.dialog(true) }, onDidDisappear: (): void => { this.dockBehavior_?.dialog(false) },
        builder:UpdateDialog({theme:this.theme,title:'先更新 AMCL',
        actionLabel:'先更新 AMCL',newVersion:'JDK宿主支持',showChangelogEntry:false,
        items:intents.map((i: RuntimeAppIntent): UpdateDialogItem => ({id:i.major,title:'JDK ' + i.major,current:'当前可用版本继续保留',target:i.buildId,sizeLabel:'',description:'需要 AMCL 宿主协议 ' + i.requiredHostProtocol.toString()})),
        onLater:(): void => { this.closeUpdateDialog_(); },
        onInstallItems:(selected: string[]): void => {
          const chosen = intents.filter((i: RuntimeAppIntent): boolean => selected.indexOf(i.major) >= 0);
          if (chosen.length === 0) return;
          try {
            const generation=RuntimeAppDependency.remember(this.context,repository,chosen);
            const required = chosen.map((i: RuntimeAppIntent): number => i.requiredHostProtocol).filter((value: number,index: number,all: number[]): boolean=>all.indexOf(value)===index);
            this.closeUpdateDialog_();
            this.getUIContext().getRouter().pushUrl({url:'pages/SoftwareUpdatePage',params:{requiredHostProtocol:required[0],requiredHostProtocols:required,runtimeIntentId:generation}});
          } catch (error) { this.jdkCatalogStatus = (error as Error).message; }
        }}),autoCancel:true,cancel:(): void => { this.updateDialogCtrl_ = null; UpdatePromptPresenter.release(this.updatePresenterOwner); },
        customStyle:true,alignment:DialogAlignment.Center});
      this.updateDialogCtrl_.open(); return true;
    } catch (error) { this.updateDialogCtrl_ = null; UpdatePromptPresenter.release(this.updatePresenterOwner); this.jdkCatalogStatus = (error as Error).message; return false; }
  }

  /** 续作元数据I/O故障只留下可解释状态，不能打断主App已完成的首页交接。 */
  private markRuntimeAppVerified_(): void {
    // 只有Coordinator核原终态/实际包后能确认绑定意图；首页不能用任意历史Verified授予许可。
    if (DistributionPolicy.isDesktopInstaller()) {
      // 系统安装不拥有自签事务；仍由运行时服务复核已装宿主，不能把网页跳转记作成功。
      this.resumeRuntimeDependency_();
      return;
    }
    SideloadUpdateService.get(this.context).resumeVerifiedCompletion().then((): void=>{this.resumeRuntimeDependency_();})
      .catch((error: Error): void=>{this.jdkCatalogStatus='更新交接等待：'+error.message;});
  }

  /** Verified之后仍经最新可信目录复核；普通检查只能消费已经持久确认过App的原用户意图。 */
  private runtimeDependencyResuming_: boolean = false;
  private async resumeRuntimeDependency_(catalogFresh: boolean = false,manual: boolean = false): Promise<void> {
    if (this.runtimeDependencyResuming_) return;
    this.runtimeDependencyResuming_ = true;
    try {
      const legacy=RuntimeAppDependency.legacyIntent(this.context);
      if(legacy!==null){this.jdkCatalogStatus=legacy.message;if(manual)await this.showLegacyRuntimeIntent_(legacy);return;}
      if (!RuntimeAppDependency.hasVerifiedIntent(this.context)) return;
      const repository = RuntimeCatalogRepository.instance(this.context);
      await repository.configure(this.jdkChannel,this.jdkSource,this.jdkWebEnabled);
      if (!catalogFresh && !(await repository.refresh()).ok) { this.jdkCatalogStatus = '先重新检查JDK目录，再继续原更新'; return; }
      const manager=this.getJdkManager_();
      RuntimeAppDependency.reconcileInstalled(this.context,repository,manager);
      const result: RuntimeAppIntentResult = RuntimeAppDependency.takeIfCompatible(this.context,repository,this.jdkChannel);
      if (result.kind !== 'ready') {
        if(result.message.length>0)this.jdkCatalogStatus=result.message;
        if(manual&&result.kind==='interrupted')this.showRuntimeDependencyRecovery_(result);
        if(manual&&result.kind==='changed'){
          const unusable=RuntimeAppDependency.unusableIntent(this.context,repository,this.jdkChannel);
          if(unusable!==null)await this.showUnusableRuntimeIntent_(unusable);
        }
        return;
      }
      const context=this.context;
      const deliveries: Promise<void>[]=[];
      for (const item of result.items) {
        // 同major的未知旧任务不是本意图的admission证明；不attach、不删除许可，留给后续核实。
        const existing=this.registry.get('jdk:'+item.major);
        if(existing!==null && existing.state!==UnifiedTaskState.DONE && existing.state!==UnifiedTaskState.ERROR && existing.state!==UnifiedTaskState.ABORTED){this.jdkCatalogStatus='已有JDK '+item.major+'任务，原续作选择仍保留';continue;}
        const token=RuntimeAppDependency.beginDelivery(context,result.generation,item);if(token==='')continue;
        const delivery=async (): Promise<void>=>{
          let task: JdkInstallTask | undefined=undefined;
          try {
            const expected: JdkExpectedSelection={buildId:item.buildId,sha256:item.sha256,sizeBytes:item.sizeBytes};
            task=new JdkInstallTask(item.major,manager,Date.now(),true,expected);
            await this.registry.enqueue(task);
            // enqueue表示整轮终态；ABORTED也可能resolve，必须看真实状态再核安装收据。
            const state=task.view.state===UnifiedTaskState.DONE?'done':task.view.state===UnifiedTaskState.ABORTED?'aborted':'failed';
            RuntimeAppDependency.completeDelivery(context,result.generation,item,token,repository,manager,state,task.view.errorMessage);
            if(this.startupAlive_)this.updateJdkReadyState();
          } catch(error) {
            // 先做不依赖页面的条件写，再投影UI；旧generation回调不会改新选择。
            try {RuntimeAppDependency.completeDelivery(context,result.generation,item,token,repository,manager,
              task?.view.state===UnifiedTaskState.ABORTED?'aborted':'failed',(error as Error).message);}catch(_){/* 原耐久记录保留，冷重入先按真实安装认领。 */}
            if(this.startupAlive_)this.jdkCatalogStatus='原JDK续作仍保留：'+(error as Error).message;
          }
        };
        deliveries.push(delivery());
      }
      this.jdkCatalogStatus = result.message; this.showTasksSheet = true;
      // singleflight覆盖实际producer生命周期；第二个Index还会被耐久delivery预约及Registry挡住。
      await Promise.all(deliveries);
    } catch (error) { this.jdkCatalogStatus = 'JDK续作等待：' + (error as Error).message; }
    finally { this.runtimeDependencyResuming_ = false; }
  }

  /** 中断/准入失败保留原选择，只有用户在此明确选择后才再次交付，不把后台刷新当重试。 */
  private showRuntimeDependencyRecovery_(result: RuntimeAppIntentResult): void {
    if(this.updateDialogCtrl_!==null || !UpdatePromptPresenter.claim(this.updatePresenterOwner))return;
    try {
      this.updateDialogCtrl_=new CustomDialogController({
        onWillAppear: (): void => { this.dockBehavior_?.dialog(true) }, onDidDisappear: (): void => { this.dockBehavior_?.dialog(false) },
        builder:UpdateDialog({theme:this.theme,title:'继续上次JDK更新',
        actionLabel:'继续选中目标',newVersion:'原JDK选择已保留',showChangelogEntry:false,
        items:result.items.map((item: RuntimeAppDelivery): UpdateDialogItem=>({id:item.major,title:'JDK '+item.major,current:'上次续作未确认完成',target:item.buildId,sizeLabel:'',description:item.error||'将重新核对原构建和摘要'})),
        onLater:(): void=>{this.closeUpdateDialog_();},onInstallItems:(selected: string[]): void=>{
          try {RuntimeAppDependency.retryInterrupted(this.context,result.generation,selected);this.closeUpdateDialog_();this.resumeRuntimeDependency_(false);}
          catch(error){this.jdkCatalogStatus=(error as Error).message;}
        }}),autoCancel:true,cancel:(): void=>{this.updateDialogCtrl_=null;UpdatePromptPresenter.release(this.updatePresenterOwner);},customStyle:true,alignment:DialogAlignment.Center});
      this.updateDialogCtrl_.open();
    }catch(error){this.updateDialogCtrl_=null;UpdatePromptPresenter.release(this.updatePresenterOwner);this.jdkCatalogStatus=(error as Error).message;}
  }
  /** 简单系统确认只处理旧许可归档，不启动JDK安装，也不为旧记录生成App完成事件。 */
  private async showLegacyRuntimeIntent_(legacy: RuntimeAppLegacy): Promise<void> {
    this.jdkCatalogStatus=legacy.message;
    if(AppStorage.get<boolean>('amclHostPageVisible')!==true||this.showPrivacy)return;
    const answer=await this.getUIContext().getPromptAction().showDialog({
      onWillAppear: (): void => { this.dockBehavior_?.dialog(true) }, onDidDisappear: (): void => { this.dockBehavior_?.dialog(false) },
      title:'处理旧JDK选择',message:legacy.message,
      buttons:[{text:'保留原件并放弃旧续作',color:this.theme.actionText as string},{text:'稍后',color:this.theme.textSecondary as string}]});
    if(answer.index!==0)return;
    RuntimeAppDependency.archiveLegacy(this.context,legacy.body);
    this.jdkCatalogStatus='旧JDK选择已保留归档；需要时请在运行时管理重新选择。';
  }
  /** 失效schema2许可不自动迁移为新目标；手动检查给出保原件的明确放弃出口。 */
  private async showUnusableRuntimeIntent_(intent: RuntimeAppLegacy): Promise<void> {
    if(AppStorage.get<boolean>('amclHostPageVisible')!==true||this.showPrivacy)return;
    const answer=await this.getUIContext().getPromptAction().showDialog({
      onWillAppear: (): void => { this.dockBehavior_?.dialog(true) }, onDidDisappear: (): void => { this.dockBehavior_?.dialog(false) },
      title:'处理失效JDK选择',message:intent.message,
      buttons:[{text:'保留原件并放弃旧续作',color:this.theme.actionText as string},{text:'稍后',color:this.theme.textSecondary as string}]});
    if(answer.index!==0)return;
    RuntimeAppDependency.archiveUnusable(this.context,intent.body);
    this.jdkCatalogStatus='失效JDK选择已保留归档；请在运行时管理选择当前目标。';
  }

  /** 复用 UpdateDialog 的说明、滚动和稍后按钮；选中的 JDK 进入既有统一下载任务。 */
  private showRuntimeUpdateDialog_(manual: boolean): void {
    if (!this.startupFinished_ || this.showMcErrorSheet || this.recoveringSessions_ || this.recoveryPresentationDeferred_) {
      this.pendingRuntimePrompt_ = true;
      this.pendingRuntimePromptManual_ = this.pendingRuntimePromptManual_ || manual;
      return;
    }
    // 已有面板继续持有自己的席位；本次手动意图仅排队，不能提前释放或创建第二个面板。
    if (this.updateDialogCtrl_ !== null) {
      this.pendingRuntimePrompt_ = true; this.pendingRuntimePromptManual_ = this.pendingRuntimePromptManual_ || manual; return;
    }
    // 自动提示在开过游戏后直接消费。后台或隐私页期间仍保留手动意图，等宿主重新可见再展示。
    // 这些准入检查必须先于 claim，否则一次不展示的检查就会占住 App/关于页共用的席位。
    if (!manual && this.gameLaunchedThisSession) return
    if (this.showPrivacy || AppStorage.get<boolean>('amclHostPageVisible') !== true) {
      this.pendingRuntimePrompt_ = true; this.pendingRuntimePromptManual_ = this.pendingRuntimePromptManual_ || manual;
      UpdatePromptPresenter.defer(this.updatePresenterOwner, (): void => { this.drainUpdateDialogs_(); }); return;
    }
    const states = this.getJdkManager_().listVersions();
    const required = states.some((state: JdkVersionInfo): boolean => state.repairRequired === true && !state.userImported);
    if (!manual && required && this.runtimeRequiredDismissed_) return;
    const repository = RuntimeCatalogRepository.instance(this.context)
    const items: UpdateDialogItem[] = []; const targets: Record<string,string> = {}; let total = 0
    for (const state of states) {
      if (state.userImported || (required ? !state.repairRequired : !state.updateAvailable)) continue
      const build = repository.buildFor(state.version); if (build === undefined && !required) continue
      const item: UpdateDialogItem = { id:state.version,title:'JDK ' + state.version + (state.repairRequired ? ' · 兼容修复' : state.rollback ? ' · 回退修复' : ''),
        current:state.installedTag || '旧安装',target:build?.id ?? '等待兼容修复包',sizeLabel:build !== undefined ? formatBytes(build.archive.sizeBytes) : '',
        description:(state.rollback || state.repairRequired ? state.stateText + '\n' : '') + (build !== undefined ? build.notes.join('\n') : this.jdkCatalogStatus) }
      items.push(item);
      if (build !== undefined) { targets[state.version] = build.id + ':' + build.archive.sha256; total += build.archive.sizeBytes; }
    }
    if (items.length === 0) return
    const fingerprint = this.jdkChannel + ':' + JSON.stringify(targets)
    if (!manual && !required && !runtimePromptDue(Date.now(),this.getPrefManager_().jdkDeferredAt,this.getPrefManager_().jdkDeferredTarget,fingerprint)) return
    // 只有确实存在允许提示的更新目标时才申请展示席位；空列表和有效延后均不能阻塞其他更新。
    if (!UpdatePromptPresenter.claim(this.updatePresenterOwner)) {
      this.pendingRuntimePrompt_ = true; this.pendingRuntimePromptManual_ = this.pendingRuntimePromptManual_ || manual;
      UpdatePromptPresenter.defer(this.updatePresenterOwner, (): void => { this.drainUpdateDialogs_(); }); return;
    }
    const defer = (): void => {
      if (required) this.runtimeRequiredDismissed_ = true;
      else { this.getPrefManager_().jdkDeferredAt = Date.now(); this.getPrefManager_().jdkDeferredTarget = fingerprint; }
      this.closeUpdateDialog_()
    }
    let allowDismiss: () => boolean = (): boolean => !required;
    const hasRepairDownload = Object.keys(targets).length > 0;
    try {
      this.updateDialogCtrl_ = new CustomDialogController({
        onWillAppear: (): void => { this.dockBehavior_?.dialog(true) }, onDidDisappear: (): void => { this.dockBehavior_?.dialog(false) },
        builder:UpdateDialog({ theme:this.theme,title:required ? '需要修复 Java 运行环境' : 'JDK 更新',
          reminderLevel:required ? UpdateReminderLevel.REQUIRED : UpdateReminderLevel.NORMAL,
          requiredNotice:{ reason:'检测到旧 JDK 与当前 AMCL 不兼容，需要完成兼容修复。',
            consequence:'修复前，使用这些 JDK 的游戏无法启动。游戏与存档会保留。',exitLabel:'暂不启动游戏' },
          onDismissGuardReady:(guard: () => boolean): void => { allowDismiss = guard; },
          actionLabel:required ? (hasRepairDownload ? '修复所选 JDK' : '重新检查修复包') : '更新所选 JDK',
          newVersion:this.jdkChannel === 'preview' ? '预览通道' : '稳定通道',currentVersion:'',
          releaseDate:repository.snapshot().issuedAt.substring(0,10),sizeLabel:formatBytes(total),
          showChangelogEntry:false,items:items,onLater:defer,
          onInstallItems:(versions: string[]): void => {
            this.closeUpdateDialog_();
            if (required && !hasRepairDownload) { this.checkRuntimeUpdates_(true); return; }
            this.showTasksSheet = true
            for (const version of versions) {
              const build = repository.buildFor(version)
              if (build === undefined || targets[version] !== build.id + ':' + build.archive.sha256 || !this.getJdkManager_().inspect(version).offerUpdate) {
                this.jdkCatalogStatus = '推荐已改变，请重新检查后选择更新'; continue
              }
              const started = Date.now(); const task = new JdkInstallTask(version,this.getJdkManager_(),started,true)
              this.registry.enqueue(task).then((): void => {
                this.updateJdkReadyState()
              }).catch((error: Error): void => {
                this.jdkCatalogStatus = 'JDK ' + version + ' 更新失败：' + error.message
              })
            }
          } }),
        autoCancel:!required,
        onWillDismiss:(action: DismissDialogAction): void => { if (allowDismiss()) action.dismiss(); },
        cancel:(): void => {
          if (required) this.runtimeRequiredDismissed_ = true;
          else { this.getPrefManager_().jdkDeferredAt = Date.now(); this.getPrefManager_().jdkDeferredTarget = fingerprint; }
          this.updateDialogCtrl_ = null; UpdatePromptPresenter.release(this.updatePresenterOwner); this.drainUpdateDialogs_()
        },customStyle:true,alignment:DialogAlignment.Center
      })
      this.updateDialogCtrl_.open()
    } catch (e) {
      // controller 构造或 open 失败时没有可关闭的面板，必须在这里释放刚取得的全局席位。
      this.updateDialogCtrl_ = null; UpdatePromptPresenter.release(this.updatePresenterOwner)
      this.jdkCatalogStatus = '无法打开 JDK 更新面板：' + (e as Error).message
    }
  }

  /** 打开更新日志页。 */
  private openChangelogPage_() {
    try {
      this.getUIContext().getRouter().pushUrl({ url: 'pages/ChangelogPage' })
    } catch (e) {
      AppLogger.warn(TAG, 'push ChangelogPage failed', e, LOG_DOMAIN_UI)
    }
  }

  /** 其它页面请求打开网络诊断 Sheet（把 amcl_open_netdiag_nonce 置时间戳触发）。 */
  onOpenNetDiagReq(): void {
    if (!this.startupFinished_) return;
    if (this.openNetDiagNonce > 0) {
      // 一次请求仅消费一次。下一次页面返回不能重新打开用户已经关闭的诊断。
      this.openNetDiagNonce = 0
      this.showNetDiagSheet = true
    }
  }

  /** 自动复检只服务真实可见且前台的横幅；其它页面报告错误不能唤醒隐藏首页。 */
  onNetBannerChange(): void {
    if (this.netBannerVisible && this.launcherWorkVisible_ && this.launcherWorkForeground_) {
      this.startNetRecheck_()
    } else {
      this.stopNetRecheck_()
    }
  }

  /** 保留15秒周期，但慢请求不叠加；页面/Ability失活时清理定时器。 */
  private startNetRecheck_(): void {
    if (this.netRecheckTimer >= 0) return
    this.netRecheckTimer = setInterval(() => {
      this.runNetCheck_(false)
    }, 15000)
  }

  /** 同时最多一个真实请求；不能取消的网络调用允许自然结束，但旧页结果不回写UI。
   * 初次检查若因离页失效，回到前台后重试一次；周期复检失败保持已有横幅。 */
  private async runNetCheck_(initial: boolean): Promise<void> {
    if (this.netCheckBusy_ || !this.launcherWorkVisible_ || !this.launcherWorkForeground_) return
    const epoch: number = this.netCheckEpoch_
    this.netCheckBusy_ = true
    if (initial) this.netInitialCheckPending_ = false
    try {
      const ok: boolean = await quickConnectivityCheck()
      if (epoch !== this.netCheckEpoch_ || !this.launcherWorkVisible_ || !this.launcherWorkForeground_) {
        if (initial) this.netInitialCheckPending_ = true
        return
      }
      if (initial && !ok) this.netBannerText = '网络连接异常，下载 / 搜索可能不可用，点此检测'
      if (initial || ok) this.netBannerVisible = !ok
    } catch (_) { /* 检查失败不改变用户现有状态，也不阻止其它业务。 */ }
    finally {
      this.netCheckBusy_ = false
      if (this.netInitialCheckPending_ && this.launcherWorkVisible_ && this.launcherWorkForeground_) {
        this.runNetCheck_(true)
      }
    }
  }

  private stopNetRecheck_(): void {
    if (this.netRecheckTimer >= 0) {
      clearInterval(this.netRecheckTimer)
      this.netRecheckTimer = -1
    }
  }

  /**
   * 启动轻量网络自检（每冷启动一次）：疑似异常时点亮顶部横幅，引导用户做完整检测。
   * 只读心跳，不弹窗、不阻塞；正常则隐藏横幅。横幅显示后由 onNetBannerChange 启动周期复检。
   */
  private initNetworkCheck(): void {
    this.netInitialCheckPending_ = true
    this.runNetCheck_(true)
  }

  /** 页面owner只持有公开状态监听，退出时不关闭进程级会话或正在进行的下载。 */
  private relayStatusUnsubscribe_: (() => void) | null = null;
  /** Native没有常驻ArkTS事件；只有可见设置页每3秒采样一次，其他页零轮询。 */
  private relayStatusTimer_: number = -1;

  /** 共用页面/应用可见性，迟到握手状态也不能写入已离开的Index实例。 */
  private relayPageVisible_(): boolean {
    return this.startupAlive_ && this.startupRouteVisible_ && this.launcherInitializationComplete_
      && AppStorage.get<boolean>('amclHostPageVisible') !== false;
  }

  /** 只将当前真实快照映射成既有设置提示，不把最初握手Promise的ok缓存为长期就绪。 */
  private applyRelayStatus_(status: RelayStatus): void {
    if (!this.relayPageVisible_()) return;
    const text = relayStatusText(status);
    if (this.accelStatus !== text) this.accelStatus = text;
  }

  /** 可见页面订阅会话/续签变化；Native熔断/恢复仅在设置页可见且开关开启时低频采样。 */
  private syncRelayObservation_(): void {
    if (!this.relayPageVisible_()) { this.stopRelayObservation_(); return; }
    const client = getRelayClient();
    if (this.relayStatusUnsubscribe_ === null) {
      this.relayStatusUnsubscribe_ = client.subscribeStatus((status: RelayStatus): void => { this.applyRelayStatus_(status); });
    }
    const sampling = this.currentTab === 2 && this.startupFinished_ && this.accelDownload;
    if (sampling && this.relayStatusTimer_ < 0) {
      this.relayStatusTimer_ = setInterval((): void => {
        if (!this.relayPageVisible_()) { this.stopRelayObservation_(); return; }
        client.refreshStatus();
      }, 3000);
    } else if (!sampling && this.relayStatusTimer_ >= 0) {
      clearInterval(this.relayStatusTimer_); this.relayStatusTimer_ = -1;
    }
    client.refreshStatus();
  }

  /** 幂等撤销自有timer和订阅；与Native owner/下载任务生命周期分开，不触发网络重试。 */
  private stopRelayObservation_(): void {
    if (this.relayStatusTimer_ >= 0) { clearInterval(this.relayStatusTimer_); this.relayStatusTimer_ = -1; }
    if (this.relayStatusUnsubscribe_ !== null) {
      const unsubscribe = this.relayStatusUnsubscribe_; this.relayStatusUnsubscribe_ = null; unsubscribe();
    }
  }

  /**
   * 初始化加速网关：准备设备信息 → 握手 → 注入 native。
   *
   * 全程不抛异常、不阻塞 UI：握手失败只把原因写进 accelStatus 给设置页展示，
   * 下载自动走直连。加速是增强，不能因为它让人下不了东西。
   */
  private initRelay_(): void {
    if (!DistributionPolicy.allowPublisherServices()) { this.disableRelay_(); return }
    let client = getRelayClient()
    // deviceId 持久化，保证同一台设备在面板里是同一条记录（便于溯源与配额）
    let did = this.getPrefManager_().relayDeviceId
    if (did.length === 0) {
      did = generateDeviceId()
      this.getPrefManager_().relayDeviceId = did
    }
    client.setDeviceInfo({
      deviceId: did,
      appVersionCode: UpdateChecker.currentVersionCode(),
      appVersionName: APP_VERSION,
      model: deviceInfo.productModel,
      osVersion: deviceInfo.osFullName,
      abi: deviceInfo.abiList,
    })
    this.syncRelayObservation_()
    client.setEnabled(true).then((): void => {
      // 每次会话/clear/续签均由订阅发布；旧Promise这里只请求当前状态重采样，
      // 不依据旧ok重开网关，也不覆盖新代次已经生效的来源选择或提示。
      client.refreshStatus()
    })
  }

  /** 关闭加速：清 native 配置，恢复原有源偏好 */
  private disableRelay_(): void {
    getRelayClient().setEnabled(false)
    this.accelStatus = ''
    this.syncRelayObservation_()
  }

  /**
   * 启动时初始化检查更新（aboutToAppear 调，同一进程用 autoUpdateCheckStarted 去重）：
   *   1. 即时红点：缓存目标与实际安装版本走相同的code/发行名/通道判据，无需联网。
   *   2. 自动联网：距上次成功检查满 24h 才拉 update.json。
   *      - 有新版 且 本次会话【尚未启动游戏】→ 弹更新提示框（+ 红点）。
   *      - 有新版 但 用户已点过「启动游戏」→ 只保留红点，不弹框（不打扰）。
   *      - 「稍后」后 24h 内不联网、不弹框，红点保留；期满后刷新 manifest 并再次弹框。
   */
  private initUpdateCheck(): void {
    if (this.autoUpdateCheckStarted) return
    this.autoUpdateCheckStarted = true
    let cur = UpdateChecker.currentVersionCode()
    // 上架轨（应用市场分发）：更新交由应用市场，App 内不做 GitHub 检查更新（不弹窗、不点红点）。
    // 未来方向：接入应用市场更新接口 / 跳转应用市场详情页。侧载轨保持 GitHub update.json 自检。
    if (DistributionPolicy.isStore() || !UpdateChecker.automaticAllowed()) return
    let hasCachedUpdate: boolean = UpdateChecker.hasCachedUpdate(
      cur, this.getPrefManager_().appUpdateLatestSeen(ProductBuildProfile.product,this.getPrefManager_().appUpdateChannel),UpdateChecker.currentVersionName(),
      this.getPrefManager_().appUpdateLatestName(ProductBuildProfile.product,this.getPrefManager_().appUpdateChannel),this.getPrefManager_().appUpdateChannel)
    this.updateDot = hasCachedUpdate
    let now: number = Date.now()
    if (!UpdateChecker.shouldRunAutoCheck(
      now,
      this.getPrefManager_().appUpdateLastCheck(ProductBuildProfile.product,this.getPrefManager_().appUpdateChannel),
      this.getPrefManager_().appUpdateDeferredAt(ProductBuildProfile.product,this.getPrefManager_().appUpdateChannel),
      hasCachedUpdate
    )) {
      AppLogger.debug(TAG,
        `auto update check throttled: cached=${hasCachedUpdate ? 'yes' : 'no'} `
          + `lastCheckAt=${this.getPrefManager_().appUpdateLastCheck(ProductBuildProfile.product,this.getPrefManager_().appUpdateChannel)} `
          + `deferredAt=${this.getPrefManager_().appUpdateDeferredAt(ProductBuildProfile.product,this.getPrefManager_().appUpdateChannel)}`,
        LOG_DOMAIN_UI)
      return
    }
    const channel = this.getPrefManager_().appUpdateChannel
    UpdateChecker.checkForUpdate(undefined, ProductBuildProfile.product, channel).then((res: UpdateCheckResult) => {
      if(channel !== this.getPrefManager_().appUpdateChannel) return
      this.applyUpdateResult(res)
      if (res.ok && res.hasUpdate && res.manifest !== null && !UpdateChecker.isStableReturn(res.manifest) && !this.gameLaunchedThisSession
          && UpdateChecker.shouldShowAutoPrompt(Date.now(), this.getPrefManager_().appUpdateDeferredAt(ProductBuildProfile.product,this.getPrefManager_().appUpdateChannel))) {
        this.showUpdateDialog(res.manifest, false)
      }
    }).catch((e: Error) => {
      AppLogger.warn(TAG, 'auto update check failed', e, LOG_DOMAIN_UI)
    })
  }

  /** 把检查结果落到红点 + 持久化（节流时间戳 + latestSeen），手动/自动共用。 */
  private applyUpdateResult(res: UpdateCheckResult): void {
    if (!res.ok || res.manifest === null) return
    const channel=this.getPrefManager_().appUpdateChannel
    if((UpdateChecker.selectedChannel(res.manifest))!==channel) return
    this.getPrefManager_().rememberAppUpdate(ProductBuildProfile.product,channel,res.manifest.versionCode,
      UpdateChecker.targetKey(res.manifest,ProductBuildProfile.product))
    this.updateDot=res.hasUpdate && !UpdateChecker.isStableReturn(res.manifest)
  }

  /** 用系统浏览器打开外部链接（release 下载页）。 */
  private openExternalUrl(url: string) {
    // store即便从旧缓存/错误兜底来到这里，也不恢复一般网页下载或更新跳转。
    if (DistributionPolicy.isStore()) return
    if (!url || url.length === 0) {
      try { this.getUIContext().getPromptAction().showToast({ message: '下载链接为空', duration: 2000 }) } catch (e) { /* */ }
      return
    }
    let want: Want = {
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: url,
    }
    try {
      this.context.startAbility(want)
    } catch (e) {
      AppLogger.error(TAG, 'open url failed', e, LOG_DOMAIN_UI)
      try { this.getUIContext().getPromptAction().showToast({ message: '无法打开浏览器', duration: 2000 }) } catch (e2) { /* */ }
    }
  }

  private refreshLauncherLog() {    try {
      this.launcherLog = testNapi.amclLogRead(65536)
    } catch (e) {
      this.launcherLog = '读取日志失败: ' + formatError(e)
    }
  }

  /** 取 App 版本名 (versionName + versionCode)，失败返回空串。 */
  private appVersionLabel(): string {
    try {
      let info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT)
      let name = info.versionName ?? ''
      let code = info.versionCode
      if (name.length === 0) return ''
      return name + ' (' + code + ')'
    } catch (e) {
      return ''
    }
  }

  /** 单次复制锁防止重复系统请求；应用摘要明确不夹带任何推测的历史游戏正文。 */
  private exportingAppLog: boolean = false

  private launcherDiagnosticSummary_(): string {
    AppLogger.flush()
    const log = testNapi.amclLogRead(65536)
    const env: DiagnosticEnv = { appVersion: this.appVersionLabel(),
      note: '当前应用诊断摘要；启动器日志尾部最多 64 KiB。游戏会话请在活动账本中单独查看与导出。' }
    return sanitizeLogForExport(DiagnosticBundle.buildEnvHeader(env)
      + '\n\n===== 启动器运行日志（最近 64 KiB）=====\n' + log, LogExportTarget.CLIPBOARD)
  }

  private async exportLogToClipboard(): Promise<boolean> {
    if (this.exportingAppLog) return false
    this.exportingAppLog = true
    try {
      const text = this.launcherDiagnosticSummary_()
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text))
      this.statusMsg = '应用诊断摘要已复制'
      this.safeToast_(this.statusMsg)
      return true
    } catch (e) {
      this.statusMsg = '复制失败：' + formatError(e)
      this.safeToast_(this.statusMsg)
      return false
    } finally { this.exportingAppLog = false }
  }

  /** 最近游戏入口按历史活动身份导航，共用 Evidence 阅读器；不从所选版本猜测上一局。 */
  private async openLatestGameLog_(): Promise<boolean> {
    try {
      const store = getDownloadHistoryStore()
      await store.init(this.context)
      const epoch = this.recoveryPresentationEpoch_
      const snapshot = await store.readSnapshotAsync((): boolean => epoch !== this.recoveryPresentationEpoch_)
      const recent = snapshot.records.find((record: ActivityRecord): boolean => record.category === ActivityCategory.LAUNCH)
      if (recent === undefined) { this.safeToast_('尚无游戏活动，启动一次游戏后可在这里查看'); return false }
      const params: Record<string, Object> = { 'activityId': recent.startedAt, 'view': 'logs' }
      await this.getUIContext().getRouter().pushUrl({ url: 'pages/ActivityLogPage', params: params })
      return true;
    } catch (e) { this.safeToast_('无法打开游戏日志：' + (e as Error).message); return false; }
  }

  /**
   * 启动 MC 版本下载。
   *
   * 2026-05-23新增 fabricApi 参数：非 null 时在 MC 任务 DONE 后串行 enqueue
   * 一个 ResourceInstallTask将 Fabric API jar 装进 versions/<versionName>/mods/。
   * MC 任务失败 / cancel 时 promise reject，自动跳过伴随装载。
   */
  private beginDownload(gameVersion: string, loaderType: ModLoaderType | null,
    loaderVersion: string, versionName: string,
    fabricApi: RemoteVersion | null, fabricApiIconUrl: string = ''): VersionInstallation {
    // 输入生效后再到达此处，重新核对在途任务与目标，两个调用方均不能用旧页面快照覆盖现存实例。
    const reason = versionInstallNameError(this.mcRoot(), versionName);
    if (reason || this.isMcDownloading_()) throw new Error(reason || '已有下载任务进行中');
    const admission = this.loaderAdmission_(gameVersion, loaderType);
    if (admission) throw new Error(admission === 'INSTALLER_JIT_REQUIRED' ? '安装器需要可用的 JIT' : '安装器需要兼容的 JDK');
    // v6.5：registry.enqueue 会判重复 id 并拒绝，不再需要 Index 自己判 mcDownloading。
    let mcDir = this.mcRoot()
    let filesDir = this.context.filesDir
    const installIsolation = this.versionIsolation
    let adapter = new McVersionTask(gameVersion, loaderType, loaderVersion, versionName, mcDir, filesDir)
    this.statusMsg = '正在下载 ' + versionName + '...'
    // 归还暂停任务的调度槽不代表版本已就绪，随装项只跟随本次实际完成的安装。
    let mcPromise = this.registry.enqueueVersionInstall(adapter)
    mcPromise.catch((e: Error) => {
      // 已受理的任务由 syncStatusFromRegistry_ 按真实终态展示。这里只处理未取得活动号的准入失败。
      if (adapter.startedAtMs > 0) return
      AppLogger.warn(TAG, 'enqueue MC task rejected', e, LOG_DOMAIN_DOWNLOAD)
      this.statusMsg = '下载启动失败: ' + e.message
    })
    const submission: VersionInstallation = { adapter: adapter, completion: mcPromise };
    if (fabricApi !== null) {
      const selection: RemoteVersion = fabricApi;
      // 父任务真正结束后才构造选中的 Fabric API 子任务，返回对象代表精确的这次请求。
      const companion = mcPromise.then((): VersionCompanionTask =>
        this.enqueueFabricApiCompanion_(versionName, selection, fabricApiIconUrl, mcDir, installIsolation, adapter.startedAtMs));
      companion.catch((error: Error): void => {
        AppLogger.info(TAG, 'Fabric API 伴随安装未派发：' + error.message, LOG_DOMAIN_DOWNLOAD);
      });
      submission.companion = companion;
    }
    return submission;
  }

  private enqueueFabricApiCompanion_(versionName: string, fabricApi: RemoteVersion, iconUrl: string,
    mcDir: string, isolation: boolean, parentActivityId: number): VersionCompanionTask {
    const dm = DownloadManager.instance();
    const cache = getMetadataCacheStore();
    const mr = new ModrinthRepository(dm, cache, (): ModrinthSourceMode => resolveModrinthSourcePreference(
      this.modSource, getModrinthSourceMode(), getRelayClient().isEnabled()),
      'AMCL/mod-install', (): boolean => this.cacheRemoteMeta);
    const cf = new CurseForgeRepository(dm, cache, 'AMCL/mod-install', (): boolean => true, (): boolean => this.cacheRemoteMeta,
      () => resolveCurseForgeFileSourcePreference(this.modSource, getRelayClient().isEnabled()));
    const request: ModInstallRequest = { mcDir: mcDir, versionId: versionName, versionIsolation: isolation,
      root: fabricApi, title: 'Fabric API', router: new ModSourceRouter([mr, cf]), optionalIds: [] };
    const task = new ModInstallTask(request);
    // 附属安装由这次游戏下载直接触发，保留真实父活动而非靠相近时间猜测。
    task.view.parentActivityId = parentActivityId;
    task.view.activityRelation = 'companion';
    if (iconUrl.length > 0) task.view.iconUrl = iconUrl;
    const completion = this.registry.enqueue(task);
    completion.catch((e: Error): void => {
      this.statusMsg = 'Fabric API 安装失败：' + e.message;
      AppLogger.warn(TAG, this.statusMsg, e, LOG_DOMAIN_DOWNLOAD);
    });
    return { view: task.view, completion: completion };
  }

  /** 只记当前registry中每个任务最近一个尝试的UI投影，移除任务后立即释放主键。 */
  private registryTerminalProjection_: Map<string, string> = new Map<string, string>()

  /**
   * 页面仅响应业务终态的展示副作用；开账、历史和封账由Registry执行owner负责。
   * 因此隐藏页/销毁页不再影响日志完整性，重试无需重新进入原下载页面。
   */
  private syncStatusFromRegistry_(): void {
    const views = this.registry.listAll()
    const liveIds = new Set<string>()
    for (const v of views) {
      liveIds.add(v.id)
      if (!isTerminalState(v.state)) continue
      const key = v.startedAtMs.toString() + ':' + v.state
      if (this.registryTerminalProjection_.get(v.id) === key) continue
      this.registryTerminalProjection_.set(v.id, key)
      if (v.category === TaskCategory.JDK) { this.updateJdkReadyState(); continue }
      if (v.category === TaskCategory.MOD && v.activityMcDir === this.mcRoot()) {
        // 同根的普通模组与 Fabric API 共用终态入口，重新读取当前实例目录，不按任务计数累加。
        this.scanInstalledModsCount()
        continue
      }
      if (v.category === TaskCategory.MODPACK) {
        // 冷恢复摘要没有新活动，不重复应用启动偏好、不把历史部分完成当成本轮安装成功。
        if (v.restored) continue
        if (v.state === UnifiedTaskState.DONE) {
          this.statusMsg = v.title + ' 整合包安装完成'
          this.applyModpackResult_(v.id); this.scanVersions()
        } else if (v.state === UnifiedTaskState.ERROR) this.statusMsg = '整合包安装失败: ' + v.errorMessage
        continue
      }
      if (v.category !== TaskCategory.MC_VERSION) continue
      const service = this.registry.getAdapter(v.id)
      if (service instanceof RepairTask || service instanceof ForgeRepairTask) {
        if (v.state === UnifiedTaskState.DONE) this.scanVersions()
      } else if (service instanceof McVersionTask) {
        if (v.state === UnifiedTaskState.DONE) {
          this.statusMsg = v.title + ' 下载完成'
          // 下载原件始终属于创建任务时的根。不能用另一根中的同名版本覆盖当前玩家选择。
          if (v.activityMcDir === this.mcRoot()) {
            this.scanVersions(); this.mcVersion = v.title; this.savePreferences()
          }
        } else if (v.state === UnifiedTaskState.ERROR) {
          this.statusMsg = '下载失败: ' + v.errorMessage; this.showTasksSheet = true
        } else this.statusMsg = '已取消: ' + v.title
      }
    }
    for (const id of Array.from(this.registryTerminalProjection_.keys())) {
      if (!liveIds.has(id)) this.registryTerminalProjection_.delete(id)
    }
  }

  /**
   * 整合包安装完成后：把推荐启动参数（user_jvm_args.txt 解析）应用到该版本的启动覆盖，
   * 并把缺失项数反映到状态栏。决策5：整合包附带的特殊启动配置必须生效。
   */
  private applyModpackResult_(taskId: string): void {
    let adapter = this.registry.getAdapter(taskId)
    if (!adapter) return
    let mp = adapter as object as ModpackInstallTask
    let res = mp.getResult()
    if (res === null) return
    const resultVersionName: string = res.versionName
    let args = res.recommendedJvmArgs
    let xmx = res.recommendedMaxMemMb
    if ((args !== undefined && args.length > 0) || xmx > 0) {
      // 安装成功只确认文件。偏好必须按同一活动和根写入，未确认时给出可恢复的独立提示。
      const view = mp.view
      const activity = view.startedAtMs
      const current = (): boolean => this.startupAlive_ && this.mcRoot() === view.activityMcDir &&
        this.registry.getAdapter(taskId) === mp && view.startedAtMs === activity
      this.getPrefManager_().saveVersionJvmArgs(resultVersionName, args ?? '', xmx ?? 0, true, current)
        .then((): void => {
          if (current()) AppLogger.info(TAG, '已确认整合包推荐设置：' + resultVersionName, LOG_DOMAIN_LAUNCH)
        }).catch((error: Error): void => {
          AppLogger.warn(TAG, '整合包已安装，推荐启动设置未能确认', error, LOG_DOMAIN_LAUNCH)
          if (this.startupAlive_) this.safeToast_(resultVersionName + ' 已安装，推荐启动设置未能确认，请在实例设置中检查')
        })
    }
    if (res.missing.length > 0) {
      this.statusMsg = res.versionName + ' 安装完成，但有 ' + res.missing.length + ' 项缺失'
    }
  }

  /**
   * 打开错误 Sheet 的**唯一入口**（M3）。
   *
   * 收敛前有两类打开方式各写一遍状态：冷启动会话恢复直接塞三个 @State，别处想打开就
   * 没办法。现在统一按 sessionKey 从持久化的活动记录取快照 —— 冷启动、活动记录
   * 「查看详情」、（后续 M4/M5 的）消息中心与灵动弹窗都走这一个函数。
   *
   * 与 `shouldDiagnose` 门控的关系（§4.3）：门控只管**是否自动弹**。走到这个函数时
   * 说明要么已经判定该弹，要么是用户**主动点开**的 —— 后者即使 `not_diagnosable`
   * 也必须允许，用户明确想看日志，这时候拦他没有道理。
   *
   * @param sessionKey 会话主键（= ActivityRecord.startedAt）
   */
  private openErrorSheetBySession_(sessionKey: number, expectedEpoch: number | undefined = undefined): Promise<boolean> {
    if (sessionKey <= 0) return Promise.resolve(false)
    let store = getDownloadHistoryStore()
    return store.waitReady().then((): boolean | Promise<boolean> => {
      if (!this.startupFinished_ || !this.startupRouteVisible_ || this.showPrivacy || this.updateDialogCtrl_ !== null) return false;
      if (this.showMcErrorSheet && this.mcErrorSessionKey !== sessionKey) return false;
      if (expectedEpoch !== undefined && (expectedEpoch !== this.recoveryPresentationEpoch_
        || AppStorage.get<boolean>('amclHostPageVisible') === false)) return false
      let rec = store.findByStartedAt(sessionKey)
      if (rec === null) {
        this.safeToast_('这条记录已被清理，无法查看详情')
        return false
      }
      let snap = resolveSessionSnapshot(rec, this.mcRoot())
      // 只用已核归属的清单文件或带本局活动号的工作日志；旧账本路径和时间近似都不能证明归属。
      const logTail = snap.logExact && !snap.logExpired ? readSnapshotLogTail(snap) : ''
      const summary = (rec.errorMessage && rec.errorMessage.length > 0)
        ? rec.errorMessage
        : SessionMarker.extractErrorSummary(logTail)
      // 中断及成功的裁决说明不属于异常摘要。历史重看仍可读同局原文，并保留裁决的说明。
      const neutral = rec.status === ActivityStatus.ABORTED || rec.status === ActivityStatus.SUCCESS
      let diagnosis = neutral ? classifyMcError('', '', snap.version) : classifyMcError(summary, logTail, snap.version)
      if (neutral && rec.errorMessage) diagnosis.techDetail = rec.errorMessage
      if (diagnosis.category === 'not_diagnosable' && (rec.status === ActivityStatus.CRASHED || rec.status === ActivityStatus.FAILED)) {
        // 已裁决为失败的历史可能只剩状态；区分“原因未知”和“未发现故障”。
        diagnosis = classifyMcError('活动记录显示本次游戏异常结束，现有日志未能确定具体原因。', '', snap.version)
      }
      this.configureMcErrorMemory_(diagnosis, snap.version, rec.mcDir ?? '')
      this.mcErrorDiagnosis = diagnosis
      this.mcErrorLogTail = logTail
      this.mcErrorVersion = snap.version
      this.mcErrorRoot_ = rec.mcDir ?? ''
      this.mcErrorSessionKey = snap.sessionKey
      const shown: Promise<boolean> = this.waitForErrorSheet_(sessionKey);
      this.showMcErrorSheet = true
      AppLogger.info(TAG, 'error sheet reopened: key=' + sessionKey
        + ' log=' + snap.logPath + ' archive=' + snap.logArchiveIndex
        + ' exact=' + snap.logExact,
        LOG_DOMAIN_LAUNCH)
      return shown
    }).catch((e: Error) => {
      AppLogger.warn(TAG, 'openErrorSheetBySession failed', e, LOG_DOMAIN_LAUNCH)
      return false
    })
  }

  /** @Watch：别的页面把 sessionKey 写进 AppStorage 请求打开错误 Sheet（活动记录「查看详情」）。 */
  onOpenErrorSheetReq(): void {
    if (!this.startupFinished_ || this.showPrivacy || this.updateDialogCtrl_ !== null) return;
    const key: number = this.openErrorSheetSession;
    if (key <= 0 || (this.showMcErrorSheet && this.mcErrorSessionKey !== key)) return;
    const witness = MessageDestination.witness(key);
    this.openErrorSheetBySession_(key).then((shown: boolean): void => {
      witness(shown);
      // 只有同一个请求确实显示后才消费，期间到来的新会话请求不能被旧闭包清掉。
      if (shown && this.openErrorSheetSession === key) this.openErrorSheetSession = 0;
    });
  }

  private safeToast_(msg: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: msg, duration: 2400 })
    } catch (e) { /* UI 已销毁，忽略 */ }
  }

  /**
   * @Watch：前台收到消息 → 弹自定义灵动弹窗（M5.6）。
   *
   * 只有前台会走到这里（后台由 AppNotifier 发系统通知）。用自定义浮层而不是
   * promptAction.showToast，因为后者不可点击、也放不下标题+正文两行，
   * 而「点一下回到错误 Sheet」正是这条消息的意义所在。
   */
  onPendingToast(): void {
    if (!this.startupFinished_) return;
    let id = this.pendingToastMsgId
    if (id.length === 0) return
    this.pendingToastMsgId = ''   // 立即清空，允许下一条
    let store = getAppMessageStore()
    store.init(this.context).then(() => {
      let hit: AppMessage | null = null
      for (let m of store.list()) {
        if (m.id === id) { hit = m; break }
      }
      if (hit === null) return
      this.toastMessage_ = hit;
      this.toastTitle = hit.title
      this.toastBody = hit.body
      this.toastMsgId = hit.id
      this.toastSessionKey = 0
      if (hit.action.type === AppMessageActionType.OPEN_ERROR_SHEET) {
        let k = Number.parseInt(hit.action.payload, 10)
        if (!Number.isNaN(k)) this.toastSessionKey = k
      }
      this.unreadCount = store.unreadCount()
      this.toastVisible = true
    }).catch((e: Error) => {
      AppLogger.warn(TAG, 'onPendingToast failed', e, LOG_DOMAIN_UI)
    })
  }

  /** 点灵动弹窗：标已读 + 回到对应会话的错误 Sheet。 */
  private async onToastTap_(): Promise<SkillFields> {
    let id = this.toastMsgId
    let key = this.toastSessionKey
    this.toastVisible = false
    const snapshot = this.toastMessage_;
    if (!id || !snapshot || snapshot.id !== id) return { 'state':'unknown', 'reason':'messageChanged' };
    try {
      await getAppMessageStore().markRead(id,snapshot);
      refreshUnreadCount();
    } catch (_) { return { 'state':'failed', 'reason':'messageNotCommitted' }; }
    let shown = snapshot.action.type === AppMessageActionType.NONE;
    if (this.toastMsgId === id && this.startupAlive_ && this.startupRouteVisible_) {
      if (snapshot.action.type === AppMessageActionType.OPEN_ERROR_SHEET && key > 0 && String(key) === snapshot.action.payload) {
        shown = await this.openErrorSheetBySession_(key);
      } else if (snapshot.action.type === AppMessageActionType.OPEN_PAGE && snapshot.action.payload.length > 0) {
        try {
          await this.getUIContext().getRouter().pushUrl({ url:snapshot.action.payload });
          const page = this.getUIContext().getRouter().getState().name;
          shown = page === snapshot.action.payload || 'pages/' + page === snapshot.action.payload;
        } catch (_) { shown = false; }
      }
    }
    return { 'state':shown ? 'ready' : 'unknown', 'read':true, 'destinationReached':shown,
      'visible':this.toastVisible, 'unread':getAppMessageStore().unreadCount() };
  }

  // v6.5: cancel/perform/retry/pause/resume/resetDownloadUiState 全部迁出到 DownloadTaskRegistry。
  // 调用入口：DownloadTasksSheet 内部按钮 → registry.cancel/pause/resume/retry(id)

  private isMcDownloading_(): boolean {
    if (this.tasksRev < 0) return false;
    for (const v of this.registry.listByCategory(TaskCategory.MC_VERSION)) {
      if (isActiveState(v.state) || v.state === UnifiedTaskState.PAUSED || v.state === UnifiedTaskState.WAITING) return true;
    }
    if (this.mcVersion.length === 0) return false;
    const dir = resourceKindToInstallDir(ResourceKind.MOD, this.mcRoot(), this.mcVersion, this.versionIsolation);
    if (modInstallationActive(dir)) return true;
    for (const v of this.registry.listByCategory(TaskCategory.MOD)) {
      if ((v.id.startsWith('mod-plan:' + dir + ':') || v.id.endsWith('@dir=' + dir))
        && (isActiveState(v.state) || v.state === UnifiedTaskState.WAITING)) return true;
    }
    return false;
  }

  // ==================== UI 构建 ====================

  /**
   * 构造单个 HDS dock tab 的 BottomTabBarStyle（官方推荐做法）。
   *
   * 按 HarmonyOS 官方文档 ui-design-hds-component-material 的 MENU_CONFIG 范式，
   * 但图标/文字色用 BottomTabBarStyle.iconStyle / labelStyle 这一对官方 API
   * 直接驱动，不再用 SymbolGlyphModifier 上的双 sys.color fontColor —— 后者
   * 在玻璃 dock 上对比度不够，浅色态会偏白。
   *
   * 颜色来源完全跟主题：
   *   · 未选中：theme.tabInactive，保持中性阅读层次。
   *   · 选中：theme.actionText，按明暗和所选强调方案提供可读前景。
   *
   * 之所以做成方法不做成 const 数组：每个 tab 的两个 modifier 都是 new 出来的实例，
   * 直接放到 class field 里会被多次共享导致主题切换时状态错乱。
   */
  private buildDockTabBar(iconRes: Resource, label: string): BottomTabBarStyle {
    // SymbolGlyphModifier 只指定图标资源 + 单色渲染；颜色让外层 iconStyle 给
    let normal = new SymbolGlyphModifier(iconRes)
      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      .fontColor([this.theme.tabInactive])
    let selected = new SymbolGlyphModifier(iconRes)
      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      // 自定义Symbol modifier不继承iconStyle的着色，必须显式提供主题前景。
      .fontColor([this.theme.actionText])
    return new BottomTabBarStyle({ normal, selected }, label)
      .iconStyle({
        selectedColor: this.theme.actionText,
        unselectedColor: this.theme.tabInactive,
      })
      .labelStyle({
        selectedColor: this.theme.actionText,
        unselectedColor: this.theme.tabInactive,
      })
  }

  /**
   * 准备阶段保持主内容的布局与组件实例，避免开放首页时重新构造整棵 UI 树；
   * 隐藏同时禁止输入，真实首页的可见与点击资格由同一个就绪状态控制。
   */
  build() {
    Stack() {
      if (this.launcherInitializationComplete_) {
        this.LauncherLayers_()
      }
      if (!this.startupFinished_) {
        StartupSplash({
          ready: this.launcherStartupReady_ && this.startupHomeLaidOut_,
          sceneReady: this.shorePlain_ || this.startupSceneReady_ || this.shoreUnavailable_ || this.currentTab !== 0 ||
            this.launchDispatching_ || this.desktopPreparing || this.isRunning || this.storeHasSession_,
          failed: this.launcherStartupFailed_,
          isDark: resolveIsDark(this.themeMode, this.systemIsDark),
          active: this.startupRouteVisible_ && this.launcherWorkForeground_,
          reducedMotion: this.startupReduced_,
          targetRect: this.startupTarget_,
          onFirstFrame: (): void => { this.beginLauncherPreparation_(); },
          onReveal: (): void => { this.revealStartupHome_(); },
          onFinished: (): void => { this.finishStartup_(); },
          onRetry: (): void => { this.retryStartup_(); }
        })
      }
      // 隐私页必须在开屏挡层上方；同意后才可能触发下载目录的系统授权。
      if (this.showPrivacy) {
        PrivacyConsentDialog({
          theme: this.theme,
          saving: this.savingPrivacy_,
          onAgree: () => { this.onPrivacyAgree() },
          onDisagree: () => { this.onPrivacyDisagree() },
        })
      }
    }
    .width('100%').height('100%')
    .backgroundColor(this.startupRevealed_ ? this.theme.bgPrimary
      : resolveIsDark(this.themeMode, this.systemIsDark) ? '#101114' : '#F3F4F6')
  }

  /** 由实际窗口判断横向，不能让平板的窄分屏跟着手机变化。 */
  private phoneLandscape_(): boolean {
    return this.deviceForm === DeviceForm.PHONE &&
      shoreMode(this.fabViewportWidth, this.fabViewportHeight) !== ShoreMode.Portrait
  }

  /** 浮栏宽度和悬浮球避让均使用首页的实际布局策略，其他页面保留系统默认值。 */
  private homeSideLayout_(): ShoreLayout | undefined {
    if (this.currentTab !== 0 || !this.phoneLandscape_()) return undefined
    const layout = new ShoreLayout(this.fabViewportWidth, this.fabViewportHeight, this.topSafeHeight,
      this.bottomSafeHeight, true, deviceInfo.apiAvailable('6.1.0'))
    return layout.sidePanel ? layout : undefined
  }

  private homePanelReserve_(): number {
    const layout = this.homeSideLayout_()
    return layout ? layout.panelEnd + (this.shoreFolded_ ? layout.rail : layout.panel) : 0
  }

  /** 只有前台启动器能收展。遮挡期间暂停计时，关闭后重新计时，不读取下载进度或壁纸帧。 */
  private syncDock_(): void {
    if (!this.startupAlive_ || !this.startupFinished_) return
    // 窗口回流时独立游戏可能稍后才完成停止。状态过渡后恢复调度，不在局内维护消息计时器。
    if(!this.readyForNotice_() && this.remoteTimer_>=0)this.remoteStop_();
    else if(this.readyForNotice_() && this.remoteTimer_<0 && this.remoteDialog_===null)this.remoteWake_();
    if(this.remoteBanner_!==null && (this.currentTab!==0||this.showPrivacy||this.showMessages_||this.showAccountListSheet||
      this.showVerifyOverlay||this.showMcErrorSheet||this.showTasksSheet||this.showVersionManager||this.showVersionConfig||
      this.showNetDiagSheet||this.showDeleteConfirm||this.showPreLaunchSheet||this.shoreWatch_||this.shoreOverview_))this.remoteBanner_=null;
    if (!this.dockBehavior_) {
      if ((!this.immersiveLight.collapseOnScroll && !this.immersiveLight.autoHide) ||
        !deviceInfo.apiAvailable('6.1.0')) return
      this.dockBehavior_ = new LauncherDockBehavior(this.tabController, this.launcherWindow_,
        (collapsed: boolean): void => { this.dockCollapsed_ = collapsed }, this.startupReduced_)
    }
    const active = this.startupRouteVisible_ && this.downloadHostVisible_ && this.launcherWorkForeground_ &&
      !this.shoreWatch_ && !this.launchDispatching_ && !this.isRunning && !this.desktopPreparing && !this.storeHasSession_
    const covered = this.showPrivacy || this.showMessages_ || this.shoreOverview_ || this.showTasksSheet ||
      this.showVersionConfig || this.showLogDialog || this.showVersionManager || this.showAccountListSheet ||
      this.showMcErrorSheet || this.showNetDiagSheet || this.showPreLaunchSheet || this.showVerifyOverlay ||
      this.showDeleteConfirm ||
      (this.currentTab === 1 && this.downloadCovered_) || (this.currentTab === 2 && this.settingsCovered_)
    this.dockBehavior_.sync(this.immersiveLight, this.currentTab, this.isLandscape, active, covered)
  }

  /** 原生胶囊收拢后，扁平的短线向中心聚拢并抬起尖端。展开时反向压平，不叠加圆形底座。 */
  private dockHandleEffect_(): TransitionEffect {
    if (this.startupReduced_) return TransitionEffect.IDENTITY
    return TransitionEffect.asymmetric(
      TransitionEffect.scale({ x: 1.85, y: 0.08 }).combine(TransitionEffect.translate({ y: 6 }))
        .combine(TransitionEffect.opacity(0)).animation({ duration: 175, curve: Curve.EaseOut }),
      TransitionEffect.scale({ x: 1.35, y: 0.08 }).combine(TransitionEffect.translate({ y: 4 }))
        .combine(TransitionEffect.opacity(0)).animation({ duration: 85, curve: Curve.EaseIn }))
  }

  /** 可触矩形与可见笔画分开。亮色壁纸上只为箭头笔画补对比，不在周围绘制面板。 */
  @Builder
  private DockHandle_() {
    if (this.dockCollapsed_ && !this.shoreWatch_ && !this.shoreOverview_) {
      Button({ type: ButtonType.Normal, stateEffect: false }) {
        Polyline({ width: 24, height: 14 }).points([[2, 11], [12, 3], [22, 11]])
          .fill(Color.Transparent).stroke(this.currentTab === 0 ? Color.White : this.theme.textPrimary)
          .strokeWidth(2.5).strokeLineCap(LineCapStyle.Round).strokeLineJoin(LineJoinStyle.Round)
          .shadow({ radius: 3, color: this.currentTab === 0 ? '#A0000000' : '#33000000', offsetY: 1 })
          .accessibilityLevel('no').hitTestBehavior(HitTestMode.None)
      }.width(56).height(44).padding(0).backgroundColor(Color.Transparent)
        .id('launcher-dock-expand').accessibilityText('展开底部导航栏')
        .margin({ bottom: Math.max(this.bottomSafeHeight, 6) })
        .transition(this.dockHandleEffect_())
        .onClick((): void => { this.dockBehavior_?.expand() })
    }
  }

  /** 拦住系统标签下一层的列表点击。收起时交还原区域，只有箭头本身能截获点击。 */
  @Builder
  private DockUnderlay_() {
    if (!this.dockCollapsed_ && !this.shoreWatch_ && deviceInfo.apiAvailable('6.1.0')) {
      Row().width(Math.min(248, this.fabViewportWidth - 24)).height(52).borderRadius(28)
        .backgroundColor(Color.Transparent).id('launcher-dock-underlay')
        .margin({ bottom: launcherDockMargin(this.bottomSafeHeight, this.phoneLandscape_()) })
        .accessibilityLevel('no').hitTestBehavior(HitTestMode.Block)
    }
  }

  /** 与业务控件共用同一层模糊和主题底色。开场只放行最底层的壁纸。 */
  @Builder
  private LauncherLayers_() {
    Stack({ alignContent: Alignment.Bottom }) {
      // 无背景时只保留主题底色，跳过 XComponent、资源解包和场景线程。
      if (!this.shorePlain_) {
        ShoreScene({
          input: this.shoreInput_, boat: this.shoreBoat_, light: this.shoreLight_, still: this.shoreStill_,
          watch: this.shoreWatch_, willow: this.shoreWillow_, baseOnly: this.shoreBaseOnly_,
          compact: shoreMode(this.fabViewportWidth, this.fabViewportHeight) === ShoreMode.Compact,
          blocked: this.currentTab !== 0 || this.showPrivacy || this.launcherStartupFailed_ || !this.startupRouteVisible_,
          opening: this.startupFinished_ ? ShoreOpening.Live :
            (this.startupRevealed_ ? ShoreOpening.Revealing : ShoreOpening.Covered),
          releaseNow: this.launchDispatching_ || this.desktopPreparing || this.isRunning || this.storeHasSession_,
          gameBusy: (): boolean => this.managementAccess_().gameBusy() ||
            (this.pendingDesktopSnapshot.length > 0 && DesktopLaunchSnapshot.pending(this.context, this.pendingDesktopSnapshot)),
          skinUrl: this.accountSkinUrl, slim: this.accountSlim_, accountReady: this.startupAccountReady_,
          onOpeningFrame: (ready: boolean): void => {
            if (this.startupAlive_ && !this.startupRevealed_) this.startupSceneReady_ = ready
          },
          onUnavailable: (value: boolean): void => { this.shoreUnavailable_ = value }
        }).opacity(this.currentTab === 0 ? 1 : 0)
      }
      this.LauncherContent_()
    }
    .width('100%').height('100%')
    .backgroundColor(this.theme.bgPrimary)
    .blur(this.landscapeSheetBlur_)
  }

  /** 只有业务控件随揭幕变为可见。壁纸的同一块 Texture 在不透明开屏下就能获取窗口和绘制。 */
  @Builder
  private LauncherContent_() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column() {
        // API23 uses adaptive floating material; LauncherTabsStyle supplies the API20–22 fallback.
        HdsTabs({
          barPosition: BarPosition.End,
          controller: this.tabController,
        }) {
          TabContent() {
            HomeTab({
              phone: this.deviceForm === DeviceForm.PHONE,
              watchScene: $shoreWatch_,
              sideFolded: $shoreFolded_,
              floatingDock: deviceInfo.apiAvailable('6.1.0'),
              overview: $shoreOverview_,
              input: this.shoreInput_,
              boat: this.shoreBoat_, plain: this.shorePlain_, automatic: this.shoreAutomatic_,
              light: this.shoreLight_, still: $shoreStill_, willow: $shoreWillow_,
              baseOnly: $shoreBaseOnly_, onSceneChoice: (choice: string): void => { this.configureShore_(choice) },
              unavailable: this.shoreUnavailable_,
              onOpenAppearance: (): void => {
                this.showAppearanceFirst_ = true
                this.showAccountListSheet = true
              },
              onOpenVersionDetail: (): void => {
                if (!this.mcVersion || !this.availableVersions.includes(this.mcVersion)) {
                  this.versionManagerInitialStep = 'list'
                } else {
                  this.versionManagerInitialStep = 'detail'
                  this.installedResourcesTargetVersion = this.mcVersion
                }
                this.showVersionManager = true
              },
              startupHandoffPending: !this.startupFinished_,
              onStartupAxeRect: (rect: StartupTargetRect): void => { this.onStartupTarget_(rect); },
              storeManager: DistributionPolicy.isStore(),
              canRunGame: this.canRunGame_,
              managerAction: this.storeManagerAction_,
              managerLabel: storeManagerActionLabel(this.storeManagerAction_),
              managerStatus: this.storeManagerStatus_,
              hasExistingGame: this.storeHasSession_,
              onManagerAction: (): void => { this.handleStoreManagerAction_() },
              onReturnGame: (): void => { this.returnExistingGame_() },
              theme: this.theme,
              topSafeHeight: this.topSafeHeight,
              bottomSafeHeight: this.bottomSafeHeight,
              isLandscape: this.isLandscape,
              showUpdateDot: this.updateDot,
              unreadBadge: formatBadge(this.unreadCount),
              onOpenMessages: (): void => { this.showMessages_ = true },
              recentActivities: this.recentActivities,
              mcVersion: this.mcVersion,
              mcDir: this.mcRoot(),
              mcXmx: this.mcXmx,
              selectedJdkVersion: this.selectedJdkVersion,
              effectiveJdkVersion: this.effectiveJdkVersion,
              availableVersions: this.availableVersions,
              jdkReady: this.jdkReady,
              jdkExtractProgress: this.jdkExtractProgress,
              isRunning: this.isRunning,
              mcDownloading: this.isMcDownloading_(),
              statusMsg: this.statusMsg,
              versionIsolation: this.versionIsolation || isIsolatedModpackInstance(this.mcRoot(), this.mcVersion),
              accountUsername: this.accountUsername,
              accountTypeLabel: this.accountTypeLabel,
              accountUuid: this.accountUuid,
              accountSkinUrl: this.accountSkinUrl,
              installedModsCount: this.installedModsCount,
              lastPlayedAt: this.lastPlayedAt,
              onLaunch: () => { this.launchMC() },
              onGoDownload: () => { this.jumpToDownloadSub(0) },
              onSelectVersion: (ver: string) => {
                return this.selectManagedVersion_(ver)
              },
              onDeleteVersion: (ver: string) => { this.deleteInstalledVersion(ver) },
              onOpenVersionManager: () => { this.versionManagerInitialStep = 'list'; this.showVersionManager = true },
              onOpenAccountList: () => { this.showAccountListSheet = true },
              onOpenInstalledMods: () => { this.openInstalledResourcesSheet(this.mcVersion, ResourceKind.MOD) },
              // 更新提醒也沿用原生页签控制器。
              onOpenSettings: () => {
                this.tabController.changeIndex(2)
                this.currentTab = 2
              },
            })
          }
          .tabBar(this.buildDockTabBar($r('sys.symbol.house_fill'), '首页'))

          TabContent() {
            Stack({ alignContent: Alignment.Bottom }) {
            DownloadTab({
              skillInteractive: (): boolean => this.versionActionBlock_() === '',
              mcVersionService: this.versionService_,
              theme: this.theme,
              hostVisible: this.currentTab === 1 && this.startupFinished_ && this.downloadHostVisible_,
              onBrowse: (): void => { this.dockBehavior_?.browsed(1) },
              onDockCovered: (covered: boolean): void => { this.downloadCovered_ = covered; this.syncDock_() },
              onDockDialog: (open: boolean): void => { this.dockBehavior_?.dialog(open) },
              topSafeHeight: this.topSafeHeight,
              isLandscape: this.isLandscape,
              bottomSafeHeight: this.bottomSafeHeight,
              // 受控二级 Tab 导航命令：sheet「安装」等入口据此定位到模组/资源包/光影/版本子页
              navCommand: this.dlNavCommand,
              jdkVersions: this.jdkVersions,
              // 下载页直接展示当前通道、目录检查结果和重试入口；目录失败也有明确的恢复动作。
              jdkChannel: this.jdkChannel,
              jdkChecking: this.jdkChecking,
              jdkCatalogStatus: this.jdkCatalogStatus,
              readRuntimeCatalog: (): RuntimeSlotInventory => {
                const prefs=this.getPrefManager_();
                const channel=prefs.strictLauncherField('jdkChannel') as string;
                const source=prefs.strictLauncherField('jdkSource') as string;
                const web=prefs.strictLauncherField('jdkWebEnabled') as boolean;
                const repo=RuntimeCatalogRepository.instance(this.context);
                return {catalog:repo.observation(channel,source,web),slots:this.getJdkManager_().listVersions()};
              },
              onRefreshJdkCatalog: (): Promise<RuntimeRefreshResult | undefined> => this.checkRuntimeUpdates_(true),
              jdkDownloadMsg: '',         // v6.5：JDK 进度全部在 DownloadTasksSheet 里展示
              jdkDownloadPercent: 0,
              // P1-MODS Phase 1.7：模组浏览页的上下文（.minecraft 根目录 + 当前版本 + 隔离开关）
              mcDir: this.mcRoot(),
              taskRevision: this.tasksRev,
              currentMcVersion: this.mcVersion,
              versionIsolation: this.versionIsolation,
              onSelectGameVersion: (ver: string, category: string) => {
                // 只消费仍属于下载页的点击，防止悬浮标签切页时旧列表的迟到事件打开配置。
                if (this.currentTab === 1 && this.downloadHostVisible_) this.showCatalogVersion_(ver,category)
              },
              readSlotIdentity: (version: string): string => this.getJdkManager_().installedSlotIdentity(version),
              onJdkDelete: (version: string, identity: string) => {
                // writer/use 租约或文件系统错误都可能拒绝删除；反馈必须与实际结果一致。
                const deleted = this.getJdkManager_().deleteVersion(version, identity)
                // 删除是轻操作，只保存真实结果摘要，不为一次同步删除打开完整日志目录。
                getTaskActivityOwner().recordSummary(ActivityCategory.JDK, '删除 JDK ' + version,
                  deleted ? ActivityStatus.SUCCESS : ActivityStatus.FAILED, deleted ? '已删除' : '删除被租约或文件系统拒绝')
                this.updateJdkReadyState()
                this.jdkExtractProgress = deleted ? 'JDK ' + version + ' 已删除'
                  : 'JDK ' + version + ' 删除失败，请关闭游戏或相关安装任务后重试'
                if (!deleted) this.showToast_(this.jdkExtractProgress)
                return deleted
              },
              onJdkDownload: (version: string): SkillFields => this.enqueueManagedJdk_(version, false),
              onJdkUpdate: (version: string): SkillFields => this.enqueueManagedJdk_(version, true),
              onJdkImport: (): Promise<SkillFields> => this.importLocalJdk_(),
              jdkImporting: this.jdkImporting,
              // B-1 修复（2026-05-26）：按版本查 registry —— 不再用全局锁阻断其他版本
              // 同版本重复点会被 registry 用 id='jdk:'+version 拒绝，不需要 UI 防抖
              isJdkDownloading: (version: string): boolean => {
                let a = this.registry.getAdapter('jdk:' + version)
                return a !== null && !isTerminalState(a.view.state)
              },
              onModStatusMessage: (msg: string) => {
                this.statusMsg = msg
              },
              onOpenDownloadTask: (id: string): void => {
                this.downloadTaskFocusId = id; this.showTasksSheet = true
              },
              // P0 修复 #4：传给 ModBrowsePage 用于版本存在性校验
              availableVersions: this.availableVersions,
              // P1-MODS：把用户偏好真正接通到 ModrinthRepository / CurseForgeRepository
              modSource: this.modSource,
              cacheRemoteMeta: this.cacheRemoteMeta,
              // v6.5: ModBrowsePage 改为直接 registry.enqueue，Index 不再中转模组下载状态。
            })
            this.DockUnderlay_()
            }.width('100%').height('100%').backgroundColor(this.theme.bgPrimary)
          }
          .tabBar(this.buildDockTabBar($r('sys.symbol.arrow_down_to_line'), '下载'))

          TabContent() {
            Stack({ alignContent: Alignment.Bottom }) {
            SettingsTab({
              skillInteractive: (): boolean => this.versionActionBlock_() === '',
              canRunGame: this.canRunGame_,
              mcDir: this.mcRoot(),
              mcVersion: this.mcVersion,
              theme: this.theme,
              topSafeHeight: this.topSafeHeight,
              bottomSafeHeight: this.bottomSafeHeight,
              mcXmx: this.mcXmx,
              xmxMax: this.xmxSliderMax,
              virtualMemoryMode: this.virtualMemoryMode,
              themeMode: this.themeMode,
              themeSelection: this.confirmedThemeSelection,
              themeSaving: this.themeSaving_,
              sceneBoat: this.shoreBoat_, scenePlain: this.shorePlain_, sceneLight: this.shoreLight_,
              sceneAutomatic: this.shoreAutomatic_, sceneSaving: this.shoreSaving_,
              onSceneChoice: (choice: string): Promise<SkillFields> => this.configureShore_(choice),
              deviceForm: this.deviceForm,
              phoneSheetHeightPercent: this.phoneSheetHeightPercent_,
              immersiveLight: this.immersiveLight,
              immersiveLightSaving: this.immersiveLightSaving,
              immersiveLightHasPresets: immersiveLightCapabilities().floatingSupported,
              immersiveLightStatus: immersiveLightStatus(this.immersiveLight),
              immersiveLightSaveError: this.immersiveLightSaveError,
              visible: this.currentTab === 2,
              // 沿用下载页的窗口方向与原生底栏，设置分栏宽度不参与方向判定。
              isLandscape: this.isLandscape,
              onBrowse: (): void => { this.dockBehavior_?.browsed(2) },
              onDockCovered: (covered: boolean): void => { this.settingsCovered_ = covered; this.syncDock_() },
              onDockDialog: (open: boolean): void => { this.dockBehavior_?.dialog(open) },
              openMemoryRequested: $openMemoryRequested,
              onSectionBackReady: (handler: (() => boolean) | undefined): void => { this.settingsSectionBack_ = handler },
              onImmersiveLightChange: (next: ImmersiveLightPreferences): Promise<boolean> => this.changeImmersiveLight_(next),
              selectedJdkVersion: this.selectedJdkVersion,
              versionIsolation: this.versionIsolation,
              useNewWindow: this.useNewWindow,
              tabletIndependentGameProcess: this.tabletIndependentGameProcess,
              tabletProcessActive: ProductInputProfile.selection().isolatedGameProcess,
              tabletProcessSaving: this.tabletProcessSaving,
              tabletProcessMessage: this.tabletProcessMessage,
              onTabletProcessChange: (enabled: boolean): Promise<boolean> => this.changeTabletProcess_(enabled),
              gameKeepScreenOn: this.gameKeepScreenOn,
              gameKeepScreenOnSaving: this.gameKeepScreenOnSaving,
              onGameKeepScreenOnChange: (enabled: boolean): Promise<boolean> => this.changeGameKeepScreenOn_(enabled),
              storageLocation: this.storageLocation,
              externalAvailable: GameStorage.isExternalSupported(),
              externalPathHint: GameStorage.externalMcDir(),
              onStorageLocationChange: (loc: string, migrate?: boolean, report?: (outcome: string) => void): void => {
                this.handleStorageLocationChange(loc, migrate, report)
              },
              onXmxChange: (value: number): Promise<boolean> => {
                return this.saveLauncherChange_({'mcXmx':value}, (): void => {
                  this.mcXmx = this.getPrefManager_().mcXmx;
                });
              },
              onVirtualMemoryModeChange: (isOn: boolean): Promise<boolean> => {
                return this.saveLauncherChange_({'virtualMemoryMode':isOn}, (): void => {
                  this.virtualMemoryMode = this.getPrefManager_().virtualMemoryMode;
                });
              },
              onThemePreview: (selection: ThemeSelection | undefined): void => { this.previewTheme_(selection); },
              onThemeSave: async (selection: ThemeSelection): Promise<void> => { await this.saveThemeSelection_(selection); },
              onPhoneSheetHeightSave: async (percent: number): Promise<void> => { await this.savePhoneSheetHeight_(percent); },
              onVersionIsolationChange: (isOn: boolean): Promise<boolean> => this.changeManagedIsolation_(isOn),
              onNewWindowChange: (isOn: boolean): Promise<boolean> => {
                return this.saveLauncherChange_({'useNewWindow':isOn}, (): void => {
                  this.useNewWindow = this.getPrefManager_().useNewWindow;
                });
              },
              onOpenLog: () => {
                this.showLogDialog = true
                this.refreshLauncherLog()
              },
              onExportLog: () => { this.exportLogToClipboard() },
              onCopySkillDiagnostic: (): Promise<boolean> => this.exportLogToClipboard(),
              onReadDiagnosticSummary: (): string => sanitizeLogForExport(
                DiagnosticBundle.buildEnvHeader({appVersion:this.appVersionLabel()}), LogExportTarget.CLIPBOARD),
              onOpenGameLog: (): Promise<boolean> => this.openLatestGameLog_(),
              modSource: this.modSource,
              cacheRemoteMeta: this.cacheRemoteMeta,
              modConcurrentDownloads: this.modConcurrentDownloads,
              onModSourceChange: (value: string): Promise<boolean> => {
                return this.saveLauncherChange_({'modSource':value}, (): void => {
                  this.modSource = this.getPrefManager_().modSource;
                });
              },
              accelDownload: this.accelDownload,
              accelStatus: this.accelStatus,
              readCommittedSettings: (item: string): SkillFields => readConfirmedSetting(this.getPrefManager_(),item),
              onReadRelayStatus: (): SkillFields => {
                const status: RelayStatus = getRelayClient().status();
                return {'sessionReady':status.sessionReady,'usable':status.usable,'tripped':status.tripped,'connecting':status.connecting,
                  'hasNativeCounters':status.native !== null,'fallbacks':status.native?.fallbacks ?? 0};
              },
              onAccelDownloadChange: (isOn: boolean): Promise<boolean> => {
                return this.saveLauncherChange_({'accelDownload':DistributionPolicy.allowPublisherServices() && isOn}, (): void => {
                  this.accelDownload = this.getPrefManager_().accelDownload;
                  if (this.accelDownload) this.initRelay_(); else this.disableRelay_();
                });
              },
              onCacheRemoteMetaChange: (isOn: boolean): Promise<boolean> => {
                return this.saveLauncherChange_({'cacheRemoteMeta':isOn}, (): void => {
                  this.cacheRemoteMeta = this.getPrefManager_().cacheRemoteMeta;
                });
              },
              onModConcurrentDownloadsChange: (value: number) => {
                this.modConcurrentDownloads = value
                this.getPrefManager_().modConcurrentDownloads = value
              },
              jdkSource: this.jdkSource,
              jdkVersions: this.jdkVersions,
              jdkChannel: this.jdkChannel,
              jdkWebEnabled: this.jdkWebEnabled,
              jdkAutoCheck: this.jdkAutoCheck,
              jdkChecking: this.jdkChecking,
              jdkHasUpdate: this.jdkHasUpdate,
              jdkCatalogStatus: this.jdkCatalogStatus,
              onCheckJdkUpdate: (): void => { this.checkRuntimeUpdates_(true); },
              onJdkChannelChange: (channel: string): Promise<boolean> => {
                return this.saveLauncherChange_({'jdkChannel':channel,'jdkLastCheck':0}, (): void => {
                  this.jdkChannel=this.getPrefManager_().jdkChannel;
                  this.configureConfirmedJdkSource_();
                });
              },
              onJdkAutoCheckChange: (enabled: boolean): Promise<boolean> => {
                return this.saveLauncherChange_({'jdkAutoCheck':enabled}, (): void => {
                  this.jdkAutoCheck=this.getPrefManager_().jdkAutoCheck;
                  if (this.jdkAutoCheck) { this.runtimeAutoCheckStarted_=false; this.initRuntimeUpdateCheck_(); }
                });
              },
              onJdkWebChange: (enabled: boolean): Promise<boolean> => {
                return this.saveLauncherChange_({'jdkWebEnabled':enabled}, (): void => {
                  const pref=this.getPrefManager_();
                  this.jdkWebEnabled=pref.jdkWebEnabled; this.jdkSource=pref.jdkSource;
                  setJdkWebEnabled(this.jdkWebEnabled); setJdkDownloadSource(this.jdkSource);
                  this.configureConfirmedJdkSource_();
                });
              },
              onJdkSourceChange: (value: string): Promise<boolean> => {
                return this.saveLauncherChange_({'jdkSource':value}, (): void => {
                  this.jdkSource=this.getPrefManager_().jdkSource; setJdkDownloadSource(this.jdkSource);
                  this.configureConfirmedJdkSource_();
                });
              },
              mcSource: this.mcSource,
              onMcSourceChange: (value: string): Promise<boolean> => {
                return this.saveLauncherChange_({'mcSource':value}, (): void => {
                  this.mcSource=this.getPrefManager_().mcSource; setMcSourcePreference(this.mcSource);
                });
              },
              onJdkVersionChange: (version: string): Promise<boolean> => {
                return this.saveLauncherChange_({'jdkVersion':version}, (): void => {
                  this.selectedJdkVersion=this.getPrefManager_().jdkVersion; this.updateJdkReadyState();
                });
              },
              customJvmArgs: this.customJvmArgs,
              onCustomJvmArgsChange: async (args: string): Promise<void> => {
                // 编辑器只在此 Promise 成功后收起；失败继续向原调用方传播，不发布在途缓存。
                const preferences: PreferenceManager = this.getPrefManager_()
                await preferences.saveCustomJvmArgs(args)
                this.customJvmArgs = preferences.customJvmArgs
              },
              gameLanguage: this.gameLanguage,
              onGameLanguageChange: (code: string): Promise<boolean> => {
                return this.saveLauncherChange_({'gameLanguage':code}, (): void => {
                  this.gameLanguage=this.getPrefManager_().gameLanguage;
                });
              },
              ohosFrameRateCap: this.ohosFrameRateCap,
              onOhosFrameRateCapChange: (fpsCap: number): Promise<boolean> => {
                return this.saveLauncherChange_({'ohosFrameRateCap':fpsCap}, (): void => {
                  this.ohosFrameRateCap=this.getPrefManager_().ohosFrameRateCap;
                  try { testNapi.setOhosFrameRateCap(this.ohosFrameRateCap); }
                  catch (error) { AppLogger.warn(TAG,'本次调度请求不可用',error,LOG_DOMAIN_LAUNCH); }
                });
              },
              ohosFixedRefreshRate: this.ohosFixedRefreshRate,
              // 游戏窗口在下次启动时读取单独的档位，设置页只负责保存显式选择。
              onOhosFixedRefreshRateChange: (rate: number): Promise<boolean> => {
                return this.saveLauncherChange_({'ohosFixedRefreshRate':rate}, (): void => {
                  this.ohosFixedRefreshRate=this.getPrefManager_().ohosFixedRefreshRate;
                });
              },
              onCheckUpdate: () => { this.checkForUpdate() },
              hasUpdate: this.updateDot,
            })
            this.DockUnderlay_()
            }.width('100%').height('100%').backgroundColor(this.theme.bgPrimary)
          }
          .tabBar(this.buildDockTabBar($r('sys.symbol.gearshape_fill'), '设置'))
        }
        .width('100%')
        .layoutWeight(1)
        .barOverlap(true)
        .vertical(false)
        // 档位和主题状态直接作为修饰器输入；不重建 Tabs，保留页签、滚动与 Sheet 状态。
        .attributeModifier(new LauncherTabsStyle(this.bottomSafeHeight,
          effectiveBottomLightMode(this.immersiveLight), this.theme.bgCard, this.shoreWatch_, this.phoneLandscape_(),
          this.currentTab === 0, this.homeSideLayout_()?.navWidth ?? 0))
        .barHeight(this.shoreWatch_ ? 0 : 52)
        .onChange((index: number) => { this.currentTab = index })
        .scrollable(!this.shoreWatch_ && !this.shoreOverview_)
        .animationDuration(300)
        .onAnimationStart((_index: number, targetIndex: number) => {
          this.currentTab = targetIndex
        })
      }
      .width('100%')
      .height('100%')

      this.DockHandle_()

      // v5.1: 浮动下载进度圆 (FAB)
      // P0 修复 #1：FAB 同时服务 MC 整版下载和模组下载，优先 MC。
      // Phase R-4：activeTaskCount 提供多任务 badge（>1 时显示）。
      DownloadFab({
        active: !this.shoreWatch_ && this.isFabActive(),
        phase: this.computeFabPhase(),
        progress: this.computeFabProgress(),
        activeTaskCount: this.computeFabTaskCount(),
        theme: this.theme,
        fabOffsetX: $fabOffsetX,
        fabOffsetY: $fabOffsetY,
        viewportWidth: this.fabViewportWidth,
        viewportHeight: this.fabViewportHeight,
        rightReserved: this.homePanelReserve_(),
        bottomSafeHeight: this.bottomSafeHeight,
        onTap: () => { this.handleFabTap() }
      })

      // v6.5: 统一任务 Sheet 锚点（取代双 Sheet）
      Column().width(0).height(0)
        .bindSheet($$this.showTasksSheet,
          launcherSheetBody({ motion: this.tasksSheetMotion_, surface: this.theme.bgPrimary,
            content: (): void => { this.DownloadTasksSheetBuilder() } }),
          trackLauncherSheet(this.tasksSheetMotion_, this.adaptiveSheetOptions(this.theme.bgPrimary)))

      // 不可见锚点：承载 VersionConfig Sheet（避免多个 bindSheet 绑定同一组件冲突）
      Column().width(0).height(0)
        .bindSheet($$this.showVersionConfig,
          launcherSheetBody({ motion: this.versionConfigMotion_, surface: this.theme.bgCard,
            content: (): void => { this.VersionConfigBuilder() } }),
          trackLauncherSheet(this.versionConfigMotion_, this.adaptiveSheetOptions(this.theme.bgCard)))

      // 不可见锚点：承载 VersionManager Sheet
      Column().width(0).height(0)
        .bindSheet($$this.showVersionManager,
          launcherSheetBody({ motion: this.versionManagerMotion_, surface: this.theme.bgCard,
            content: (): void => { this.VersionManagerBuilder() } }),
          trackLauncherSheet(this.versionManagerMotion_, this.versionManagerSheetOptions_()))

      // 和账号、版本共用同一层半模态。消息列表保留原标读、确认与目标跳转。
      Column().width(0).height(0)
        .bindSheet($$this.showMessages_,
          launcherSheetBody({ motion: this.messagesMotion_, surface: this.theme.bgPrimary,
            content: (): void => { this.MessagesPanel_() } }),
          trackLauncherSheet(this.messagesMotion_, this.adaptiveSheetOptions(this.theme.bgPrimary)))

      // M2 Phase B：账户管理 Sheet 锚点
      // 走 detailSheetHeight (80%) —— 跟其他详情类 sheet 一致。账户管理虽然有 Hero 卡，
      // 但 Hero + 2~3 行其他账户的总高度 (~400vp) 在 80% 安全区下还有空间，不需要加高。
      // 加高的策略 (largeSheetHeight 92%) 仅留给嵌套的 AddAccountSheet —— 它含 Microsoft
      // WebView，需要更多垂直空间。
      Column().width(0).height(0)
        .bindSheet($$this.showAccountListSheet,
          launcherSheetBody({ motion: this.accountListSheetMotion_, surface: this.theme.bgSecondary,
            content: (): void => { this.AccountListSheetBuilder() } }),
          trackLauncherSheet(this.accountListSheetMotion_, this.adaptiveSheetOptions(this.theme.bgSecondary)))

      // 恢复链按已持久化的会话主键打开诊断弹窗，动画完成后才确认呈现。
      Column().width(0).height(0)
        .bindSheet($$this.showMcErrorSheet,
          launcherSheetBody({ motion: this.mcErrorSheetMotion_, surface: this.theme.bgPrimary,
            content: (): void => { this.McErrorSheetBuilder() } }),
          trackLauncherSheet(this.mcErrorSheetMotion_, this.recoverySheetOptions_()))

      // 网络诊断 Sheet 锚点（横幅点击 / 各下载错误处「网络检测」触发）
      Column().width(0).height(0)
        .bindSheet($$this.showNetDiagSheet,
          launcherSheetBody({ motion: this.netDiagSheetMotion_, surface: this.theme.bgSecondary,
            content: (): void => { this.NetworkDiagnosticsSheetBuilder() } }),
          trackLauncherSheet(this.netDiagSheetMotion_, this.adaptiveSheetOptions(this.theme.bgSecondary)))

      // 顶部「网络异常」横幅（可点，浮于内容上方；容器 hitTest 透明不挡下方交互）
      Column() {
        if (this.netBannerVisible) {
          Row({ space: 8 }) {
            AppIcon({ name: AppIconName.Warning, iconSize: 16, color: this.theme.warningText })
            Text(this.netBannerText)
              .fontSize(13).fontColor(this.theme.textPrimary).layoutWeight(1)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            AppIcon({ name: AppIconName.ChevronRight, iconSize: 14, color: this.theme.textHint })
          }
          .width('100%').padding({ left: 14, right: 12, top: 9, bottom: 9 })
          .backgroundColor(this.theme.warningBg)
          .borderRadius(10)
          .onClick(() => { this.showNetDiagSheet = true })
        }
      }
      .width('100%').height('100%')
      .justifyContent(FlexAlign.Start)
      .padding({ left: 12, right: 12, top: this.topSafeHeight + 6 })
      .hitTestBehavior(HitTestMode.Transparent)

      // 启动前硬校验 Sheet 锚点：launchMC 点击后翻 showPreLaunchSheet=true，
      // 三项校验全过 → onProceed → doLaunchAfterChecks 真正创建 JVM。
      Column().width(0).height(0)
        .bindSheet($$this.showPreLaunchSheet,
          launcherSheetBody({ motion: this.preLaunchSheetMotion_, surface: this.theme.bgSecondary,
            content: (): void => { this.PreLaunchCheckSheetBuilder() } }),
          trackLauncherSheet(this.preLaunchSheetMotion_, this.adaptiveSheetOptions(this.theme.bgSecondary)))

      // 轻提示不占用消息中心已有的诊断提示队列，隐藏后不拦截触摸。
      if(this.remoteBanner_!==null&&this.currentTab===0&&!this.toastVisible){
        Column(){
          AnnouncementBanner({item:this.remoteBanner_,theme:this.theme,en:this.announcements_.english(),
            onDetail:():void=>{this.openRemote_(this.remoteBanner_,null,false);},
            onHide:():void=>{this.remoteBanner_=null;}})
            .onAppear(():void=>{
              try{if(this.remoteBanner_&&!this.announcements_.visible(this.remoteBanner_))this.remoteBanner_=null;}
              catch(_){this.remoteBanner_=null;}
            })
        }.width('100%').height('100%').padding({top:this.topSafeHeight+10}).justifyContent(FlexAlign.Start)
          .hitTestBehavior(HitTestMode.Transparent).zIndex(996)
      }

      // 灵动弹窗（M5.6）：挂在最外层 Stack 顶部、zIndex 高于 Sheet，
      // 这样不管用户在哪个 tab / 有没有开着 Sheet 都能看到。
      if (this.toastVisible) {
        Column() {
          DynamicToast({
            visible: this.toastVisible,
            title: this.toastTitle,
            body: this.toastBody,
            theme: this.theme,
            topSafeHeight: this.topSafeHeight,
            onTap: () => { this.onToastTap_() },
            onDismiss: () => { this.toastVisible = false },
          })
        }
        .width('100%').height('100%')
        .justifyContent(FlexAlign.Start)
        .hitTestBehavior(HitTestMode.Transparent)
        .zIndex(999)
      }

    }
    .width('100%')
    .height('100%')
    // 仅观察触点边沿，不注册与列表或横向翻页竞争的手势，也不消费键盘事件。
    .onTouch((event: TouchEvent): void => { this.dockBehavior_?.touch(event) })
    .onKeyEvent((): boolean => { this.dockBehavior_?.key(); return false })
    .onSizeChange((_oldValue: SizeOptions, newValue: SizeOptions) => {
      if (typeof newValue.width === 'number' &&
          typeof newValue.height === 'number') {
        this.queueRootViewportUpdate_(newValue.width, newValue.height)
      }
    })
    .bindSheet($$this.showLogDialog,
      launcherSheetBody({ motion: this.logDialogMotion_, surface: this.theme.bgCard,
        content: (): void => { this.LogDialogBuilder() } }),
      trackLauncherSheet(this.logDialogMotion_, this.adaptiveSheetOptions(this.theme.bgCard)))
    .visibility(this.startupRevealed_ ? Visibility.Visible : Visibility.Hidden)
    .enabled(this.startupFinished_)
    .accessibilityLevel(this.startupFinished_ ? 'auto' : 'no-hide-descendants')
  }

  // ==================== P0 修复 #1：FAB 决策 + 模组下载状态处理 ====================

  // ==================== v6.5 FAB 数据 ====================
  //
  // FAB 不再区分 mc/mod owner —— 整个 sheet 统一了。FAB 仅从 registry 取聚合数据。
  // tasksRev 是 listener 触发的 ticker，让 FAB 重算（@State 引发 build）。

  /**
   * FAB 是否应当显示。
   *
   * 规则（v6.5.1，2026-05-22 修复）：仅在还有非终态任务时展示。
   *   - 活跃中（PREPARING/DOWNLOADING/VERIFYING/EXTRACTING/INSTALLING）→ 显示
   *   - 等待（WAITING）→ 显示
   *   - 暂停（PAUSED）→ 显示（用户可继续）
   *   - 全部终态（DONE/ERROR/ABORTED）→ 隐藏（用户不再需要"还在下载"提示）
   *
   * 之前用 `totalCount() > 0` 把已完成任务也算 active，FAB 永驻屏幕，
   * 用户反馈"任务结束后这个圆环还显示在页面上"。
   */
  private isFabActive(): boolean {
    // 读 tasksRev 让 ArkUI 跟踪依赖（registry 变动时 listener 会 +1 该字段→ 重算 build）
    if (this.tasksRev < 0) return false
    return this.registry.activeCount() > 0
        || this.registry.waitingCount() > 0
  }

  /**
   * FAB 显示用 phase：把 unifiedState 映射回 DownloadPhase（FAB 内部还在用这个枚举选色）。
   *   - 所有任务都 DONE → DONE
   *   - 任意 ERROR/ABORTED → ERROR
   *   - 任意 PAUSED → PAUSED
   *   - 活跃中 → 用 ASSETS 当下载中的代表
   */
  private computeFabPhase(): string {
    if (this.tasksRev < 0) return DownloadPhase.PREPARE  // 依赖跟踪
    let allDone = true
    let anyError = false
    let anyPaused = false
    let anyActive = false
    let total = 0
    for (let v of this.registry.listAll()) {
      total++
      if (v.state === UnifiedTaskState.ERROR || v.state === UnifiedTaskState.ABORTED) anyError = true
      else if (v.state === UnifiedTaskState.PAUSED) anyPaused = true
      else if (isActiveState(v.state)) { anyActive = true; allDone = false }
      else if (v.state !== UnifiedTaskState.DONE) { allDone = false }
    }
    if (total === 0) return DownloadPhase.PREPARE
    if (anyActive) return DownloadPhase.ASSETS
    if (anyError) return DownloadPhase.ERROR
    if (anyPaused) return DownloadPhase.PAUSED
    if (allDone) return DownloadPhase.DONE
    return DownloadPhase.ASSETS
  }

  /** FAB 进度：registry 聚合（字节加权平均，全活跃任务） */
  private computeFabProgress(): number {
    if (this.tasksRev < 0) return 0  // 依赖跟踪
    return this.registry.aggregateProgress()
  }

  /** FAB badge：活跃 + 等待任务数（终态不计） */
  private computeFabTaskCount(): number {
    if (this.tasksRev < 0) return 0  // 依赖跟踪
    return this.registry.activeCount() + this.registry.waitingCount()
  }

  private handleFabTap(): void {
    this.showTasksSheet = true
  }

  // ==================== Sheet 弹窗 Builders ====================

  /** 页面按钮和明确的回首页动作都释放同一任务面板与详情索引。 */
  private closeDownloadTasks_(): void {
    this.showTasksSheet = false;
    this.downloadTaskFocusId = '';
  }

  @Builder
  DownloadTasksSheetBuilder() {
    DownloadTasksSheet({
      initialTaskId: this.downloadTaskFocusId,
      filesDir: this.context.filesDir,
      modSource: this.modSource,
      cacheRemoteMeta: this.cacheRemoteMeta,
      theme: this.theme,
      bottomSafeHeight: this.bottomSafeHeight,
      topSafeHeight: this.topSafeHeight,
      onClose: () => { this.closeDownloadTasks_() },
    })
  }

  @Builder
  NetworkDiagnosticsSheetBuilder() {
    NetworkDiagnosticsSheet({
      theme: this.theme,
      bottomSafeHeight: this.bottomSafeHeight,
      onClose: () => { this.showNetDiagSheet = false },
    })
  }

  @Builder
  private MessagesPanel_() {
    MessageCenterContent({
      panel: true, hostVisible: this.showMessages_ && this.downloadHostVisible_,
      onClose: (): void => { this.showMessages_ = false },
      onLoginRequested: (): void => {
        this.showMessages_ = false
        setTimeout((): void => { this.consumeLoginNotice_() }, 0)
      }
    })
  }

  // M2 Phase B：账户管理 Sheet builder
  @Builder
  AccountListSheetBuilder() {
    AccountListSheet({
      theme: this.theme,
      bottomSafeHeight: this.bottomSafeHeight,
      topSafeHeight: this.topSafeHeight,
      deviceForm: this.deviceForm,
      appBreakpoint: this.appBreakpoint,
      openAppearanceFirst: this.showAppearanceFirst_,
      openLoginFirst: this.openLoginFirst_,
      onLoginConsumed: (): void => { this.openLoginFirst_ = false },
      onAppearanceConsumed: (): void => { this.showAppearanceFirst_ = false },
      onClose: (): void => { this.openLoginFirst_ = false; this.showAppearanceFirst_ = false; this.showAccountListSheet = false },
      onAccountsChanged: () => { this.refreshCurrentAccount() },
    })
  }

  // 启动前硬校验 Sheet builder（JIT / 运行时环境 / 版本文件完整性）
  @Builder
  PreLaunchCheckSheetBuilder() {
    PreLaunchCheckSheet({
      theme: this.theme,
      bottomSafeHeight: this.bottomSafeHeight,
      filesDir: this.context.filesDir,
      mcDir: this.mcRoot(),
      gameDir: this.preLaunchGameDir,
      version: this.mcVersion,
      jdkVersion: this.preLaunchJdkVersion,
      jdkRange: this.preLaunchJdkRange,
      xmxMb: this.preLaunchXmx,
      checkJdkInstalled: (v: string): boolean => this.getJdkManager_().isInstalled(v),
      observer: this.launchObservation_,
      onProceed: (attempt?: LaunchAttemptObserver): void => { this.doLaunchAfterChecks(attempt) },
      onDismissed: (attempt?: LaunchAttemptObserver): void => {
        if (attempt!==undefined && attempt===this.launchObservation_ && !this.launchDispatching_) {
          attempt.stop('blocked','precheck-dismissed'); this.launchObservation_=undefined
        }
      },
      onFix: (key: string) => { this.handlePreLaunchFix(key) },
      onStartRepair: (version: string, root: string): VersionRepairRequest | null => {
        if (!version || version !== this.mcVersion || root !== this.mcRoot()) return null
        return this.enqueueVersionRepair_(version, root)
      },
      onStartJdkDownload: (jdkVersion: string) => { this.startInlineJdkDownload(jdkVersion) },
      onClose: () => { this.showPreLaunchSheet = false },
      // "改用自动 JDK"：把当前版本的单版本 JDK 覆盖改为自动，重新路由出兼容 JDK，返回新版本号。
      switchJdkToAuto: async (): Promise<string> => {
        // 只有同一目标上的明确用户选择才可更新当前意图的计划，之后面板重新执行真实校验。
        const current=this.launchObservation_
        if (current!==undefined && !this.launchStillCurrent_(current)) return ''
        const jdk=await this.switchCurrentVersionJdkToAuto()
        if (this.launchObservation_!==current) return ''
        if (current!==undefined && jdk.length>0) this.launchScope_=this.launchScopeKey_()
        return jdk
      },
    })
  }

  /** 堆内存有多种来源；仅在原游戏目录读取该实例当前的配置，不把当前值当作上次启动的实测值。 */
  private configureMcErrorMemory_(diagnosis: McDiagnosis, version: string, recordedRoot: string): void {
    if (diagnosis.primaryActionKey !== 'open_memory_settings' || !version || !recordedRoot || recordedRoot !== this.mcRoot()) return
    try {
      const preferences = this.getPrefManager_()
      const override = preferences.getVersionOverride(version)
      const jvmArgs = preferences.resolveLaunch(version).customJvmArgs
      const heaps = splitJvmArguments(jvmArgs).filter((arg: string): boolean => /^-Xmx[0-9]+[kKmMgGtT]?$/.test(arg))
      if (heaps.length === 0 && override.xmx <= 0) return
      diagnosis.description += heaps.length > 0
        ? ' 当前合并后的 JVM 参数包含 ' + heaps[heaps.length - 1] + '，优先于内存滑杆。可在本实例的 JVM 参数中调整堆上限。'
        : ' 当前实例单独指定了 ' + override.xmx + ' MB 堆内存，优先于全局设置。可在本实例的 JVM 参数中用 -Xmx 调整堆上限。'
      diagnosis.primaryActionKey = 'open_version_jvm'
      diagnosis.primaryActionLabel = '查看实例 JVM 设置'
    } catch (error) {
      AppLogger.warn(TAG, '读取实例堆内存配置失败，保留本次退出诊断', error as Error, LOG_DOMAIN_LAUNCH)
    }
  }

  /** 会话的处理按钮只打开相应管理入口；版本文件的校验、修改仍由用户在目标页发起。 */
  private handleMcErrorAction_(key: string): boolean {
    if (!this.showMcErrorSheet || key !== this.mcErrorDiagnosis.primaryActionKey) return false
    if ((key === 'open_jdk_manager' || key === 'open_memory_settings' || key === 'open_version_jvm') && !GameRunAdmission.isAllowed()) {
      this.safeToast_('当前模式下无法使用游戏运行设置')
      return false
    }
    if (key === 'open_jdk_manager' || key === 'open_memory_settings') {
      if (key === 'open_memory_settings') {
        try { this.tabController.changeIndex(2) } catch (_) { return false }
        this.currentTab = 2
        this.openMemoryRequested = true
      } else if (!this.jumpToDownloadSub(5)) return false
    } else if (key === 'open_mod_list' || key === 'redownload' || key === 'open_version_jvm') {
      // 即使新存储位置有同名实例，也不能把旧崩溃的处理动作交给它。
      const incomplete = key === 'redownload' && this.orphanVersionDirs.includes(this.mcErrorVersion)
      if (!this.mcErrorRoot_ || this.mcErrorRoot_ !== this.mcRoot() || this.versionScanPending_
        || (!this.availableVersions.includes(this.mcErrorVersion) && !incomplete)) {
        this.safeToast_('当前游戏目录中无法确认这次出错的实例，可继续查看本次日志')
        return false
      }
      if (key === 'open_mod_list') this.openInstalledResourcesSheet(this.mcErrorVersion, ResourceKind.MOD)
      else {
        // 残缺实例的“修复”在版本列表对应行，完整实例的校验和补全在它自己的详情。
        this.versionManagerInitialStep = key === 'open_version_jvm' ? 'jvm' : incomplete ? 'list' : 'detail'
        this.installedResourcesTargetVersion = this.mcErrorVersion
        this.showVersionManager = true
      }
    } else return false
    this.showMcErrorSheet = false
    return true
  }

  /** 错误原因、原文预览及各入口只引用这次弹窗对应的会话。 */
  @Builder
  McErrorSheetBuilder() {
    McErrorSheet({
      theme: this.theme,
      bottomSafeHeight: this.bottomSafeHeight,
      sessionKey: this.mcErrorSessionKey,
      diagnosis: this.mcErrorDiagnosis,
      version: this.mcErrorVersion,
      logTail: this.mcErrorLogTail,
      onAction: (key: string): boolean => this.handleMcErrorAction_(key),
      onClose: () => { this.showMcErrorSheet = false },
    })
  }

  /**
   * 从本地压缩包导入 JDK（离线 / 用户自带）。
   *
   * 两步：先让用户选**装到哪个槽位**，再选文件。顺序刻意是这个 ——
   * 反过来（先选文件再问槽位）会让用户在文件选择器里挑完半天才被问一个他没准备好的问题。
   *
   * ⚠️ 槽位必须让用户选，不能从 zip 里猜：包里的目录名/release 文件都是可以任意改的，
   * 猜错就等于把用户的 JDK 21 装进 25 的槽位，而 JDK↔MC 的路由完全靠槽位号。
   */
  /** 页面按钮与 Skill 交付同一个 adapter；仅在注册表已认领该对象时回报受理。 */
  private enqueueManagedJdk_(version: string, replace: boolean): SkillFields {
    if (this.showRuntimeHostRequirement_([version])) return {'state':'needsUser','reason':'hostUpdateRequired','major':version};
    this.statusMsg = '添加 JDK ' + version + (replace ? ' 更新任务...' : ' 下载任务...');
    this.showTasksSheet = true;
    const task = new JdkInstallTask(version, this.getJdkManager_(), Date.now(), replace);
    this.registry.enqueue(task).then((): void => { this.updateJdkReadyState(); }).catch((error: Error): void => {
      AppLogger.warn(TAG, 'enqueue JDK task rejected', error, LOG_DOMAIN_DOWNLOAD);
      this.statusMsg = 'JDK ' + (replace ? '更新' : '下载') + '启动失败: ' + error.message;
    });
    if (this.registry.getAdapter(task.view.id) !== task) return {'state':'unknown','reason':'admissionNotObserved','major':version};
    return {'state':'accepted','major':version,'taskId':task.view.id,'activityId':task.view.startedAtMs};
  }

  private async importLocalJdk_(): Promise<SkillFields> {
    if (this.jdkImporting) return {'state':'failed','reason':'busy'}
    // 槽位选择也属于本次请求，原 UI 和 Skill 再次发起时不得叠加选择器。
    this.jdkImporting = true
    try { return await this.chooseAndImportLocalJdk_() }
    finally { this.jdkImporting = false; this.updateJdkReadyState() }
  }

  private async chooseAndImportLocalJdk_(): Promise<SkillFields> {
    const versions: string[] = SUPPORTED_JDK_VERSIONS.slice()
    // 首次目录尚未就绪时不给用户展示 undefined 槽位，也不让包内容自行决定安装位置。
    if (versions.length === 0) {
      this.showToast_('暂无可用的 JDK 槽位，请先刷新运行时目录后重试')
      return {'state':'failed','reason':'noSlots'}
    }
    let pickedIdx = -1
    try {
      // ⚠️ ArkTS 严格模式：对象/数组字面量必须有显式声明类型
      //（arkts-no-untyped-obj-literals / arkts-no-noninferrable-arr-literals），
      // 所以逐个声明成 promptAction.Button，不能图省事写内联字面量数组。
      // promptAction.Button.color 只接受 string | Resource，而主题色是 ResourceColor（含 number）。
      // 本仓主题用的是十六进制字符串，所以能直接用；不是字符串时退到系统默认前景色，
      // 不硬编码一个在深色模式下会瞎掉的颜色。
      const tp = this.theme.textPrimary
      const menuColor: string = typeof tp === 'string' ? tp as string : '#000000'
      // SDK 的操作菜单最多展示六个按钮。每页四个真实槽位，为上一页/下一页各留一席；
      // 注册表增加第五个或更多主版本时仍能选择，离线只剩少量槽位也不生成空白按钮。
      const pageSize: number = 4
      let offset: number = 0
      while (pickedIdx < 0) {
        const pageVersions: string[] = versions.slice(offset,offset + pageSize)
        // ActionMenuOptions.buttons 的 SDK 类型要求至少一项、最多六项的元组，不能传普通数组。
        const first: promptAction.Button = { text:'JDK ' + pageVersions[0],color:menuColor }
        const buttons: [promptAction.Button,promptAction.Button?,promptAction.Button?,
          promptAction.Button?,promptAction.Button?,promptAction.Button?] = [first]
        for (let i = 1; i < pageVersions.length; i++) {
          const button: promptAction.Button = { text:'JDK ' + pageVersions[i],color:menuColor }
          buttons.push(button)
        }
        let previousIndex: number = -1
        let nextIndex: number = -1
        if (offset > 0) {
          previousIndex = buttons.length
          const previous: promptAction.Button = { text:'上一页',color:menuColor }
          buttons.push(previous)
        }
        if (offset + pageSize < versions.length) {
          nextIndex = buttons.length
          const next: promptAction.Button = { text:'下一页',color:menuColor }
          buttons.push(next)
        }
        const opts: promptAction.ActionMenuOptions = {
          onWillAppear: (): void => { this.dockBehavior_?.dialog(true) }, onDidDisappear: (): void => { this.dockBehavior_?.dialog(false) },
          title:'把这个包装到哪个 JDK 槽位？',buttons:buttons,
        }
        const res: promptAction.ActionMenuSuccessResponse =
          await this.getUIContext().getPromptAction().showActionMenu(opts)
        const index: number = res.index !== undefined ? res.index : -1
        if (index >= 0 && index < pageVersions.length) pickedIdx = offset + index
        else if (previousIndex >= 0 && index === previousIndex) offset -= pageSize
        else if (nextIndex >= 0 && index === nextIndex) offset += pageSize
        else return {'state':'cancelled'}
      }
    } catch (e) {
      // showActionMenu 在用户点遮罩/返回时以 reject 表达取消 —— 这不是错误，静默返回
      return {'state':'cancelled'}
    }
    if (pickedIdx < 0 || pickedIdx >= versions.length) return {'state':'cancelled'}
    const version = versions[pickedIdx]

    let zipPath = ''
    try {
      const ctx = this.context as common.UIAbilityContext
      const importDir = this.context.filesDir + '/jdk-import'
      const picked = await GameArchiveIO.importResourceFile(ctx, importDir, ['.zip'])
      if (picked.cancelled) return {'state':'cancelled','major':version}
      if (!picked.ok) {
        this.showToast_(picked.message.length > 0 ? picked.message : '选择文件失败')
        return {'state':'failed','reason':'pickerReadFailed','major':version}
      }
      zipPath = importDir + '/' + picked.name
      this.statusMsg = '正在导入 JDK ' + version + '…'
      const r = await JdkImporter.importFromZip(this.context, version, zipPath,
        (phase: string, percent: number, message: string) => {
          this.statusMsg = message
          this.jdkExtractProgress = message
        })
      this.showToast_(r.message)
      this.statusMsg = r.ok ? r.message : ''
      if (r.ok) {
        AppLogger.info(TAG, `local JDK import ok: version=${version} stamp=${r.stamp}`, LOG_DOMAIN_LAUNCH)
      } else {
        AppLogger.warn(TAG, `local JDK import failed: version=${version} ${r.message}`, null, LOG_DOMAIN_LAUNCH)
      }
      return {'state':r.ok?'ready':'failed', 'major':version}
    } catch (e) {
      const err = e as Error
      AppLogger.warn(TAG, 'local JDK import threw', e as Object, LOG_DOMAIN_LAUNCH)
      this.showToast_('导入失败：' + err.message)
      return {'state':'failed','reason':'importFailed','major':version}
    } finally {
      // 拷进沙箱的那份 zip 无论成败都删掉：它可能有 100+ MB，留着就是白占用户空间。
      if (zipPath.length > 0) {
        try { fs.unlinkSync(zipPath) } catch (e) { /* ignore */ }
      }
    }
  }

  private showToast_(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message, duration: 3000 })
    } catch (e) { /* toast 失败不影响主流程 */ }
  }

  @Builder
  VersionConfigBuilder() {
    VersionConfigPanel({
      modLoaderManager: this.versionLoaders_,
      modSource: this.modSource,
      cacheRemoteMeta: this.cacheRemoteMeta,
      gameVersion: this.configGameVersion,
      gameCategory: this.configGameCategory,
      theme: this.theme,
      installedJdkMajors: this.installedJdkMajors_(),
      mcDir: this.mcRoot(),
      downloading: this.isMcDownloading_(),
      onStartDownload: (gameVersion: string, loaderType: ModLoaderType | null,
        loaderVersion: string, versionName: string,
        fabricApi: RemoteVersion | null, fabricApiIconUrl: string) => {
        try {
          this.beginDownload(gameVersion, loaderType, loaderVersion, versionName, fabricApi, fabricApiIconUrl)
          this.showVersionConfig = false
        } catch (error) { this.safeToast_((error as Error).message) }
      },
      onClose: () => { this.showVersionConfig = false },
      // Forge 安装前 JIT 拦截：产品层用 testNapi 探测，异常按不可用处理。
      checkJitAvailable: (): boolean => {
        try { return testNapi.checkJitAvailable() } catch (e) { return false }
      },
      // Forge/NeoForge 需安装器 JDK 但无可用版本：关下载 sheet → 入队对应 JDK 下载任务 → 弹任务 sheet。
      onInstallJdk: (requiredMajor: number) => {
        this.showVersionConfig = false
        let jdkVer = String(requiredMajor)
        this.statusMsg = '添加 JDK ' + jdkVer + ' 下载任务...'
        this.showTasksSheet = true
        let jdkStartedAt = Date.now()
        let task = new JdkInstallTask(jdkVer, this.getJdkManager_(), jdkStartedAt)
        this.registry.enqueue(task).then(() => {
          this.updateJdkReadyState()
        }).catch((e: Error) => {
          AppLogger.warn(TAG, 'enqueue JDK task rejected', e, LOG_DOMAIN_DOWNLOAD)
          if (e.message.indexOf('已在进行中') < 0) {
          }
        })
      }
    })
  }

  // ============================================================
  //  Phase R-3：版本管理 Sheet（取代原 VersionManagerBuilder）
  //
  //  原 inline builder 保留为 VersionManagerLegacyBuilder（暂未使用，
  //  作为回退选项保留至 R-4 真机回归通过后再删除）。
  // ============================================================

  @Builder
  VersionManagerBuilder() {
    Stack() {
      VersionManagerSheet({
        // 保留公开回调名；Sheet统一注册当前编辑器或导出层的退出处理，父层不复制草稿。
        onRegisterExportDismiss: (handler: ((back?: boolean) => void) | undefined): void => {
          this.versionExportDismiss_ = handler
        },
        canRunGame: this.canRunGame_,
        storeManager: DistributionPolicy.isStore(),
        modSource: this.modSource,
        cacheRemoteMeta: this.cacheRemoteMeta,
        onOpenDownloadTask: (id: string): void => {
          this.downloadTaskFocusId = id; this.showTasksSheet = true
        },
        theme: this.theme,
        bottomSafeHeight: this.bottomSafeHeight,
        mcXmx: this.mcXmx,
        mcDir: this.mcRoot(),
        selectedJdkVersion: this.selectedJdkVersion,
        // 全局 Java 版本设置（'auto' 或具体版本），供单版本"跟随全局"选项附注展示。
        globalJdkVersion: this.selectedJdkVersion,
        // 全局游戏语言，供单版本"跟随全局"选项附注展示。
        globalGameLanguage: this.gameLanguage,
        // R-JDK21：版本详情 sheet 的 JDK 行可以下拉选择 跟随全局/自动/具体版本；
        // suggestedJdkVersion 是按当前 mcVersion 推算的"自动选择"结果，
        // sheet 内会在对应具体版本加" · 推荐"标签
        suggestedJdkVersion: this.getJdkManager_().autoSelectVersion(this.mcVersion),
        supportedJdkVersions: this.jdkVersions.map((v: JdkVersionInfo) => v.version),
        currentVersion: this.mcVersion,
        availableVersions: this.availableVersions,
        orphanVersionDirs: this.orphanVersionDirs,
        versionIsolation: this.versionIsolation,
        // 仅外部存储显示系统文件管理入口；沙箱使用应用内版本文件夹。
        isExternalStorage: this.storageLocation === StorageLocation.EXTERNAL,
        onSelectVersion: (ver: string) => {
          return this.selectManagedVersion_(ver)
        },
        onDeleteVersion: (ver: string) => {
          this.confirmDeleteVersion(ver)
        },
        onPrepareRename: (from: string): VersionRenameConfirmation | undefined => this.prepareManagedRename_(from),
        onAddNew: () => {
          this.showVersionManager = false
          // 切到下载 Tab 版本子页让用户选版本
          this.jumpToDownloadSub(0)
        },
        onCleanupOrphans: () => {
          this.cleanOrphans_(this.orphanVersionDirs.slice())
        },
        onRepairVersion: (ver: string) => {
          // 残留/损坏版本的"修复"：走统一修复（Forge 深度修复 / 普通增量补全），切到下载页看进度
          this.repairVersionFiles(ver)
        },
        onReorderVersions: (newOrder: string[]) => {
          // 用户拖拽排序：持久化新顺序并即时应用
          return this.onReorderVersions(newOrder)
        },
        onOpenVersionDetail: (ver: string) => {
          // v2 重设计：详情视图改为 sheet 内部第二步（VersionManagerSheet 自管 currentStep
          //   并以 animateTo + translate 做横向滑动转场）。原 pages/VersionDetailPage
          //   已删除，此回调保留为公共 API 兼容点（当前空实现）。
        },
        // v3：资源管理改为版本管理 sheet 的第三步（同 sheet 横滑），不再各开独立 sheet。
        //   深链初始参数（首页"已装模组"直达模组管理步）：
        initialStep: this.versionManagerInitialStep,
        initialResourceVersion: this.installedResourcesTargetVersion,
        initialResourceKind: this.installedResourcesKind,
        onJumpToBrowse: (kind: ResourceKind) => {
          // 资源步"安装" / 空态 → 关闭版本管理 sheet 并按资源类别切到下载 Tab 对应子页
          this.showVersionManager = false
          this.jumpToDownloadSub(this.resourceKindToDlSubTab(kind))
        },
        onResourcesChanged: () => {
          this.onVersionFilesChanged_()
        },
        onClose: () => { this.showVersionManager = false },
        onLaunchVersion: async (ver: string): Promise<void> => {
          // 版本详情"启动"：切到该版本 → 关闭版本管理 sheet → 待收回动画后走通用启动路径
          // （launchMC → 启动前硬校验 Sheet → doLaunchAfterChecks 真正创建 JVM），与首页同链路。
          if (!await this.selectManagedVersion_(ver)) return
          this.showVersionManager = false
          setTimeout(() => { this.launchMC() }, 320)
        },
        // 单版本 JDK 选择：详情 sheet 内联下拉，读写走 PreferenceManager 的版本覆盖 jdkVersion 字段。
        //   '' = 跟随全局 | 'auto' = 该版本自动路由 | 具体版本 = 硬覆盖（即便不匹配也照用，供调试）。
        loadVersionJdk: (ver: string): string => this.getPrefManager_().getVersionOverride(ver).jdkVersion,
        // 管理哪个版本就固定读取/保存哪个版本；保留0继承与显式100%的区别，并等待原owner的flush。
        loadVersionResolution: (ver: string): GameResolutionPreferenceSnapshot => {
          const preferences: PreferenceManager = this.getPrefManager_()
          const launch = preferences.resolveLaunch(ver)
          return new GameResolutionPreferenceSnapshot(
            normalizeResolutionPreference(preferences.getVersionOverride(ver).renderScalePercent),
            resolveResolutionPercent(launch.renderScalePercent, splitJvmArguments(launch.customJvmArgs)))
        },
        onSaveVersionResolution: (ver: string, percent: number): Promise<void> => {
          if (ver.trim().length === 0) return Promise.reject(new Error('版本信息尚未就绪'))
          return this.getPrefManager_().saveResolutionScalePercent(percent, ver)
        },
        onSaveVersionJdk: (ver: string, choice: string): Promise<boolean> => this.setManagedJdk_(ver, choice),
        // 单版本JVM显式保存：固定原preferences owner与目标版本，仅专用API确认flush后
        // Promise才成功；失败直接交还编辑器保留草稿，不把旧void setter包装成成功。
        loadVersionJvmArgs: (ver: string): string => this.getPrefManager_().getVersionOverride(ver).customJvmArgs,
        onSaveVersionJvmArgs: (ver: string, args: string): Promise<void> => {
          const preferences: PreferenceManager = this.getPrefManager_()
          return preferences.saveVersionJvmArgs(ver, args)
        },
        // 单版本游戏语言：详情 sheet 内联下拉，读写走 PreferenceManager 的版本覆盖 gameLanguage 字段。
        //   '' = 跟随全局设置 | 具体 code（'zh_cn'/'en_us'…）= 单版本硬覆盖。
        loadVersionGameLang: (ver: string): string => this.getPrefManager_().getVersionOverride(ver).gameLanguage,
        onSaveVersionGameLang: async (ver: string, code: string): Promise<boolean> => {
          const pref=this.getPrefManager_();
          try {
            await pref.saveVersionChoice(ver,'language',code);
            return pref.strictVersionOverride(ver).gameLanguage === code;
          } catch (error) { AppLogger.warn(TAG,'单版本语言保存失败',error,LOG_DOMAIN_LAUNCH); return false; }
        },
        onVerifyVersionFiles: (ver: string) => { this.verifyVersionFilesFull(ver) },
      })

      // 删除确认对话框（modal overlay，保留原行为）
      if (this.showDeleteConfirm && this.pendingDeleteVersion.length > 0) {
        this.DeleteConfirmOverlay()
      }

      // 全量 SHA1 校验覆盖层
      if (this.showVerifyOverlay) {
        this.VerifyOverlay()
      }
    }
    .width('100%')
    .height('100%')
  }

  /** 删除版本确认对话框 overlay（从原 LegacyBuilder 中抽出） */
  @Builder
  DeleteConfirmOverlay() {
    Column() {
      Column() {
        Text('确认删除')
          .fontSize(18).fontWeight(600).fontColor(this.theme.textPrimary)
          .margin({ bottom: 12 })
        Text('确定要删除版本 ' + this.pendingDeleteVersion + '？')
          .fontSize(14).fontColor(this.theme.textSecondary)
          .margin({ bottom: 4 })
        Text('版本隔离目录下的所有文件（mods、存档、配置）将一并删除，且无法恢复。')
          .fontSize(12).fontColor(this.theme.textHint)
          .margin({ bottom: 16 })
        Row({ space: 12 }) {
          Button('取消')
            .type(ButtonType.Capsule).height(36).fontSize(14).layoutWeight(1)
            .fontColor(this.theme.textSecondary).backgroundColor(this.theme.bgInput)
            .onClick(() => { this.showDeleteConfirm = false; this.pendingDeleteVersion = '' })
          Button('删除')
            .type(ButtonType.Capsule).height(36).fontSize(14).layoutWeight(1)
            .fontColor(this.theme.textOnPrimary).backgroundColor(this.theme.error)
            .onClick(() => {
              this.executeDeleteVersion()
              if (this.availableVersions.length === 0) { this.showVersionManager = false }
            })
        }
        .width('100%')
      }
      .width('90%').padding(20)
      .backgroundColor(this.theme.bgCard).borderRadius(16)
      .shadow({ radius: 16, color: '#40000000', offsetX: 0, offsetY: 4 })
    }
    .width('100%').height('100%')
    .position({ x: 0, y: 0 })
    .backgroundColor('#80000000')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .onClick(() => { this.showDeleteConfirm = false; this.pendingDeleteVersion = '' })
  }

  /** 全量 SHA1 校验覆盖层：校验中显示进度，结束显示结果摘要 + 关闭/重新下载。 */
  @Builder
  VerifyOverlay() {
    Column() {
      Column() {
        // 校验对象与动作标题共用一行；完整实例名可按需查看，不再固定另占副标题行。
        Row({ space: 8 }) {
          Text('校验文件完整性').fontSize(18).fontWeight(600).fontColor(this.theme.textPrimary)
            .maxLines(1)
          Button() {
            Text(this.verifyTitle).fontSize(12).fontColor(this.theme.textSecondary)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
          }.layoutWeight(1).height(44).backgroundColor(Color.Transparent)
            .accessibilityText('校验版本，' + this.verifyTitle + '，查看完整名称')
            .onClick((): void => {
              this.getUIContext().showAlertDialog({ title: '校验版本', message: this.verifyTitle,
                confirm: { value: '知道了', fontColor: this.theme.actionText, action: (): void => {} } })
            })
        }.width('100%').alignItems(VerticalAlign.Center).margin({ bottom: 8 })

        if (this.verifyRunning) {
          Row({ space: 10 }) {
            LoadingProgress().width(22).height(22).color(this.theme.actionText)
            Text(this.verifyText)
              .fontSize(13).fontColor(this.theme.textSecondary).layoutWeight(1)
              .maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .width('100%').margin({ bottom: 16 })
          .alignItems(VerticalAlign.Center)
        } else {
          Text(this.verifyText)
            .fontSize(13).fontColor(this.theme.textSecondary)
            .width('100%').margin({ bottom: 16 })
        }

        // 校验中不给按钮（强制等完成，避免中途态混乱）；结束才给关闭/重新下载
        if (!this.verifyRunning) {
          Row({ space: 12 }) {
            Button('关闭')
              .type(ButtonType.Capsule).height(36).fontSize(14).layoutWeight(1)
              .fontColor(this.theme.textSecondary).backgroundColor(this.theme.bgInput)
              .onClick(() => { this.showVerifyOverlay = false })
            if (this.verifyProblemCount > 0) {
              Button('一键修复')
                .type(ButtonType.Capsule).height(36).fontSize(14).layoutWeight(1)
                .fontColor(this.theme.textOnPrimary).backgroundColor(this.theme.primary)
                .onClick(() => { this.repairVersionFiles(this.verifyTitle) })
            }
          }
          .width('100%')
        }
      }
      .width('90%').padding(20)
      .backgroundColor(this.theme.bgCard).borderRadius(16)
      .shadow({ radius: 16, color: '#40000000', offsetX: 0, offsetY: 4 })
    }
    .width('100%').height('100%')
    .position({ x: 0, y: 0 })
    .backgroundColor('#80000000')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    // 校验中点背景不关闭（防误触）；结束后允许点背景关闭
    .onClick(() => { if (!this.verifyRunning) this.showVerifyOverlay = false })
  }
  @Builder
  VersionManagerLegacyBuilder() {
    Column() {
      Row() {
        Text('版本管理')
          .fontSize(20).fontWeight(700).fontColor(this.theme.textPrimary).layoutWeight(1)
        // 兼容保留的旧Builder也复用普通按钮；现役版本管理走独立完整标题宿主。
        AppRoundIconButton({ name: AppIconName.Close, theme: this.theme, accessibilityLabel: '关闭版本管理',
          onAction: (): void => { this.showVersionManager = false } })
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 16, bottom: 16 })

      Row() {
        Text((this.versionIsolation || isIsolatedModpackInstance(this.mcRoot(), this.mcVersion)) ? '版本隔离已开启' : '版本隔离已关闭')
          .fontSize(13).fontWeight(400).fontColor(this.theme.textSecondary)
      }
      .width('100%')
      .padding({ left: 20, right: 20, bottom: 16 })

      if (this.availableVersions.length === 0) {
        Column() {
          Text('暂无已安装的版本')
            .fontSize(16).fontWeight(400).fontColor(this.theme.textSecondary).margin({ bottom: 8 })
          Text('请在「下载」页面下载游戏版本')
            .fontSize(13).fontWeight(400).fontColor(this.theme.textHint)
        }
        .width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
      } else {
        List({ space: 8 }) {
          ForEach(this.availableVersions, (ver: string) => {
            ListItem() {
              Row() {
                Column()
                  .width(3).height(32).borderRadius(2)
                  .backgroundColor(this.mcVersion === ver ? this.theme.actionText : Color.Transparent)
                  .margin({ right: 16 })
                Column() {
                  Row({ space: 8 }) {
                    Text(ver)
                      .fontSize(16).fontWeight(500)
                      .fontColor(this.mcVersion === ver ? this.theme.actionText : this.theme.textPrimary)
                    Text(this.detectVersionType(ver))
                      .fontSize(10).fontColor(this.theme.textSecondary)
                      .backgroundColor(this.theme.bgInput)
                      .padding({ left: 6, right: 6, top: 2, bottom: 2 }).borderRadius(6)
                    if (this.mcVersion === ver) {
                      Text('当前')
                        .fontSize(10).fontColor(this.theme.textOnPrimary)
                        .backgroundColor(this.theme.primary)
                        .padding({ left: 6, right: 6, top: 2, bottom: 2 }).borderRadius(6)
                    }
                  }
                }
                .alignItems(HorizontalAlign.Start).layoutWeight(1)
                if (this.mcVersion !== ver) {
                  Button('选择')
                    .type(ButtonType.Capsule).height(32).fontSize(13)
                    .fontColor(this.theme.actionText).backgroundColor(this.theme.primaryLight)
                    .margin({ right: 8 })
                    .onClick(() => { this.selectManagedVersion_(ver) })
                }
                Button('删除')
                  .type(ButtonType.Capsule).height(32).fontSize(13)
                  .fontColor(this.theme.errorText).backgroundColor(this.theme.bgInput)
                  .onClick(() => {
                    this.confirmDeleteVersion(ver)
                  })
              }
              .width('100%').padding(16)
              .backgroundColor(this.theme.bgCard).borderRadius(12)
              .onClick(() => { this.selectManagedVersion_(ver) })
            }
          })
        }
        .width('100%').layoutWeight(1).padding({ left: 16, right: 16 })
      }

      if (this.orphanVersionDirs.length > 0) {
        Row() {
          Text(this.orphanVersionDirs.length + ' 个残留目录')
            .fontSize(12).fontColor(this.theme.warningText)
          Blank()
          Button('清理')
            .type(ButtonType.Capsule).height(28).fontSize(12)
            .fontColor(this.theme.errorText).backgroundColor(this.theme.bgInput)
            .onClick(() => {
              this.cleanOrphans_(this.orphanVersionDirs.slice())
            })
        }
        .width('100%').padding({ left: 16, right: 16, top: 8 })
      }

      Text('已安装 ' + this.availableVersions.length + ' 个版本')
        .fontSize(12).fontWeight(400).fontColor(this.theme.textHint)
        .padding({ top: 12, bottom: 16 })

      if (this.showDeleteConfirm && this.pendingDeleteVersion.length > 0) {
        Column() {
          Column() {
            Text('确认删除')
              .fontSize(18).fontWeight(600).fontColor(this.theme.textPrimary)
              .margin({ bottom: 12 })
            Text('确定要删除版本 ' + this.pendingDeleteVersion + '？')
              .fontSize(14).fontColor(this.theme.textSecondary)
              .margin({ bottom: 4 })
            Text('版本隔离目录下的所有文件（mods、存档、配置）将一并删除，且无法恢复。')
              .fontSize(12).fontColor(this.theme.textHint)
              .margin({ bottom: 16 })
            Row({ space: 12 }) {
              Button('取消')
                .type(ButtonType.Capsule).height(36).fontSize(14).layoutWeight(1)
                .fontColor(this.theme.textSecondary).backgroundColor(this.theme.bgInput)
                .onClick(() => { this.showDeleteConfirm = false; this.pendingDeleteVersion = '' })
              Button('删除')
                .type(ButtonType.Capsule).height(36).fontSize(14).layoutWeight(1)
                .fontColor(this.theme.textOnPrimary).backgroundColor(this.theme.error)
                .onClick(() => {
                  this.executeDeleteVersion()
                  if (this.availableVersions.length === 0) { this.showVersionManager = false }
                })
            }
            .width('100%')
          }
          .width('90%').padding(20)
          .backgroundColor(this.theme.bgCard).borderRadius(16)
          .shadow({ radius: 16, color: '#40000000', offsetX: 0, offsetY: 4 })
        }
        .width('100%').height('100%')
        .position({ x: 0, y: 0 })
        .backgroundColor('#80000000')
        .justifyContent(FlexAlign.Center)
        .onClick(() => { this.showDeleteConfirm = false; this.pendingDeleteVersion = '' })
      }
    }
    .width('100%').height('100%')
  }

  @Builder
  LogDialogBuilder() {
    Column() {
      // 只接管日志Sheet标题，关闭仍更新原flag，日志刷新和复制行为保持原样。
      ImmersiveTitleScaffold({ title: '启动器运行日志', theme: this.theme, modal: true,
        closeLabel: '关闭运行日志', surfaceColor: this.theme.bgCard,
        onClose: (): void => { this.showLogDialog = false },
        content: (): void => { this.ImmersiveTitleContent1_(); }
      })
    }
    .width('100%').height('100%')
    .backgroundColor(this.theme.bgCard)
  }

  /** 保留原正文的父组件状态与业务回调；具名content只转调此真正@Builder，避免this漂移。 */
  @Builder
  private ImmersiveTitleContent1_() {
      Row({ space: 12 }) {
        Button('刷新')
          .type(ButtonType.Capsule).fontSize(13).height(36)
          .backgroundColor(this.theme.primary).fontColor(this.theme.textOnPrimary)
          .onClick(() => { this.refreshLauncherLog() })
        Button('复制应用诊断摘要')
          .type(ButtonType.Capsule).fontSize(13).height(36)
          .backgroundColor(this.theme.primaryLight).fontColor(this.theme.actionText)
          .onClick(() => { this.exportLogToClipboard(); this.showLogDialog = false })
      }
      .width('100%')
      .padding({ left: 20, right: 20, bottom: 12 })

      Scroll() {
        Text(this.launcherLog || '(无日志)')
          .fontSize(12).fontColor(this.theme.textSecondary)
          .fontFamily('monospace').width('100%').padding(16)
      }
      .layoutWeight(1)
      .backgroundColor(this.theme.bgInput)
      .borderRadius(12)
      .margin({ left: 16, right: 16, bottom: 16 })
      }
}
