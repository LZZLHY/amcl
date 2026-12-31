import { GameContentWindow } from '../window/GameContentWindow';
import { getDesktopSystemBridge } from '../window/DesktopSystemBridge';
import { ProductQaGame } from 'entry/ProductQaGame';
/** 游戏UI与JVM共享经过PID/锁核验的私有进程；初始化失败必须先回传并落盘，再关闭。 */
import { initializeGameProcess, initializeGameProcessLogging } from '../runtime/ProcessRuntime';
import { stopGameSession, requestExistingGameSessionExit } from '../runtime/GameSessionHost';
import { ModAudioRuntime } from '../runtime/ModAudioRuntime';
import { GameDialogRuntime } from '../runtime/GameDialogRuntime';
import { PlatformDfxWatcher } from '../runtime/PlatformDfxWatcher';
import { DesktopLaunchSnapshot } from '../runtime/DesktopLaunchSnapshot';
import { GraphicsRecoveryStore } from '../runtime/GraphicsRecoveryStore';
import { common } from '@kit.AbilityKit';
import { AbilityConstant, UIAbility, Want, Configuration } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { AppLogger } from 'commons';
import { LedgerBeginMeta } from 'commons';
import { ActivityCategory } from 'feature_core';
import { LogTags } from 'commons';
import { LOG_DOMAIN_LAUNCH } from 'commons';
import { getInputDeviceMonitor } from 'gamecontrol';
import { getInputSourceRegistry } from 'gamecontrol';
import testNapi from 'libentry.so';

const TAG = LogTags.GAME_ABILITY;
const FRAME_RATE_FOREGROUND_SOURCE_GAME: number = 2;

export default class GameAbility extends UIAbility {
  /** 独立游戏进程仅发布显示模式；UI自行解析启动快照中的应用偏好，不改变输入身份。 */
  onConfigurationUpdate(newConfig: Configuration): void {
    if (typeof newConfig.colorMode === 'number') {
      AppStorage.setOrCreate<number>('currentColorMode', newConfig.colorMode);
    }
  }

  private isolated: boolean = false;
  // 隔离成立只授予进程退出权限，不等于快照/运行时初始化成功。窗口必须单独检查ready，
  // 避免失败后等待回传期间又加载页面，触发第二次启动或未初始化的HAR访问。
  private startupReady: boolean = false;
  private closeWindowObservation_: (() => void) | undefined = undefined;
  private startupFailurePending: boolean = false;
  private startupStage: string = 'isolation';
  /** onCreate不能返回Promise；窗口和初始化共用本轮任务，销毁使旧世代只能保留原件。 */
  private startupTask: Promise<void> | undefined = undefined;
  private startupGeneration: number = 0;
  private windowGeneration: number = 0;
  private destroyed: boolean = false;
  /** 前台通知可先于异步scope基线；attach会复位音频状态，完成后须补回真实Ability资格。 */
  private abilityForeground: boolean = false;

