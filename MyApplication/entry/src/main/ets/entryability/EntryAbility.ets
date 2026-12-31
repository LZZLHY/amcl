import { GameContentWindow } from '../window/GameContentWindow';
import { ProductQa } from 'entry/ProductQa';
import { GameLayoutJournal, GameLayoutImportReport } from '../runtime/GameLayoutJournal';
import { runJdkQualificationWant } from '../devtools/JdkQualificationWant';
import { installRuntimeDownloadValidation } from '../devtools/RuntimeDownloadValidation';
import { EntryDownloadEngine, EntryNativeLogSink, EntryLedgerScopeSink, installProcessNativeBridges } from '../runtime/ProcessRuntime';
import { stopGameSession } from '../runtime/GameSessionHost';
import { getGameExportCoordinator } from '../export/GameExportCoordinator';
import { GameRunAdmission } from '../runtime/GameRunAdmission';
import { ModAudioRuntime } from '../runtime/ModAudioRuntime';
import { PlatformDfxWatcher } from '../runtime/PlatformDfxWatcher';
import { SessionRecoveryRuntime } from '../runtime/SessionRecoveryRuntime';
import { SideloadUpdateService } from '../sideload/SideloadUpdateService';
import { InstallFence } from '../sideload/InstallFence';
import { setRelayNativeBridge, RelayStatsNative, RelayNativeBridge } from 'feature_core';
import { ProductBuildProfile } from 'entry/ProductBuildProfile';
import { ProductInputProfile } from 'entry/ProductInputProfile';
import { collectProductIdentity } from '../product/ProductIdentityCollector';
import { formatProductIdentity } from 'commons';
import { DistributionPolicy, DistributionChannel, DiagnosticPolicy } from 'commons';
import { AbilityConstant, ConfigurationConstant, Configuration, UIAbility, Want, common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import testNapi from 'libentry.so';
import { ProductLauncherWindowChrome } from 'entry/ProductLauncherWindowChrome';
import { DownloadManager, getTaskActivityOwner } from 'feature_core';
import {
  setDownloadNativeEngine, DownloadNativeEngine,
  NativeFetchTextResult, NativeTaskInfo,
  DownloadTaskSpec, DownloadProgressEvent, DownloadCompleteEvent,
  setForgeNativeBridge, ForgeNativeBridge,
} from 'feature_core';
import { LauncherStartupRuntime } from '../runtime/LauncherStartupRuntime';
import { AppLogger } from 'commons';
import { NativeLogSink } from 'commons';
import { LedgerScopeSink, setLedgerScopeSink } from 'commons';
import { LogTags } from 'commons';
import { LOG_DOMAIN_LAUNCH } from 'commons';
import { setLaunchNativeBridge, LaunchNativeBridge } from 'launch';
import { getInputDeviceMonitor } from 'gamecontrol';
import { setControlNativeSink, ControlNativeSink } from 'gamecontrol';
import { getInputSourceRegistry } from 'gamecontrol';
import { setSystemNativeBridge, SystemNativeBridge } from 'feature_system';
import { MessageLifecycle } from '../announcements/MessageLifecycle';
import { GameStorage, PreferenceManager } from 'feature_system';

// 2026-05-10（LOG-P0-3）：从 'testTag' 占位符迁移到 LogTags.ENTRY_ABILITY，
// 全部走 AppLogger 让启动期失败现场也能拉回 filesDir/logs/amcl_launcher.log。
const TAG = LogTags.ENTRY_ABILITY;
const FRAME_RATE_FOREGROUND_SOURCE_ENTRY: number = 1;
/** 模块在同一进程只初始化一次；Ability 重建不能把本进程仍使用的沙箱判作旧目录。 */
const FORGE_SANDBOX_PROCESS_CUTOFF: number = Date.now() / 1000;

export default class EntryAbility extends UIAbility {
  private windowClass: window.Window | null = null;
  private downloadEngine_: EntryDownloadEngine | null = null;
  /** 已核实的安装待确认活动只传给本进程首次恢复，不由普通亮屏重新推断更新豁免。 */
  private pendingUpdateRecoveryIds_: number[] = [];

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    DiagnosticPolicy.configure(ProductBuildProfile.developerDiagnostics, testNapi.getDiagnosticCapabilities());
    // 冷启动仅恢复沙箱中已经批准的开发会话，专用唤醒参数独立于正常业务 Want。
    const qaEntry = ProductQa.activate(this.context, want, true);
    MessageLifecycle.created(want, qaEntry);
    if (qaEntry) want = {};
    DistributionPolicy.configure(ProductBuildProfile.storeChannel ? DistributionChannel.Store : DistributionChannel.Sideload,
      this.context.applicationInfo?.appDistributionType);
    // 私有准入初始化失败仅关闭运行，版本和文件管理仍可用；旧票据不靠偏好缓存续期。
    try { GameRunAdmission.initialize(this.context); }
    catch (_) { AppStorage.setOrCreate<string>('gameRunAdmissionError', '运行调试授权暂不可保存，请检查存储后重试。'); }
    ProductInputProfile.initialize(this.context);
    // 2026-05-23 API NEXT 迁移：把 UIAbilityContext 缓存到 AppStorage。
    // 所有 @Entry 页面后续都通过 AppStorage.get('uiAbilityContext') 取，不再调
    // 已弃用的 getContext(this)。详见 docs/guides/api-migration-2026-05.md。
    AppStorage.setOrCreate<common.UIAbilityContext>('uiAbilityContext', this.context);
    ModAudioRuntime.attach(this.context);
    // 导出恢复仅属于启动器进程：识别旧任务中断，不自动重启压缩或续用失效文档授权。
    // 异常保留任务原件，不阻断首页初始化；用户可在版本管理导出页重新检查。
    getGameExportCoordinator().recover(this.context).catch((error: Error): void => {
      AppLogger.warn(TAG, '游戏包导出恢复记录暂不可读取', error, LOG_DOMAIN_LAUNCH);
    });
    // 必须先固定Native安装根并恢复持久fence，再初始化下载/游戏自动任务入口。
    // store也使用严格Native文件租约，只配置应用根不启动HDC或自更新。
    try {
      if (!testNapi.configureSideloadInstallRoot(this.context.filesDir)) throw new Error('无法固定保护目录');
      if (DistributionPolicy.allowSideloadUpdates()) InstallFence.init(this.context.filesDir);
    } catch (_) {
      // Native未配置/坏journal仍fail closed；只保留可见诊断，不建立假的无保护运行环境。
      AppStorage.setOrCreate<string>('amclInstallProtectionError', '安装保护记录暂不可安全初始化，请检查存储并查看更新状态');
    }

    // U05：平台崩溃/被杀事件必须尽早订阅。回调只落 pending 事件文件，
    // 账本归属和用户分享在后续冷启动/活动页处理，避免系统事件回调阻塞主流程。
    PlatformDfxWatcher.start(this.context.filesDir);
    PlatformDfxWatcher.recordLastExit(this.context.filesDir,
      launchParam.lastExitReason, launchParam.lastExitMessage ?? '');
    // Phase 3.3：监听归 InputDeviceMonitor 进程单例所有。EntryAbility 与 GameAbility
    // 都可以先启动；任意一方只做幂等 ensure，某个 WindowStage 销毁不会让另一个
    // 活跃游戏窗口丢失 DEVICE_REMOVED。
    getInputDeviceMonitor().ensureStarted();

    // 存储当前深色模式状态到 AppStorage（供 UI 层通过 @StorageProp 读取）
    AppStorage.setOrCreate<ConfigurationConstant.ColorMode>('currentColorMode', this.context.config.colorMode);

    // 「打开方式」冷启动：若由点击 .json 文件拉起（viewData），把文件 uri 暂存，
    // 供 Index/LayoutListPage 拾取并走布局导入流程（分析→设备/合法性检测→导入）。
    AppStorage.setOrCreate<string>('pendingLayoutImportUri', this.extractImportUri(want));

    // M5：进程已退出时点系统通知会走冷启动，这里也要解析 sessionKey，
    // 否则「点通知回到 Sheet」只在热启动下生效。
    this.consumeNotificationWant(want);
    this.consumeDesktopLaunchWant(want);

    // ⚠️ 顺序敏感：先 init amcl_log（这样后续启动期错误能落盘），再做其他事。
    // 注意：日志初始化和 native bridge 注入各自独立 try-catch，互不影响。
    // 历史 bug：曾合并在同一个 try-catch 里，导致审核/沙箱环境 amclLogInit 抛异常后
    // setDownloadNativeEngine 被跳过 → CA bundle 无法注入 → 所有 HTTPS 请求失败。
    try {
      let logDir = this.context.filesDir + '/logs';
      testNapi.amclLogInit(logDir, 2 * 1024 * 1024, 5);
      AppLogger.setNativeLogSink(new EntryNativeLogSink());
      AppLogger.info(TAG, `AMCL Log system initialized: ${logDir}`, LOG_DOMAIN_LAUNCH);

      // 产品身份 banner（批次 D8）。⚠️ 位置是判据的一部分，不是风格：
      // 必须在 setNativeLogSink **之后** —— 在它之前的 AppLogger 输出只进 hilog、不落盘
      // （施工记录 §S03.3 的落盘窗口，hilog 一滚即失）。`scripts/check-product-identity-banner.mjs`
      // 机械断言这个顺序。
      // 为什么要这一行：onCreate 第一行就解析了产品身份与诊断能力位，但结果从不落到任何
      // 地方 ⇒ "这个包是哪条产品轨、开关实际是几"在日志里无法反查（真机探针 A7 不通过）。
      AppLogger.info(TAG, formatProductIdentity(collectProductIdentity()), LOG_DOMAIN_LAUNCH);

      // 活动账本（L1-c）：注入 native scope 能力 + 收尾上次残留的 RUNNING 账本。
      // resolveStale 必须在这里做 —— 「新进程刚启动时还标着 RUNNING」是「上次被中断」
      // 唯一可靠的判据，晚做就分不清是残留还是本次刚开的。
      setLedgerScopeSink(new EntryLedgerScopeSink());
      try {
        // 更新有意结束旧进程，必须在日志 scope 可用之后、通用中断收尾之前核实。
        // 只有与更新事务绑定的安装待确认活动获得豁免，下载/签名子任务仍按中断保存。
        let pendingUpdates: number[] = [];
        if (DistributionPolicy.allowSideloadUpdates()) {
          try {
          const updater = SideloadUpdateService.get(this.context);
          const id = want.parameters?.['amclSideloadUpdateTransaction'];
          const nonce = want.parameters?.['amclSideloadUpdateNonce'];
          pendingUpdates = updater.recoverActivity();
          updater.recover(typeof id === 'string' ? id : '', typeof nonce === 'string' ? nonce : '');
          } catch (_) {
            // 损坏的更新现场不能阻止其他活动的冷启动收尾；无可信身份就不授予豁免。
            pendingUpdates = [];
          }
        }
        // 耐久恢复交给进程owner的真实异步FileIO；这里仅冻结更新豁免，不能同步遍历所有日志。
        this.pendingUpdateRecoveryIds_ = pendingUpdates.slice();
      } catch (e) {
        AppLogger.warn(TAG, 'ledgerResolveStale failed', e, LOG_DOMAIN_LAUNCH);
      }
    } catch (e) {
      // amcl_log 还没起来，AppLogger 自动降级到 hilog-only
      AppLogger.warn(TAG, 'Failed to init AMCL log', e as Object, LOG_DOMAIN_LAUNCH);
    }

    // native bridge 注入独立一块，确保即使日志初始化失败也能正常运行。
    // 须在 initializeCaBundle 之前完成（downloadEngine 是 CA 初始化的前置）。
    try {
      this.downloadEngine_ = installProcessNativeBridges();
      installRuntimeDownloadValidation(this.context,this.downloadEngine_);
      // 生命周期服务属于启动器进程。此处只绑定目录，不读取历史或扫描日志；
      // 原HistoryStore初始化继续由既有首页准备边界完成，领域入口不再依赖页面先装配owner。
      getTaskActivityOwner().configure(this.context.filesDir, this.context.getApplicationContext().filesDir);
      AppLogger.info(TAG, 'All native bridges injected', LOG_DOMAIN_LAUNCH);
    } catch (e) {
      AppLogger.error(TAG, 'Failed to inject native bridges — download/launch will not work', e as Object, LOG_DOMAIN_LAUNCH);
    }

    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (err) {
      AppLogger.error(TAG, 'Failed to set colorMode', err as Object, LOG_DOMAIN_LAUNCH);
    }

    // 注：此处历史上调过 appRecovery.enableAppRecovery(ALWAYS_RESTART, ...)，
    //   预期 MC 的 System.exit 杀掉进程后由 appRecovery 自动重启 app。
    //   2026-05-10 真机日志和官方文档双重确认：appRecovery.RestartFlag 的取值
    //   只覆盖 JS_CRASH 和 APP_FREEZE，对 native 层 SIGABRT/SIGSEGV 不触发自动重启；
    //   MC 的 System.exit 会被 libappspawn_helper 拦截并 abort()，进程死亡后
    //   appRecovery 不会做任何事。该调用对当前架构没有实际作用，已移除以避免误导。
    //   "MC 退出后回到启动器" 的 UX 改用 SessionMarker（启动时写 / 冷启动读）实现。

    // 冷启动与仍存活启动器的前台恢复使用同一入口。原生退出文件可以补上
    // mcLaunch 已退出、ArkTS 尚未来得及写 marker 的窗口；不得把残留 marker 直接称作崩溃。
    this.recoverExitedGameSessions_();

    // 先让轻量开屏提交纯背景并开始像素入场，之后才执行下载/文件准备。
    // 保护根目录、fence 与 native bridge 已在上方完成；任何首页网络检查仍等待本准备完成。
    LauncherStartupRuntime.install(async (): Promise<void> => {
      await this.cleanupOrphanSandboxes();
      this.completeDeferredStartup_();
      runJdkQualificationWant(this.context, want);
    });
    AppLogger.info(TAG, 'Ability onCreate; optional boot work awaits splash first frame', LOG_DOMAIN_LAUNCH);
  }

  /** 下载引擎的 CA 必须早于首页网络调用，顺序保持原契约；只移动执行时机。 */
  private completeDeferredStartup_(): void {
    // 初始化下载引擎的 CA bundle（抽 rawfile/cacert.pem → filesDir/cacert.pem → NAPI set）
    // OHOS 没有标准 /etc/ssl/certs，不在启动期 set 的话首次 HTTPS 下载会报
    // "SSL certificate problem: self-signed certificate in certificate chain" (curl rc=60)。
    try {
      let downloadManager = DownloadManager.instance();
      downloadManager.initializeCaBundle(this.context);
      // 新 Ability/env attach 后，从仍在运行的进程级 native engine 恢复并重新订阅任务。
      downloadManager.refreshFromNative();
    } catch (e) {
      AppLogger.error(TAG, 'initialize/reconcile download engine failed at boot', e as Object, LOG_DOMAIN_LAUNCH);
    }

    // 注入手机端「外部存储」缓存路径（…/Download/com.amcl.launcher）。
    // 手机路线下 GameStorage.resolveMcDir 据此同步解析外部 .minecraft 根，无需启动期 picker/激活。
    // 平板路线此值通常为空（走 Environment），注入空串无副作用。
    try {
      let pref = new PreferenceManager(this.context);
      GameStorage.setPhoneExternalDir(pref.phoneExternalDir);
    } catch (e) {
      AppLogger.warn(TAG, 'inject phoneExternalDir failed', e as Object, LOG_DOMAIN_LAUNCH);
    }

  }

  /** 「打开方式」热启动：app 已在运行时点击 .json 文件会走这里，暂存 uri 触发导入。 */
  onNewWant(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    // 会话开场之后的查询和操作不再触发 Ability 的前台切换。
    if (ProductQa.activate(this.context, want, false)) { MessageLifecycle.internalReturn(); return; }
    if (want.parameters?.['gameExitActivityId'] !== undefined || want.parameters?.['amclSideloadUpdateTransaction'] !== undefined ||
      want.parameters?.['amclReturnFromGame'] === true) MessageLifecycle.internalReturn();
    // 自动重启也可能抵达用户已打开的新实例，热启动与冷启动使用同一身份核验。
    if (DistributionPolicy.allowSideloadUpdates()) {
      const id = want.parameters?.['amclSideloadUpdateTransaction'];
      const nonce = want.parameters?.['amclSideloadUpdateNonce'];
      try { SideloadUpdateService.get(this.context).recover(typeof id === 'string' ? id : '', typeof nonce === 'string' ? nonce : ''); }
      catch (_) { /* 恢复失败保留事务，不能阻断正常 Want。 */ }
    }
    this.consumeDesktopLaunchWant(want);
    // 平板 forResult 的父窗口返回请求只是恢复提示，不带游戏结局。
    // 真正读取仍须经过统一入口的进程锁和 journal 身份校验，不能信任外部 Want 推断成功。
    const returnedActivity = want.parameters?.['gameExitActivityId'];
    if (typeof returnedActivity === 'number' && Number.isSafeInteger(returnedActivity) && returnedActivity > 0) {
      this.recoverExitedGameSessions_();
      // 信号不授权重试；Index 还须匹配私有票据、旧 PID、游戏锁、用户当前实例与偏好。
      AppStorage.setOrCreate<number>('graphicsRecoverySignal', returnedActivity);
    }
    runJdkQualificationWant(this.context, want);
    const uri = this.extractImportUri(want);
    if (uri.length > 0) {
      AppStorage.setOrCreate<string>('pendingLayoutImportUri', uri);
      AppLogger.info(TAG, 'onNewWant received layout import uri', LOG_DOMAIN_LAUNCH);
    }
    this.consumeNotificationWant(want);
  }

  /**
   * 点击系统通知回到应用（M5）。
   *
   * `AppNotifier` 构造的 WantAgent 里带了 `amclSessionKey`，这里解析出来写进
   * AppStorage —— 与活动记录「查看详情」、消息中心点击**共用同一条回流通道**，
   * 由 `Index` 的 @Watch 消费后打开对应会话的错误 Sheet。
   */
  private consumeNotificationWant(want: Want): void {
    try {
      let params = want.parameters;
      if (params === undefined) return;
      let raw = params['amclSessionKey'];
      if (typeof raw !== 'string' || (raw as string).length === 0) return;
      let key = Number.parseInt(raw as string, 10);
      if (Number.isNaN(key) || key <= 0) return;
      AppStorage.setOrCreate<number>('amcl_open_error_sheet_session', key);
      AppLogger.info(TAG, 'notification tap → open error sheet key=' + key, LOG_DOMAIN_LAUNCH);
    } catch (e) {
      AppLogger.warn(TAG, 'consumeNotificationWant failed', e, LOG_DOMAIN_LAUNCH);
    }
  }

  private consumeDesktopLaunchWant(want: Want): void {
    const desktopError = want.parameters?.['desktopLaunchError'];
    if (typeof desktopError === 'string' && desktopError.length > 0) {
      AppStorage.setOrCreate<string>('desktopLaunchError', desktopError);
    }
  }

  /** 从 viewData Want 取文件 uri（「打开方式」单文件走 want.uri）。 */
  private extractImportUri(want: Want): string {
    if (!want) return '';
    if (want.uri !== undefined && want.uri !== null && want.uri.length > 0) return want.uri;
    return '';
  }

  /**
   * 首页任务入口开放前清理前一进程的 Forge 沙箱。真实异步 FileIO 让每次目录/文件操作
   * 都能让出 UI 线程；不再用 setTimeout 包裹同步递归。只枚举本轮启动前已存在的子目录，
   * 跳过符号链接和启动后更新的目录，所有路径限定在私有 sandbox 根下，失败保留原件。
   */
  private async cleanupOrphanSandboxes(): Promise<void> {
    const sandboxRoot: string = this.context.filesDir + '/forge-install-sandbox';
    try {
      const rootStat = await fs.lstat(sandboxRoot);
      if (!rootStat.isDirectory() || rootStat.isSymbolicLink()) return;
      const names: string[] = await fs.listFile(sandboxRoot);
      for (const name of names) {
        if (name.length === 0 || name === '.' || name === '..' || name.includes('/') || name.includes('\\')) continue;
        const directory: string = sandboxRoot + '/' + name;
        try {
          const stat = await fs.lstat(directory);
          if (!stat.isDirectory() || stat.isSymbolicLink() || stat.mtime >= FORGE_SANDBOX_PROCESS_CUTOFF) continue;
          await this.removeSandboxTree_(directory);
        } catch (error) {
          AppLogger.warn(TAG, 'Old Forge sandbox retained after cleanup failure', error, LOG_DOMAIN_LAUNCH);
        }
      }
    } catch (_) { /* 首次运行没有沙箱；可选清理失败不阻止首页。 */ }
  }

  /** 只接受上面校验出的私有路径；lstat 不追踪链接，叶节点异步删除。 */
  private async removeSandboxTree_(directory: string): Promise<void> {
    for (const name of await fs.listFile(directory)) {
      if (name === '.' || name === '..' || name.includes('/') || name.includes('\\')) continue;
      const path: string = directory + '/' + name;
      const stat = await fs.lstat(path);
      if (stat.isDirectory() && !stat.isSymbolicLink()) await this.removeSandboxTree_(path);
      else await fs.unlink(path);
    }
    await fs.rmdir(directory);
  }

  onDestroy(): void {
    this.contentWindow_?.retire();
    this.contentWindow_ = undefined;
    ProductQa.detach(this.context);
    getTaskActivityOwner().setForeground(false);
    ModAudioRuntime.detach();
    LauncherStartupRuntime.detach();
    // 同进程游戏的运行资源归会话；无游戏宿主时空操作，不触碰管理侧的 JVM/下载寿命。
    stopGameSession('entry-ability-destroy');
    if (DistributionPolicy.allowSideloadUpdates()) SideloadUpdateService.get(this.context).setAbilityForeground(false);
    try {
      testNapi.setOhosFrameRateForeground(FRAME_RATE_FOREGROUND_SOURCE_ENTRY, false);
    } catch (e) { /* 老 native 兼容 */ }
    // DownloadEngine is process-owned. Ability/env recreation must only detach this env's
    // TSFN bridges; shutting the singleton down here is permanent and would make the next
    // Ability unable to create downloads in the same process.
    this.downloadEngine_ = null;
    setDownloadNativeEngine(null);
    try {
      testNapi.downloadDetachCallbacks();
    } catch (e) {
      AppLogger.warn(TAG, 'download callback detach failed', e as Object, LOG_DOMAIN_LAUNCH);
    }

    // writer与下载引擎、活动owner同属进程。Ability销毁只刷出生命周期边沿，不能关闭
    // 仍在下载/导出或补写的scope；正常进程退出由Native退出hook drain并join，重建Ability复用writer。
    AppLogger.info(TAG, 'Ability onDestroy (download callbacks detached; process engine retained)', LOG_DOMAIN_LAUNCH);
    AppLogger.flush();
  }

  // 每次内容装载单独持有身份。替换或销毁先唤醒旧等待者，不能让旧回调接管新窗。
  private contentWindow_: GameContentWindow | undefined = undefined;

  onWindowStageCreate(windowStage: window.WindowStage): void {
    AppLogger.info(TAG, 'Ability onWindowStageCreate', LOG_DOMAIN_LAUNCH);

    this.contentWindow_?.retire();
    const storage = new LocalStorage();
    const content = new GameContentWindow(storage);
    this.contentWindow_ = content;
    try {
      windowStage.loadContent('pages/Index', storage, (err) => {
        if (!content.current()) return;
        if (err.code) {
          content.retire();
          AppLogger.error(TAG, 'Failed to load the content', err as Object, LOG_DOMAIN_LAUNCH);
          return;
        }
        AppLogger.info(TAG, 'Succeeded in loading the content.', LOG_DOMAIN_LAUNCH);
        try {
          this.windowClass = windowStage.getMainWindowSync();
          content.publish(this.windowClass);
        } catch (error) {
          content.retire();
          AppLogger.error(TAG, 'Main window unavailable after content load', error as Object, LOG_DOMAIN_LAUNCH);
          return;
        }

        // 沉浸式全屏
        this.windowClass.setWindowLayoutFullScreen(true);

        // 2026-05-23 API NEXT 迁移：UIAbility 里没有 this.getUIContext()，
        // 改走 windowClass.getUIContext().px2vp(...)（旧的全局 px2vp 已弃用）。
        let uiContext = this.windowClass.getUIContext();
        // 各弹窗和 Sheet 共享实时窗口高度；旋转、分屏和桌面缩窗时同步更新。
        this.windowClass.on('windowSizeChange', this.updateWindowSize);
        // 旋转时尺寸和挖孔区域不保证同时回调。特别是左右翻转，窗口大小可能完全不变。
        this.refreshLauncherInsets_();
        try {
          this.windowClass.on('avoidAreaChange', this.updateLauncherInsets_);
        } catch (error) {
          AppLogger.warn(TAG, 'Failed to observe launcher avoid areas', error as Object, LOG_DOMAIN_LAUNCH);
        }
        // 2026-05-23：屏幕高度（vp）也缓存进来，给 SheetSizes 这种非组件工具函数读，
        // 让它们不必再调已弃用的全局 px2vp（display API 在工具函数里没有 UIContext）。
        try {
          let winRect = this.windowClass.getWindowProperties().windowRect;
          // 首次窄窗口/分屏启动也发布真实宽度；不能等 resize 事件后才纠正更新弹窗外框。
          AppStorage.setOrCreate<number>('screenWidthVp', uiContext.px2vp(winRect.width));
          AppStorage.setOrCreate<number>('screenHeightVp', uiContext.px2vp(winRect.height));
        } catch (e) {
          AppLogger.warn(TAG, 'Failed to cache screenHeightVp', e as Object, LOG_DOMAIN_LAUNCH);
        }

        // product seam：phone/tablet 跟随系统旋转锁；2in1 不调用平台明确标为
        // unavailable 的方向 API，交给桌面窗口管理器。
        ProductLauncherWindowChrome.applyInitial(this.windowClass).catch((e: Error) => {
          AppLogger.warn(TAG, 'Failed to set orientation', e as Object, LOG_DOMAIN_LAUNCH);
        })
      });
    } catch (error) {
      content.retire();
      throw error as Error;
    }
  }

  onWindowStageDestroy(): void {
    this.contentWindow_?.retire();
    this.contentWindow_ = undefined;
    this.windowClass?.off('windowSizeChange', this.updateWindowSize);
    try { this.windowClass?.off('avoidAreaChange', this.updateLauncherInsets_); }
    catch (error) { AppLogger.warn(TAG, 'Failed to release avoid area listener', error as Object, LOG_DOMAIN_LAUNCH); }
    this.windowClass = null;
    AppLogger.info(TAG, 'Ability onWindowStageDestroy', LOG_DOMAIN_LAUNCH);
  }

  private updateWindowSize = (size: window.Size): void => {
    if (this.windowClass === null) return;
    const ui = this.windowClass.getUIContext();
    AppStorage.setOrCreate<number>('screenHeightVp', ui.px2vp(size.height));
    AppStorage.setOrCreate<number>('screenWidthVp', ui.px2vp(size.width));
    this.refreshLauncherInsets_();
  };

  /** 键盘由系统 Sheet 或当前输入区避让，不把临时键盘高度计入窗口方向和安全区。 */
  private updateLauncherInsets_ = (change: window.AvoidAreaOptions): void => {
    if (change.type === window.AvoidAreaType.TYPE_SYSTEM || change.type === window.AvoidAreaType.TYPE_CUTOUT ||
      change.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) this.refreshLauncherInsets_();
  };

  /** 系统栏与挖孔可能指向同一块区域，按边取最大值而不重复叠加。 */
  private refreshLauncherInsets_(): void {
    const win = this.windowClass;
    if (win === null) return;
    try {
      const ui = win.getUIContext();
      const system = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const indicator = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      AppStorage.setOrCreate<number>('topRectHeight', ui.px2vp(system.topRect.height));
      AppStorage.setOrCreate<number>('bottomRectHeight', ui.px2vp(indicator.bottomRect.height));
      const cutout = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
      AppStorage.setOrCreate<number>('leftRectWidth', ui.px2vp(Math.max(system.leftRect.width,
        cutout.leftRect.width, indicator.leftRect.width)));
      AppStorage.setOrCreate<number>('rightRectWidth', ui.px2vp(Math.max(system.rightRect.width,
        cutout.rightRect.width, indicator.rightRect.width)));
    } catch (error) {
      AppLogger.warn(TAG, 'Failed to refresh launcher avoid areas', error as Object, LOG_DOMAIN_LAUNCH);
    }
  }

  onForeground(): void {
    // 前台wake与退避timer共享一个补写事务；日志坏盘不在后台常驻轮询。
    getTaskActivityOwner().setForeground(true);
    ModAudioRuntime.setForeground(true);
    // 平板隔离仍是触控窗口；恢复取决于实际进程边界，不能再以 desktopWindow 排除平板。
    try {
      if (ProductInputProfile.selection().isolatedGameProcess) this.recoverExitedGameSessions_();
    } catch (e) { AppLogger.warn(TAG, 'Game process recovery unavailable', e, LOG_DOMAIN_LAUNCH); }
    AppLogger.info(TAG, 'Ability onForeground', LOG_DOMAIN_LAUNCH);
    try {
      testNapi.setOhosFrameRateForeground(FRAME_RATE_FOREGROUND_SOURCE_ENTRY, true);
    } catch (e) { /* 老 native 兼容 */ }
    // Native先收到真实前台事实，再让本进程页面runtime重新评估capture/输入准入。
    // 手机/共用进程平板不保证另有page-show/onFocus；独立游戏进程在此没有注册端。
    getInputSourceRegistry().notifyAbilityForeground();
    // M5：消息投递按前后台分流（前台=灵动弹窗，后台=系统通知），见 AppNotifier。
    AppStorage.setOrCreate<boolean>('appInForeground', true);
    if (DistributionPolicy.allowSideloadUpdates()) SideloadUpdateService.get(this.context).setAbilityForeground(true);
  }

  /**
   * 仅在游戏锁明确空闲时发布恢复候选；活跃或不可确认时既不消费 marker，也不扫描退出文件。
   * 两个进程共用活动主键，恢复服务通过持久待办逐局提交；Index只应用已提交的展示结果。
   * 原生记录始终保留。无新退出/平台发布的普通前台不会重新枚举所有旧journal或全部账本。
   */
  private recoverExitedGameSessions_(): void {
    try {
      if (testNapi.desktopGameProcessState(this.context.filesDir, 0) !== 0) return;
      // 布局与日志终态分别恢复；owner store 有真实编辑草稿时只延后，journal 不会被删除。
      GameLayoutJournal.importPending(this.context).then((result: GameLayoutImportReport): void => {
        if (result.imported > 0) AppLogger.info(TAG, `已同步 ${result.imported} 份游戏布局提交`, LOG_DOMAIN_LAUNCH);
        if (result.conflicts.length > 0) {
          AppStorage.setOrCreate<string>('gameLayoutSyncNotice', '布局存在同时修改，已保留双方方案，请在布局管理中查看。');
        }
        if (result.deferred) AppLogger.info(TAG, '布局编辑事务仍活跃，游戏布局同步已延后', LOG_DOMAIN_LAUNCH);
      }).catch((error: Error) => {
        AppLogger.warn(TAG, '游戏布局导入失败，提交原文保留，下一次启动前重试', error, LOG_DOMAIN_LAUNCH);
        AppStorage.setOrCreate<string>('gameLayoutSyncNotice', '游戏布局暂未同步，提交记录已保留；请稍后重试启动。');
      });
      SessionRecoveryRuntime.wake(this.context, this.pendingUpdateRecoveryIds_).catch((error: Error): void => {
        AppLogger.warn(TAG, 'Game session recovery deferred; journals and durable work retained', error, LOG_DOMAIN_LAUNCH);
      });
    } catch (e) {
      // 包括锁查询错误：未知不能当空闲；下一次前台或冷启动仍可从保留原文恢复。
      AppLogger.warn(TAG, 'Game session recovery deferred', e, LOG_DOMAIN_LAUNCH);
    }
  }

  onBackground(): void {
    MessageLifecycle.left(Date.now());
    getTaskActivityOwner().setForeground(false);
    ModAudioRuntime.setForeground(false);
    // 后台期间系统可能不再派发触摸 UP/CANCEL；与 GameAbility 保持同一取消边界。
    // 三端平级：先经注册表对每个已注册端各说一次，再 native 兜底。
    // 启动器进程通常没有端注册（游戏页面不在这里），此时 releaseAllEnds 是空转 ——
    // 但同一个进程里也可能存在已注册的端（单进程形态），所以这个边界必须一致处理。
    // 共享进程的手柄采集也经过后台边界。只清焦点，保留本局已发布给游戏的设备连接。
    try { testNapi.desktopGamepadFocus(false); } catch (error) {
      AppLogger.warn(TAG, 'Gamepad background reset failed', error as Error, LOG_DOMAIN_LAUNCH);
    }
    getInputSourceRegistry().releaseAllEnds('entry-ability-background');
    try { testNapi.cancelAllInput(2); } catch (e) { /* 老 native 兼容 */ }
    try {
      testNapi.setOhosFrameRateForeground(FRAME_RATE_FOREGROUND_SOURCE_ENTRY, false);
    } catch (e) { /* 老 native 兼容 */ }
    // M5：切后台后产生的消息改走系统通知，见 AppNotifier 的分流表。
    AppStorage.setOrCreate<boolean>('appInForeground', false);
    if (DistributionPolicy.allowSideloadUpdates()) SideloadUpdateService.get(this.context).setAbilityForeground(false);
    AppLogger.info(TAG, 'Ability onBackground', LOG_DOMAIN_LAUNCH);
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    const currentColorMode: ConfigurationConstant.ColorMode | undefined = AppStorage.get('currentColorMode');
    if (this.windowClass && currentColorMode !== newConfig.colorMode) {
      AppStorage.setOrCreate<ConfigurationConstant.ColorMode>('currentColorMode', newConfig.colorMode);
      const isDark: boolean =
        newConfig.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK
      ProductLauncherWindowChrome.applyTheme(this.windowClass, isDark).catch((e: Error) => {
        AppLogger.warn(TAG, 'setWindowSystemBarProperties failed', e as Object, LOG_DOMAIN_LAUNCH);
      })
    }
  }
}