  /** 生命周期同步部分只核验和准备本局状态；失败回传由独立异步方法按顺序收尾。 */
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    const generation: number = ++this.startupGeneration;
    this.destroyed = false;
    // 独立游戏进程可以先冷启动；下载/processor准入前固定自己的可信files根，不启动HDC。
    this.startupTask = (async (): Promise<void> => { try {
      if (!testNapi.configureSideloadInstallRoot(this.context.filesDir)) throw new Error('无法固定游戏文件事务保护目录');
    } catch (error) { this.failStartup_('无法建立游戏文件保护，请重新打开启动器。', error); return; }
    const parentPid: number = (want.parameters?.['parentPid'] as number) ?? 0;
    let isolationState: number = -1;
    try {
      if (parentPid > 0) isolationState = testNapi.desktopGameProcessState(this.context.filesDir, parentPid);
    } catch (error) {
      this.failStartup_('无法核验独立游戏进程，请重新启动应用。', error);
      return;
    }
    if (isolationState !== 1) {
      this.failStartup_('无法创建独立游戏进程，请重新启动应用。',
        new Error('isolation state=' + isolationState + ' parentPid=' + parentPid));
      return;
    }
    this.isolated = true;
    initializeGameProcessLogging(this.context);
    this.checkpointStartup_('process-create');
    try {
      // 桌面独立游戏进程也订阅平台事件；不同进程各自只写 pending，
      // 账本归属仍由启动器侧冷启动统一合并。
      PlatformDfxWatcher.start(this.context.filesDir, 'game');
      const activityId: number = (want.parameters?.['activityId'] as number) ?? 0;
      const version: string = (want.parameters?.['mcVersion'] as string) ?? 'unknown';
      const launchMeta: LedgerBeginMeta = {
        category: ActivityCategory.LAUNCH, title: version, gameVersionId: version,
        mcDir: (want.parameters?.['mcDir'] as string) ?? '',
        gameDir: (want.parameters?.['gameDir'] as string) ?? '',
        jdk: (want.parameters?.['jdkVersion'] as string) ?? '',
        appFilesDir: this.context.getApplicationContext().filesDir,
      };
      this.checkpointStartup_('snapshot');
      DesktopLaunchSnapshot.consume(this.context, (want.parameters?.['snapshotId'] as string) ?? '',
        (want.parameters?.['accountSnapshot'] as string) ?? '', parentPid, activityId, testNapi.desktopProcessId(), version);
      // 本进程没有EntryAbility的颜色发布者；只在私有快照核验后补初始显示配置。
      // 不建立输入来源、不发布布局，显示通知失败也不能改变启动准入结论。
      try { this.onConfigurationUpdate(this.context.config); } catch (_) { /* 兼容缺少配置的显示环境。 */ }
      // 只在私有启动快照验证成功后承认恢复票据；Want 本身不能指定任意后端重试。
      const recoveryId: string = (want.parameters?.['snapshotId'] as string) ?? '';
      const recovery = GraphicsRecoveryStore.ticket(this.context.filesDir, recoveryId);
      if (recovery !== undefined && recovery.parentPid === parentPid && recovery.activityId === activityId
        && recovery.version === version && Date.now() - recovery.createdAt <= 300000) {
        AppStorage.setOrCreate<string>('graphicsRecoveryId', recoveryId);
      } else {
        AppStorage.setOrCreate<string>('graphicsRecoveryId', '');
      }
      // 快照安装后才允许读取游戏配置；日志已在验证快照前开启，失败不会落入无文件窗口。
      this.checkpointStartup_('runtime-init');
      await initializeGameProcess(this.context, activityId, launchMeta,
        (): boolean => !this.destroyed && generation === this.startupGeneration && !this.startupFailurePending);
      // async work不可强行撤销已完成的磁盘提交；仅撤销后续运行时/页面准入，不回写旧状态。
      if (this.destroyed || generation !== this.startupGeneration || this.startupFailurePending) return;
      if (this.abilityForeground) ModAudioRuntime.setForeground(true);
      if (activityId > 0) {
        try { testNapi.amclLedgerSetLaunchActivity(activityId); }
        catch (e) { AppLogger.debug(TAG, 'Launch activity bridge unavailable; native banner uses time identity', LOG_DOMAIN_LAUNCH); }
      }
      this.checkpointStartup_('page-params');
      AppStorage.setOrCreate<boolean>('desktopGameProcess', true);
      AppLogger.info(TAG, 'Desktop game process parent=' + parentPid + ' pid=' + testNapi.desktopProcessId(), LOG_DOMAIN_LAUNCH);
      // GameAbility 可能在 EntryAbility 的 WindowStage 已销毁后继续运行。监听由进程
      // 单例幂等持有，确保独立游戏窗口仍能收到带 deviceId 的热插拔事件。
      getInputDeviceMonitor().ensureStarted();
      // 将 want 参数存到 AppStorage，供 McGamePage 读取
      let params = want.parameters
      // 关键参数缺失标记：让 McGamePage 显示 "请通过启动器进入" 的友好提示，
      // 而不是用默认值悄悄进入"1.20.4 但实际未安装"导致 LaunchProfileBuilder 失败的迷惑链路。
      let hasFilesDir = false
      let hasMcDir = false
      let hasMcVersion = false
      if (params) {
        let filesDir = (params['filesDir'] as string) || ''
        let mcDir = (params['mcDir'] as string) || ''
        let mcVersion = (params['mcVersion'] as string) || ''
        hasFilesDir = filesDir.length > 0
        hasMcDir = mcDir.length > 0
        hasMcVersion = mcVersion.length > 0
        AppStorage.setOrCreate('mcFilesDir', filesDir)
        AppStorage.setOrCreate('mcDir', mcDir)
        // mcGameDir：版本隔离时为 .minecraft/versions/<ver>/，否则等于 mcDir。
        // McGamePage 读取键名是 'mcGameDir'，Index.launchMC 传过来的 want key 是 'gameDir'，
        // 此处做 key 名映射；漏写会导致版本隔离失效（gameDir 退化到 mcDir 根目录）。
        AppStorage.setOrCreate('mcGameDir', (params['gameDir'] as string) || '')
        // 注意：mcVersion 不再 fallback 到 '1.20.4'。空值传到 McGamePage 让它正确报错。
        AppStorage.setOrCreate('mcVersion', mcVersion)
        AppStorage.setOrCreate('mcXmx', params['mcXmx'] as number || 0)
        AppStorage.setOrCreate('jdkVersion', params['jdkVersion'] as string || '17')
        AppStorage.setOrCreate('mcLaunchActivityId', (params['activityId'] as number) || 0)
      }
      // 用 AppStorage 给 McGamePage 一个明确信号：本次启动是否经过 Index 派发。
      // McGamePage 检测到 false 时显示「请通过启动器首页进入游戏」按钮回退。
      AppStorage.setOrCreate('gameAbilityHasValidParams', hasFilesDir && hasMcDir && hasMcVersion)
      this.startupReady = true;
      // 原快照及进程运行时初始化均已成功；普通启动未携带观测身份时此处不读文件。
      this.closeWindowObservation_=ProductQaGame.armPrivate(this.context,want,activityId,version);
      this.checkpointStartup_('ready');
    } catch (error) {
      if (!this.destroyed && generation === this.startupGeneration)
        await this.failStartup_('游戏进程初始化失败，请查看启动日志。', error);
    } })().catch(async (error: Error): Promise<void> => {
      // 初期隔离/日志等同步边界若意外抛错，也归入同一启动任务；不能留下无人观察的rejection。
      if (!this.destroyed && generation === this.startupGeneration)
        await this.failStartup_('游戏进程初始化失败，请查看启动日志。', error);
    });
  }

  /** 仅记录固定阶段及进程身份，不输出Want中的账号/凭据；在下一个高风险边界前刷盘。 */
  private checkpointStartup_(stage: string): void {
    this.startupStage = stage;
    AppLogger.info(TAG, 'Game startup stage=' + stage + ' pid=' + testNapi.desktopProcessId(), LOG_DOMAIN_LAUNCH);
    AppLogger.flush();
  }

  /**
   * 只收尾第一次启动失败。startAbility完成/失败之后才能terminateSelf：后者可触发
   * onDestroy中的进程退出，旧的并发调用会使尚未完成的错误回传随进程一起丢失。
   * 回传本身失败也要记录并关闭；不重试、不降级到启动器进程运行游戏。
   */
  private async failStartup_(message: string, error: Object): Promise<void> {
    if (this.startupFailurePending) return;
    this.startupFailurePending = true;
    this.startupReady = false;
    this.startupGeneration++;
    this.windowGeneration++;
    AppLogger.error(TAG, 'Game startup failed stage=' + this.startupStage, error, LOG_DOMAIN_LAUNCH);
    AppLogger.flush();
    const failureWant: Want = { bundleName: this.context.applicationInfo.name, abilityName: 'EntryAbility',
      parameters: { 'desktopLaunchError': message + '（阶段：' + this.startupStage + '）' } };
    try {
      await this.context.startAbility(failureWant);
    } catch (reportError) {
      AppLogger.error(TAG, 'Cannot report game startup failure', reportError, LOG_DOMAIN_LAUNCH);
    }
    AppLogger.flush();
    try {
      await this.context.terminateSelf();
    } catch (closeError) {
      AppLogger.error(TAG, 'Cannot close failed game window', closeError, LOG_DOMAIN_LAUNCH);
      AppLogger.flush();
    }
  }

  onNewWant(_want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    AppLogger.info(TAG, 'Existing game session focused; launch parameters retained', LOG_DOMAIN_LAUNCH);
  }

  onDestroy(): void {
    this.contentWindow_?.retire();
    this.contentWindow_ = undefined;
    if (this.closeWindowObservation_!==undefined) { this.closeWindowObservation_(); this.closeWindowObservation_=undefined; }
    // 先解除同步Java等待；窗口销毁和Host停止重复到达也只能取消原代次。
    try { GameDialogRuntime.detach(); }
    catch (error) { AppLogger.warn(TAG, 'Game dialog retirement failed; continuing destroy', error, LOG_DOMAIN_LAUNCH); }
    this.destroyed = true;
    this.abilityForeground = false;
    this.startupReady = false;
    this.startupGeneration++;
    this.windowGeneration++;
    if (this.isolated) ModAudioRuntime.detach();
    if (!this.isolated) return;
    // 销毁时同时撤销焦点与游戏查询资格。该边缘失败也须继续执行桌面桥与输入清理。
    try {
      testNapi.desktopGamepadFocus(false, false);
    } catch (e) {
      AppLogger.warn(TAG, 'Desktop gamepad focus reset failed; continuing destroy release', e, LOG_DOMAIN_LAUNCH);
    }
    getDesktopSystemBridge().stop();
    // Ability 销毁不保证页面/surface 回调顺序；统一 cancel 是幂等的，多层调用只会让 ledger 保持为空。
    //
    // 三端平级：`cancelAllInput` 只能触达 native 状态。手柄端的状态机整体在 ArkTS，
    // 触控端也有一份 ArkTS 兼容态，这个边界此前对它们**零覆盖**。走注册表就能对每个
    // 已注册端各说一次，且不需要在 Ability 里去拿页面的私有字段。
    // 顺序纪律：先各端自释放，再 native 兜底（见 InputSourceRegistry.ets）。
    if (!stopGameSession('game-ability-destroy')) {
      // 页面尚未装配宿主的启动失败仍要沿原端口结束；不为清理创建虚假的会话。
      getInputSourceRegistry().releaseAllEnds('game-ability-destroy')
      try { testNapi.cancelAllInput(4) } catch (e) { /* 老 native 兼容 */ }
    }
    try {
      testNapi.setOhosFrameRateForeground(FRAME_RATE_FOREGROUND_SOURCE_GAME, false)
    } catch (e) { /* 老 native 兼容 */ }
    try {
      AppLogger.info(TAG, 'onDestroy', LOG_DOMAIN_LAUNCH);
      AppLogger.flush();
    } catch (_) { /* 日志失败不能跳过原游戏会话清理和Native退出兜底。 */ }
    if (this.isolated) {
      // 正常requestExit可能正在等待纹理监听/窗口/IME的原Promise；销毁只能加入同一个
      // 有界事务，不能抢先ACK杀死这些回调。冷启动失败没有Host时仍沿原Native直接退出。
      const exiting: Promise<void> | undefined = requestExistingGameSessionExit();
      if (exiting === undefined) testNapi.mcForceExit();
      else exiting.catch((error: Error): void => {
        try { AppLogger.warn(TAG, 'Game session exit transaction failed', error, LOG_DOMAIN_LAUNCH); } catch (_) {}
      });
    }
  }

  // 每次内容装载单独持有身份。替换或销毁先唤醒旧等待者，不能让旧回调接管新窗。
  private contentWindow_: GameContentWindow | undefined = undefined;

  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.contentWindow_?.retire();
    this.contentWindow_ = undefined;
    const windowGeneration: number = ++this.windowGeneration;
    const startupGeneration: number = this.startupGeneration;
    const task: Promise<void> | undefined = this.startupTask;
    if (!this.isolated || this.destroyed || this.startupFailurePending || task === undefined) return;
    // WindowStage可以先于开账Promise完成；等待同一个onCreate任务，不能按当时ready=false丢掉窗口。
    task.then((): void => {
      if (this.destroyed || windowGeneration !== this.windowGeneration || startupGeneration !== this.startupGeneration
        || !this.startupReady || this.startupFailurePending) return;
      this.checkpointStartup_('load-content');
      // 同步抛错和异步回调错误共享原回传协议；已销毁/替换窗口的旧回调不再改变启动状态。
      const storage = new LocalStorage();
      const content = new GameContentWindow(storage);
      this.contentWindow_ = content;
      try {
        windowStage.loadContent('pages/McGamePage', storage, (err) => {
          if (this.destroyed || windowGeneration !== this.windowGeneration || startupGeneration !== this.startupGeneration) return;
          if (!content.current()) return;
          if (err.code || this.startupFailurePending) {
            content.retire();
            if (!this.startupFailurePending) this.failStartup_('游戏页面加载失败，请查看启动日志。', err);
            return;
          }
          try {
            content.publish(windowStage.getMainWindowSync());
          } catch (error) {
            content.retire();
            this.failStartup_('无法取得本次游戏窗口，请查看启动日志。', error);
            return;
          }
          this.checkpointStartup_('page-loaded');
        });
      } catch (error) {
        content.retire();
        if (this.contentWindow_ !== content) return;
        this.failStartup_('游戏页面加载失败，请查看启动日志。', error);
      }
    }).catch((error: Error): void => {
      if (!this.destroyed && windowGeneration === this.windowGeneration && startupGeneration === this.startupGeneration)
        this.failStartup_('游戏进程初始化失败，请查看启动日志。', error);
    });
  }

  onWindowStageDestroy(): void {
    this.contentWindow_?.retire();
    this.contentWindow_ = undefined;
    try { GameDialogRuntime.detach(); }
    catch (error) { AppLogger.warn(TAG, 'Game dialog window retirement failed', error, LOG_DOMAIN_LAUNCH); }
    this.windowGeneration++;
    getDesktopSystemBridge().stop();
    AppLogger.info(TAG, 'onWindowStageDestroy', LOG_DOMAIN_LAUNCH);
  }

  onForeground(): void {
    this.abilityForeground = true;
    if (this.isolated) ModAudioRuntime.setForeground(true);
    try {
      testNapi.setOhosFrameRateForeground(FRAME_RATE_FOREGROUND_SOURCE_GAME, true)
    } catch (e) { /* 老 native 兼容 */ }
    // 页面未重建且组件焦点未改变时也必须解除Ability后台限制；不改写真实焦点。
    getInputSourceRegistry().notifyAbilityForeground()
    AppLogger.info(TAG, 'onForeground', LOG_DOMAIN_LAUNCH);
  }

  onBackground(): void {
    this.abilityForeground = false;
    // 帧率前台位必须在隔离判断之前撤销：非隔离形态下面板与 XComponent 仍在，
    // 漏掉会让选定的固定帧率在后台继续投票。
    try {
      testNapi.setOhosFrameRateForeground(FRAME_RATE_FOREGROUND_SOURCE_GAME, false)
    } catch (e) { /* 老 native 兼容 */ }
    if (!this.isolated) return;
    ModAudioRuntime.setForeground(false);
    // 同 onDestroy：焦点撤销失败只记录，下面的三端释放与 native 兜底必须照常执行。
    try {
      testNapi.desktopGamepadFocus(false);
    } catch (e) {
      AppLogger.warn(TAG, 'Desktop gamepad focus reset failed; continuing background release', e, LOG_DOMAIN_LAUNCH);
    }
    // 后台期间系统可能不再派发触摸 UP/CANCEL，必须在 Ability 边界同步释放所有持续输出。
    // 同 onDestroy：先对三端各说一次，再 native 兜底。
    getInputSourceRegistry().releaseAllEnds('game-ability-background')
    try { testNapi.cancelAllInput(2) } catch (e) { /* 老 native 兼容 */ }
    AppLogger.info(TAG, 'onBackground', LOG_DOMAIN_LAUNCH);
  }
}
