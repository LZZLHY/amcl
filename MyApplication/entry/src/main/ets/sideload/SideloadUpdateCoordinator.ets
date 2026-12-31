/**
 * 主包自更新事务：下载与原始摘要验证→手机内重签/验签→完整HDC派发→新进程身份确认。
 * 只使用已授权调试连接和兼容的用户材料，不自动卸载，也不从旧进程Promise判定安装成功。
 */
import { common, bundleManager } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { deviceInfo } from '@kit.BasicServicesKit';
import { DownloadManager, DownloadTaskView, DownloadFileSpec, DownloadTaskRegistry, UnifiedTaskView } from 'feature_core';
import { DiagnosticPolicy, LedgerState, AppLogger, LOG_DOMAIN_DOWNLOAD, AppUpdateBinding, AppUpdateCompletionEvent, AppUpdateSuperseder } from 'commons';
import { SideloadUpdateAsset, SideloadUpdateTransaction, SideloadUpdateCompletion, SideloadUpdatePhase, SideloadTransactionPolicy, AppUpdatePolicy } from 'update';
import testNapi from 'libentry.so';
// 必须使用产品源集别名，直接相对引用main会把default身份带入sideload/store/desktop。
import { ProductBuildProfile } from 'entry/ProductBuildProfile';
import { SigningVault } from './SigningVault';
import { SideloadFiles } from './SideloadFiles';
import { SideloadConnection } from './SideloadConnection';
import { DeveloperAuthSession, DeveloperAuthState } from './DeveloperAuthSession';
import { SideloadTransactionRepository } from './SideloadTransactionRepository';
import { SideloadUpdatePageParams } from './SideloadUpdatePromptPolicy';
import { SideloadUpdateSnapshot } from './SideloadUpdateSnapshot';
import { GitHubUpdateAssetResolver, UpdateManifest, UpdateChecker, AppArtifactReceiptResolver } from 'update';
import { PreferenceManager } from 'feature_system';
import { RuntimeAppDependency } from 'launch';
import { NativeSigning } from './NativeSigning';
import { PrivateUpdateTrial } from './PrivateUpdateTrial';
import { AppJdkUpdatePlanRuntime, AppJdkUpdateTarget } from '../runtime/AppJdkUpdatePlanRuntime';
import { formatBytes } from 'commons';
import { parseAppRuntimeRequirements } from 'commons';
import { DeveloperSigningService } from './DeveloperSigningService';
import { SigningPreparationError, SigningPreparationIssue } from './SigningPreparationError';
import { UpdateInstallGate } from './UpdateInstallGate';
import { InstallFence } from './InstallFence';
import { SideloadInstallExecutor, InstallExecutionIdentity, InstallExecutionObservation, InstallExecutionGuards, InstallExecutionError } from './SideloadInstallExecutor';
import { SideloadDownloadSources, SideloadDownloadSource } from './SideloadDownloadSources';
import { SideloadUpdateActivity } from './SideloadUpdateActivity';
import { SideloadDownloadTask } from './SideloadDownloadTask';

/** 每次原生签名绑定已经核实的原件、实际平台和当前安装身份。 */
interface SigningJob {
  sha256: string; bundleName: string; versionCode: number; versionName: string; product: string; apiVersion: number;
  sourceRevision: string; trial: boolean; appId: string; appIdentifier: string; deviceUdid?: string; deviceType: string;
}

// 只保留上次失败涉及的安装目标和本地批次。证书复查与密钥交接可以在同一次恢复中先后遇到。
interface SigningRetryScope {
  asset: SideloadUpdateAsset;
  handoff: string;
  certificate: string;
}

/** UI 只能提交内部导入令牌；来源路径仍由唯一协调器拥有。 */
export interface PreparedSideloadImport { token: string; manifest: UpdateManifest; }
/** 选择器与定向验证共用一次性页面交接。只有后者持有内存下载权限，它永远不属于事务资产。 */
interface SideloadImportSource {
  token: string; path: string; manifest: UpdateManifest; sha256: string; asset: SideloadUpdateAsset; trial?: PrivateUpdateTrial;
}

// 导入只在主进程存活期间拥有选择令牌。标记先于大文件，恢复只核小收据，不在启动时重读整包。
interface ImportOwner {
  schema: number;
  token: string;
  pid: number;
  sha256: string;
}
const IMPORT_FILES: string[] = ['candidate.hap', 'runner.jar', 'metadata.json', 'inspect.log', 'import-owner.json'];

export class SideloadUpdateCoordinator {
  private message: string = '正在准备更新';
  private version: string = '';
  private phase: string = 'idle';
  private materialReady: boolean = false;
  private working: boolean = false;
  private finishing: boolean = false;
  private checking: boolean = false;
  private connectionReady: boolean = false;
  private connectionRetry: boolean = false;
  private connectionMessage: string = '等待检查开发者选项和无线调试';
  private accountMessage: string = '等待检查华为登录状态';
  private accountReady: boolean = false;
  private checkingAccount: boolean = false;
  private accountRetry: boolean = false;
  private loginVisible: boolean = false;
  private loginUrl: string = '';
  private loginMessage: string = '';
  private loginBusy: boolean = false;
  private loginReason: string = '';
  private needsLogin: boolean = false;
  /** 续期只刷新证书/Profile，保险库中的现装私钥必须保留。 */
  private refreshSigningMaterial: boolean = false;
  /** 仅在同一失败提示后手动重试时，允许重新核实特定草稿或本次中断的交接。冷启动和自动连接均不继承。 */
  private offeredSigningRetry?: SigningRetryScope;
  private activeSigningRetry?: SigningRetryScope;
  /** 同一更新尝试只因本地验签失效自动换证一次，重新登录不会重置预算。 */
  private materialRenewalAttempted: boolean = false;
  private signingIssue: SigningPreparationIssue = SigningPreparationIssue.None;
  private port: string = '10178';
  private progress: number = 0;
  private transfer: string = '';
  private failedPhase: string = '';
  private recoveryAction: string = '';
  private currentActivityId: number = 0;
  private currentDownloadTaskId: string = '';
  private downloadState: string = '';
  private manifest: UpdateManifest | undefined = undefined;
  /** 本轮解析后持有独立资产副本；UI 清单、旧持久事务及镜像临时令牌都不能改写安装目标。 */
  private attemptTarget: SideloadUpdateAsset | undefined = undefined;
  private attemptChannel: string = 'stable';
  private requiredHostProtocol: number = 0;
  private requiredHostProtocols: number[] = [];
  private runtimeIntentId: string | undefined = undefined;
  private subscriptionRevision: number | undefined = undefined;
  private subscriptionSnapshotSet: boolean = false;
  private preparedImport: SideloadImportSource | undefined = undefined;
  private importSource: SideloadImportSource | undefined = undefined;
  private authSession: DeveloperAuthSession | undefined = undefined;
  /** 登录effect独立于整轮Attempt；同轮关闭再登录也必须使旧begin/回调失效。 */
  private loginEffectGeneration: number = 0;
  private automatic: boolean = false;
  private epoch: number = 0;
  private udid: string = '';
  private failure: string = '';
  private foreground: boolean = false;
  private abilityForeground: boolean = false;
  private windowInteractive: boolean = true;
  private loginCancelled: boolean = false;
  private connectionTimer: number = -1;
  private connectionAttempts: number = 0;
  /** Runtime换代的旧连接回收必须收敛；新owner不能复用旧check Promise或被迟到close停止host。 */
  private runtimeConnectionReset: Promise<void> | undefined = undefined;
  private runtimeConnectionResetFailed: boolean = false;
  private attemptId: string = '';
  private runtimeGeneration: number = 1;
  private snapshotRevision: number = 0;
  private finishingEpoch: number = -1;
  private presentations: Map<string, boolean> = new Map();
  /** 授权会话属于协调器；只有真实本轮账号操作才初始化，不在恢复构造时联网。 */
  private get auth(): DeveloperAuthSession {
    if (this.authSession === undefined) { this.authSession = new DeveloperAuthSession(); this.authSession.initialize(this.context); }
    return this.authSession;
  }
  private static instance_: SideloadUpdateCoordinator | undefined = undefined;
  private context: common.UIAbilityContext;
  private root: string;
  private vault: SigningVault | undefined = undefined;
  private transaction: SideloadUpdateTransaction | undefined = undefined;
  readonly connection: SideloadConnection;
  /** 下载进度只保留内存，避免每个tick同步写事务文件；每次回调通知视图读取真实字节。 */
  private bytesDone: number = 0;
  private bytesTotal: number = 0;
  private speedBps: number = 0;
  private operation: string = '';
  private downloadTaskId: number = 0;
  private cancelled: boolean = false;
  private installTimer: number = -1;
  /** 每次真实回到前台最多自动观察三次；不会以自动轮询撤销尚未领取的安装执行权。 */
  private recoveryObservations: number = 0;
  private busy: boolean = false;
  private listeners: Map<number, (snapshot: SideloadUpdateSnapshot) => void> = new Map();
  private nextListener: number = 0;
  private repository: SideloadTransactionRepository;
  private storageBlocked: boolean = false;
  private executor: SideloadInstallExecutor;
  private installEffectActive: boolean = false;
  private confirmOnForeground: boolean = false;
  private pumpScheduled: boolean = false;
  private attentionPublished: boolean = false;
  private gate: UpdateInstallGate = new UpdateInstallGate();
  private releaseFiles: (() => void) | undefined = undefined;
  private activity: SideloadUpdateActivity;
  private downloadAdapter: SideloadDownloadTask | undefined = undefined;
  private downloadEnqueued: boolean = false;
  private downloadActivityId: number = 0;

  /** 主模块单例明确注入生命周期；store入口立即拒绝，不触发HDC或签名工具下载。 */
  static get(context: common.UIAbilityContext): SideloadUpdateCoordinator {
    // UIContext.getHostContext可能是同一Ability的包装对象，不能用该引用误抬Runtime代次。
    // Entry在onCreate最早发布的Context才是本进程权威；调用方files域先核对，禁止跨域借用单例。
    const canonical = AppStorage.get<common.UIAbilityContext>('uiAbilityContext') ?? context;
    // 直装版必须在任何事务恢复、密钥库访问或 HDC 建连前拒绝旧路由。
    if (canonical.applicationInfo?.appDistributionType === 'developer_id') {
      throw new Error('电脑直装版请从官网下载已签名的安装包');
    }
    if (context.filesDir !== canonical.filesDir) throw new Error('更新调用方存储身份不一致');
    if (SideloadUpdateCoordinator.instance_ === undefined) SideloadUpdateCoordinator.instance_ = new SideloadUpdateCoordinator(canonical);
    else SideloadUpdateCoordinator.instance_.bindRuntime(canonical);
    return SideloadUpdateCoordinator.instance_;
  }
  private constructor(context: common.UIAbilityContext) {
    this.context = context;
    this.root = context.filesDir + '/sideload-update';
    this.activity = new SideloadUpdateActivity(context.filesDir, this.root + '/activity.json');
    this.connection = new SideloadConnection(this.root);
    this.executor = new SideloadInstallExecutor(context.filesDir, this.connection,
      (stage: string, result: string, value?: number): void => this.activity.recordCheck(stage, result, value));
    DownloadTaskRegistry.instance().setFileLeaseProvider(
      (): number => testNapi.acquireSideloadFileLease(this.context.filesDir),
      (token: number): void => { testNapi.releaseSideloadFileLease(token); });
    this.repository = new SideloadTransactionRepository(this.root, this.allowLegacySameVersionReceipt());
    try {
      SideloadFiles.ensureDirectory(this.root); this.vault = new SigningVault(context);
      InstallFence.init(context.filesDir); this.cleanInterruptedSecrets();
      const value = this.repository.load();
      if (value !== undefined) {
        this.transaction = JSON.parse(JSON.stringify(value)) as SideloadUpdateTransaction; this.version = value.asset.versionName;
        // 准备阶段也可能已持久fence；跨进程没有NoInvocation凭据，统一进入核实而不新派发。
        if (this.fenceBlocked() && value.phase !== SideloadUpdatePhase.Verified && value.phase!==SideloadUpdatePhase.Superseded) {
          value.phase = SideloadUpdatePhase.ConfirmationPending;
          value.error = '上次安装执行权尚未核实，请查看更新状态'; this.save(value);
        }
        // Verified只是原App/BMS事实；必要交接未完成或高层sidecar仍在时，先保留包及冷恢复入口。
        if (value.phase === SideloadUpdatePhase.Verified || value.phase===SideloadUpdatePhase.Superseded) {
          this.migrateLegacySuperseded();
          if(this.completionPending())this.confirmOnForeground=true;
          else this.cleanPackages();
        }
        if (value.phase === SideloadUpdatePhase.Ready) { value.phase = SideloadUpdatePhase.Downloaded; this.save(value); }
        if (value.phase === SideloadUpdatePhase.Downloading || value.phase === SideloadUpdatePhase.Verifying || value.phase === SideloadUpdatePhase.Signing) {
          value.failedPhase = value.phase; value.phase = SideloadUpdatePhase.Failed;
          value.error = '上次更新被中断，可重试并复用已下载的数据'; value.updatedAt = Date.now(); this.save(value);
        }
      }
      // 先成功加载持久事务，才允许处理上个进程未能收尾的内存选择令牌。
      this.cleanupOrphanImports_();
    } catch (_) { this.storageBlocked = true; this.message = '更新记录暂不可安全读取，请保留现场并核实安装结果'; }
  }
  /** 每次订阅取得独立所有权；旧视图解除时只能删除自己的编号。 */
  subscribe(listener: (snapshot: SideloadUpdateSnapshot) => void): () => void {
    const id = ++this.nextListener; this.listeners.set(id, listener); listener(this.snapshot());
    let removed = false;
    return (): void => { if (!removed) { removed = true; this.listeners.delete(id); } };
  }
  /** 外部取得独立公开副本，不能在UI或测试调用方直接改写持久事务。 */
  state(): SideloadUpdateTransaction | undefined {
    return this.transaction === undefined ? undefined : JSON.parse(JSON.stringify(this.transaction)) as SideloadUpdateTransaction;
  }
  materialAvailable(): boolean { try { return !this.refreshSigningMaterial && (this.vault?.available() ?? false) && !(this.vault?.preparationPending() ?? false); } catch (_) { return false; } }
  isBusy(): boolean { return this.busy || this.downloadEnqueued; }
  downloadView(): UnifiedTaskView | undefined { return this.downloadAdapter?.view; }
  activityId(): number { return this.activity.activityId(); }
  /** 用户点击时先开账，资产元数据获取失败也有记录；恢复已下载文件仍归本轮新尝试。 */
  beginAttempt(version: string, _reusePrepared: boolean = false, retryOf: number = 0): void {
    if (this.activity.isRunning() && this.attemptId.length > 0) return;
    // 公开入口也不能直接凭retryOf造关系；先以原Owner/活动和当前完整候选核实，再分配新Owner。
    // reusePrepared只控制已下载事务复用，不充当重试意图或目标身份的证明。
    const retryParent = this.retryActivityForTarget(retryOf, version);
    const prior = this.state();
    this.activeSigningRetry = retryOf > 0 && retryOf === this.activityId() && prior !== undefined &&
      prior.activityId === retryOf && prior.ownerAttemptId === this.attemptId && prior.phase === SideloadUpdatePhase.Failed &&
      this.phase === SideloadUpdatePhase.Failed && prior.asset.versionName === version &&
      this.sameInstalledBaseline(prior) ? this.offeredSigningRetry : undefined;
    this.offeredSigningRetry = undefined;
    this.attemptId = util.generateRandomUUID().replace(new RegExp('-', 'g'), '');
    this.activity.begin('AMCL 应用更新 · ' + version, 0, 0, retryParent);
    this.activity.recordCheck('client', ProductBuildProfile.product, UpdateChecker.currentVersionCode());
    this.activity.recordCheck('api', ['phone','tablet','2in1'].includes(deviceInfo.deviceType) ? deviceInfo.deviceType : 'other', deviceInfo.sdkApiVersion);
    this.activity.recordCheck('target', this.importSource?.trial !== undefined ? 'trial' : this.importSource !== undefined ? 'local' : 'public');
    this.version = version; this.phase = SideloadUpdatePhase.Resolving;
    this.failure = ''; this.failedPhase = ''; this.recoveryAction = '';
    this.downloadAdapter = undefined; this.progress = 0; this.transfer = '';
    this.bytesDone = 0; this.bytesTotal = 0; this.speedBps = 0;
    this.operation = '正在核实更新版本';
    // reusePrepared 仅保留旧调用签名；可继续事务必须在完整候选解析、基线与文件核验后
    // 才能转移 owner。这里按显示版本提前接管，会让并行账号/连接链误推进旧产品事务。
    this.publish();
  }
  record(stage: string, message: string): void { this.activity.event(stage, message); this.publish(); }
  finishAttempt(error: string, cancelled: boolean = false): void {
    if (this.storageBlocked) { this.record('记录待核实', error); return; }
    // 安装派发后断连可能来自进程替换，普通调用方的 catch/cancel 不能抢先封账。
    // 真实失败由 reconcile 先转 Failed，真实成功由 recover 转 Verified 后分别结账。
    if (this.transaction?.phase === SideloadUpdatePhase.Installing || this.transaction?.phase === SideloadUpdatePhase.ConfirmationPending || this.completionPending()) {
      this.record('等待安装确认', error); return;
    }
    this.activity.finish(cancelled ? LedgerState.ABORTED : LedgerState.FAILED, error);
  }
  /** 仅凭匹配的持久事务豁免正在等待安装确认的主活动；下载/签名中断都必须封账。 */
  recoverActivity(): number[] {
    const task = this.state();
    if (this.activity.hasPendingTerminal()) {
      // 业务结局已有耐久原件，通用stale不能抢先改为INTERRUPTED；按原身份续作日志收尾。
      this.activity.waitForFinishAsync().catch((error: Error): void => {
        AppLogger.warn('SideloadUpdate', '更新活动收尾待重试，保留原结局与安装保护', error, LOG_DOMAIN_DOWNLOAD);
      });
      return [this.activity.activityId()];
    }
    this.activity.resume();
    if (task !== undefined && task.activityId === this.activity.activityId()) {
      if ((task.phase === SideloadUpdatePhase.Verified || task.phase===SideloadUpdatePhase.Superseded) && this.completionPending()) {this.record('完成交接恢复','正在恢复原事务的完成或维修收尾步骤');return [this.activity.activityId()];}
      if(task.phase===SideloadUpdatePhase.Superseded)this.activity.finish(LedgerState.INTERRUPTED,'维修版本已安全结束原执行权，不宣称旧目标仍在运行');
      if (task.phase === SideloadUpdatePhase.Verified) this.activity.finish(LedgerState.SUCCESS, '已由新进程确认目标版本、UID 与安装载荷');
      else if (task.phase === SideloadUpdatePhase.Installing || task.phase === SideloadUpdatePhase.ConfirmationPending) {
        this.record('恢复', '安装已派发，等待目标版本确认'); return [this.activity.activityId()];
      } else if (task.phase === SideloadUpdatePhase.Failed) this.activity.finish(LedgerState.INTERRUPTED, task.error || '上次更新被中断');
      else if (task.phase === SideloadUpdatePhase.Cancelled) this.activity.finish(LedgerState.ABORTED, '更新已取消');
      else this.activity.finish(LedgerState.INTERRUPTED, '应用重新启动，等待用户继续更新');
    } else this.activity.finish(LedgerState.INTERRUPTED, '上次更新尚未派发安装便结束，重试会创建新记录');
    // finish的void兼容入口已排队真实异步关闭；完成之前仍需豁免本局，失败由原件续作。
    return this.activity.hasPendingTerminal() ? [this.activity.activityId()] : [];
  }
  /** Ability/窗口事实与用户许可分开；旧运行绑定的回调不能覆盖当前Context。 */
  setForeground(value: boolean, generation: number = 0): void {
    if (generation > 0 && generation !== this.runtimeGeneration) return;
    const wasForeground=this.foreground;
    this.windowInteractive = value; this.foreground = this.abilityForeground && this.windowInteractive;
    this.gate.setForeground(this.foreground && this.hasPresentation());
    if(this.foreground && !wasForeground) {this.recoveryObservations=0;this.recover();}
    else if(!this.foreground) this.scheduleRecovery();
    if (!this.foreground) { this.clearConnectionTimer(); return; }
    if (this.automatic && !this.finishing) {
      if (!this.connectionReady && !this.connectionRetry) this.checkConnection();
      this.advance();
    }
  }
  /** 所有入口统一排队；整个下载和摘要核验占一个队列槽，结束后才允许获取覆盖安装租约。 */
  private async download(asset: SideloadUpdateAsset): Promise<void> {
    if (this.storageBlocked) throw new Error('更新存储仍待核实');
    if (this.isBusy()) throw new Error('已有更新任务正在进行');
    if (ProductBuildProfile.storeChannel) throw new Error('当前产品不支持侧载自更新');
    if (this.installationPending() || this.fenceBlocked()) throw new Error('请先核实上一次安装结果');
    // 排队前冻结本轮候选，异步处理不能受调用方后续修改影响。
    if (this.attemptTarget !== undefined && this.automatic && !this.sameAssetIdentity(this.attemptTarget, asset)) {
      throw new Error('本轮更新目标已改变，请重新检查更新');
    }
    this.attemptTarget = JSON.parse(JSON.stringify(asset)) as SideloadUpdateAsset;
    this.attemptChannel = this.manifest?.updateChannel ?? 'stable';
    asset = JSON.parse(JSON.stringify(this.attemptTarget)) as SideloadUpdateAsset;
    if (asset.source === 'private-trial' && (!this.isPrivateTrial(asset) || !this.importSource?.trial ||
      !this.sameAssetIdentity(this.importSource.asset, asset))) throw new Error('请重新输入测试授权码');
    // 人工开发原件只接受当前选择器令牌已经冻结的同一资产；诊断/路由不能直接构造该资格。
    if (asset.releaseKind === 'developer' && (this.importSource === undefined ||
      !this.sameAssetIdentity(this.importSource.asset, asset) || !SideloadTransactionPolicy.manualDeveloper(asset))) {
      throw new Error('开发者版只能选择官网原始安装包后手动更新');
    }
    this.beginAttempt(asset.versionName); this.cancelled = false;
    // 公开目标身份随每轮活动保留，后续重试或新版本覆盖 transaction.json 也不会丢失旧诊断依据。
    this.record('目标安装包', asset.tag + ' · ' + asset.product + ' · versionCode=' + asset.versionCode +
      ' · bytes=' + asset.sizeBytes + ' · SHA-256=' + asset.sha256);
    const adapter = new SideloadDownloadTask(this.context.filesDir, asset.sha256, 'AMCL ' + asset.versionName + ' 安装包',
      this.activity.activityId(), async (activityId: number): Promise<void> => {
        this.downloadActivityId = activityId; await this.downloadDirect(asset);
      }, (): void => { this.cancelTransfer(); }, (): void => { this.publish(); });
    this.downloadAdapter = adapter; this.downloadEnqueued = true;
    this.phase = SideloadUpdatePhase.Queued; this.operation = '更新包已加入统一下载队列'; this.publish();
    try { await DownloadTaskRegistry.instance().enqueue(adapter); }
    catch (error) { this.finishAttempt((error as Error).message, this.cancelled); throw error as Error; }
    finally { this.downloadEnqueued = false; this.publish(); }
  }

  /** 仅由统一适配器调用；同目标重试复用原路径，使既有下载器能够恢复分段。 */
  private async downloadDirect(asset: SideloadUpdateAsset): Promise<void> {
    if (ProductBuildProfile.storeChannel) throw new Error('当前产品不支持侧载自更新');
    if (this.busy) throw new Error('已有更新任务正在进行');
    if (this.installationPending() || this.fenceBlocked()) throw new Error('请先核实上一次安装结果');
    this.gate.assertNoGame(this.context.filesDir);
    const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION |
      bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_SIGNATURE_INFO);
    // 订阅身份冻结到本轮事务；同编号预览不借用诊断开关，低编号安装仍被拒绝。
    const channel = this.attemptChannel;
    const versionMatches = AppUpdatePolicy.canInstall(info.versionCode,info.versionName,asset.versionCode,asset.versionName,channel,
        this.importSource !== undefined && this.sameAssetIdentity(this.importSource.asset,asset) && SideloadTransactionPolicy.manualDeveloper(asset),
        UpdateChecker.installedKind(info.versionName),asset.releaseKind);
    if (!versionMatches || !new RegExp('^[0-9a-f]{64}$').test(asset.sha256)) throw new Error('更新目标版本或摘要无效');
    const previous = this.state();
    // 分段缓存也绑定完整发行/产品/来源身份和当前安装基线，不能只靠摘要复用旧目录。
    // 高层恢复可能停在JDK两次rename之间。此时必须沿用原事务owner认领旧单槽journal，
    // 手动精确收据增加的来源字段不改变同一HAP字节；仍核产品/发行/文件名及安装基线。
    const samePendingPlan = previous !== undefined && AppJdkUpdatePlanRuntime.pending(this.context) && this.samePlanContent(previous.asset,asset);
    const reusable = previous !== undefined && (this.sameAssetIdentity(previous.asset, asset) || samePendingPlan) &&
      this.sameInstalledBaseline(previous) && !previous.sameVersionTest &&
      ((previous.updateChannel ?? 'stable') === channel || samePendingPlan);
    const id = reusable && previous !== undefined ? previous.id : util.generateRandomUUID().replace(new RegExp('-', 'g'), '');
    const directory = this.root + '/tasks/' + id;
    SideloadFiles.ensureDirectory(directory);
    const draft: SideloadUpdateTransaction = { schema: 2, revision: this.transaction?.revision ?? 0, ownerAttemptId: this.attemptId, id: id, activityId: this.activity.activityId(), phase: SideloadUpdatePhase.Downloading, asset: asset,
      beforeVersionCode: info.versionCode, beforeVersionName: info.versionName, beforeReleaseKind:UpdateChecker.installedKind(info.versionName), updateChannel: channel,
      requiredHostProtocol:this.requiredHostProtocol || undefined,
      requiredHostProtocols:this.requiredHostProtocols.length>0 ? this.requiredHostProtocols.slice() : undefined,
      runtimeIntentId:this.runtimeIntentId,
      subscriptionRevision:this.subscriptionSnapshotSet?this.subscriptionRevision:new PreferenceManager(this.context).appUpdateSelectionRevision(),
      beforeUid: info.appInfo.uid, expectedPayloadIdentity: '',
      sameVersionTest: false,
      unsignedPath: directory + '/unsigned.hap', signedPath: directory + '/signed.hap', signedSha256: '',
      restartNonce: '', confirmedAt: 0,
      createdAt: Date.now(), updatedAt: Date.now(), error: '' };
    this.busy = true;
    this.cancelled = false;
    this.bytesDone = 0; this.bytesTotal = asset.sizeBytes; this.speedBps = 0;
    this.operation = '正在下载更新包';
    try {
      this.save(draft);
      if(draft.runtimeIntentId!==undefined)RuntimeAppDependency.bindApp(this.context,draft.runtimeIntentId,this.appBinding(draft));
      const committed = this.state();
      if (committed === undefined) throw new Error('更新事务尚未提交');
      const unsignedPath = committed.unsignedPath;
      // 手动包只替代字节获取；排队、原始摘要、签名与安装仍走同一事务和准入。
      if(this.importSource!==undefined && this.importSource.trial === undefined && this.importSource.sha256===asset.sha256 && !fs.accessSync(unsignedPath)) {
        this.operation='正在准备本地安装包';
        await SideloadFiles.copyBounded(this.importSource.path,unsignedPath,asset.sizeBytes);
        this.assertActive();
      }
      const cached = fs.accessSync(unsignedPath) && fs.statSync(unsignedPath).size === asset.sizeBytes &&
        await SideloadFiles.sha256(unsignedPath) === asset.sha256;
      if(this.importSource!==undefined && this.importSource.trial === undefined && !cached) throw new Error('本地安装包已变化，请重新选择');
      if (!cached) {
        if (fs.accessSync(unsignedPath)) fs.unlinkSync(unsignedPath);
        const run = async (source: SideloadDownloadSource): Promise<void> => {
          this.assertActive(); this.operation = '正在从' + source.label + '下载更新包'; this.updateDownloadView();
          this.activity.recordCheck('source', source.provider ?? (this.isPrivateTrial(asset) ? 'trial' :
            source.url === asset.websiteUrl ? 'website' : 'github'));
          const file: DownloadFileSpec = { localPath: unsignedPath,
            allowedRoot: directory, urls: [source.url], check: { size: asset.sizeBytes }, maxConnections: 1 };
          if (source.token !== undefined) { file.bearerToken = source.token; file.authorizedPolicy = source.authorizedPolicy; }
          const manager = DownloadManager.instance();
          let nativeId = 0;
          try {
            await manager.createAndWait({ name: 'AMCL 应用更新 · ' + source.label, files: [file], activityId: this.downloadActivityId },
              (view: DownloadTaskView): void => { if (view.taskId > 0) nativeId = view.taskId; this.downloadProgress(view); });
          } finally {
            // 每个来源（含成功、取消及需新lease）均须先实际退出，再哈希、删除坏包、
            // 切源或结束下载子任务。这里不重试GET、不刷新次数/字节/TTL，也不更换
            // installId；持续持有当前Registry action，超时不能清ID冒充已经空闲。
            if (nativeId > 0) {
              let released = false;
              try { released = manager.purgeTask(nativeId); } catch (_) { /* 桥异常继续保留当前执行资格。 */ }
              if (!released) await manager.awaitTaskReleased(nativeId, true);
            }
            if (this.downloadTaskId === nativeId) this.downloadTaskId = 0;
          }
          this.assertActive(); this.operation = '正在校验更新包'; this.updateDownloadView(true);
          if (fs.statSync(unsignedPath).size !== asset.sizeBytes || await SideloadFiles.sha256(unsignedPath) !== asset.sha256) {
            if (fs.accessSync(unsignedPath)) fs.unlinkSync(unsignedPath);
            throw new Error('更新包摘要不一致，正在切换来源');
          }
        };
        if (asset.source === 'private-trial') {
          const trial = this.importSource?.trial;
          if (!this.isPrivateTrial(asset) || !trial || !this.sameAssetIdentity(trial.asset, asset)) throw new Error('请重新输入测试授权码');
          const source = trial.source(asset);
          try { await run(source); }
          catch (_) {
            this.assertActive();
            throw new Error('官网测试包下载或校验失败，请核实网络与授权后重试');
          } finally { source.token = undefined; }
        } else await SideloadDownloadSources.download(asset, (): boolean => !this.cancelled, run);
      } else {
        this.activity.recordCheck('source', this.importSource !== undefined && !this.importSource.trial ? 'local' : 'cache', asset.sizeBytes);
        this.bytesDone = asset.sizeBytes; this.bytesTotal = asset.sizeBytes;
      }
      this.assertActive();
      this.operation = '正在校验更新包';
      this.transition(SideloadUpdatePhase.Verifying);
      this.updateDownloadView(true);
      if (fs.statSync(unsignedPath).size !== asset.sizeBytes || await SideloadFiles.sha256(unsignedPath) !== asset.sha256) {
        // 大小正确的坏文件不能交回下载器复用；只删除本事务已收敛的最终文件。
        if (fs.accessSync(unsignedPath)) fs.unlinkSync(unsignedPath);
        throw new Error('更新包摘要不一致，重试将重新下载');
      }
      this.assertActive();
      this.operation = '更新包已下载，正在准备安装条件';
      this.activity.recordCheck('integrity', 'verified', asset.sizeBytes);
      this.transition(SideloadUpdatePhase.Downloaded);
    } catch (error) { this.fail(error as Error); throw error as Error; }
    finally { testNapi.cancelSideloadPow(); this.busy = false; this.downloadTaskId = 0; this.speedBps = 0; this.publish(); }
  }

  /** 下载、授权和调试连接均准备好后调用；锁在第一个await之前取得，重复回调不会重复签名。 */
  private async signPrepared(): Promise<void> {
    if (ProductBuildProfile.storeChannel) throw new Error('当前产品不支持侧载自更新');
    if (this.busy) throw new Error('已有更新任务正在进行');
    if (this.transaction === undefined || (this.transaction.phase !== SideloadUpdatePhase.Downloaded &&
      this.transaction.phase !== SideloadUpdatePhase.AwaitingRestart)) throw new Error('请先完成更新包下载');
    if (!this.signingVault().available()) throw new Error('更新授权尚未准备完成，请重试更新');
    if (testNapi.mcIsRunning()) throw new Error('请先保存并退出游戏');
    this.busy = true; this.cancelled = false;
    const epoch = this.epoch; const owner = this.attemptId;
    try {
      const draft = this.state()!; draft.error = ''; draft.failedPhase = undefined; draft.recoveryAction = ''; this.save(draft);
      try { await this.sign(epoch, owner); }
      catch (error) {
        // 有效更新许可内仅自动换证一次；失败前不落终态、不另建活动，也不重新下载原件。
        // 只有明确的材料问题可走这里，包损坏、运行时异常和已派发安装不允许自动重试。
        if (!this.automatic || this.materialRenewalAttempted || !(error instanceof SigningPreparationError) || error.issue !== SigningPreparationIssue.Material ||
          !this.active(epoch) || this.storageBlocked || this.installationPending()) throw error as Error;
        this.activity.recordCheck('profile', 'renewal');
        this.materialRenewalAttempted = true; this.operation = '正在自动刷新更新授权'; this.refreshSigningMaterial = true;
        this.transition(SideloadUpdatePhase.Downloaded); this.busy = false;
        await this.prepareMaterial(this.auth, this.udid); this.assertEffect(epoch, owner);
        this.busy = true; await this.sign(epoch, owner);
      }
    } catch (error) {
      // 换证阶段的登录失效交回原推进器。保留已下载原件和活动，重登后继续本次尝试。
      const awaitingLogin = this.active(epoch) && this.materialRenewalAttempted &&
        this.state()?.phase === SideloadUpdatePhase.Downloaded && DeveloperAuthSession.isExpired(error as Error);
      if (epoch === this.epoch && owner === this.attemptId && !awaitingLogin) this.fail(error as Error);
      throw error as Error;
    } finally {
      this.busy = false; this.downloadTaskId = 0;
      const current = this.state();
      if (!this.storageBlocked && current !== undefined && current.ownerAttemptId === this.attemptId && !this.installationPending()) {
        if (this.cancelled) this.transition(SideloadUpdatePhase.Cancelled, current);
        else if (epoch !== this.epoch && this.automatic && current.phase === SideloadUpdatePhase.Signing) {
          this.operation = '运行环境已重新绑定，正在重新核实签名'; this.transition(SideloadUpdatePhase.Downloaded, current);
        }
        if (current.phase === SideloadUpdatePhase.Cancelled || current.phase === SideloadUpdatePhase.Failed || this.cancelled) this.closePreparedRuntimePlan(current);
      }
      this.publish();
    }
  }

  /** 安装开始前允许取消；不删除原始包，下载器终态收敛后才允许再次开始。 */
  /** 用户撤销本轮许可；排队状态同样取消，历史Verified不能阻挡新Attempt。 */
  cancel(): void {
    if (this.installationPending() || [SideloadUpdatePhase.Verified,SideloadUpdatePhase.Superseded, SideloadUpdatePhase.Failed, SideloadUpdatePhase.Cancelled].indexOf(this.phase as SideloadUpdatePhase) >= 0) return;
    this.epoch++; this.automatic = false; this.working = false; this.checking = false;
    this.checkingAccount = false; this.accountReady = false; this.clearConnectionTimer();
    this.invalidateLoginEffect(); this.loginBusy = false; this.loginVisible = false; this.loginUrl = '';
    if (this.downloadEnqueued && this.downloadAdapter !== undefined) {
      DownloadTaskRegistry.instance().cancel(this.downloadAdapter.view.id).catch((): void => {});
    } else if (this.installEffectActive) { this.cancelled = true; }
    else this.cancelTransfer();
    if (!this.installEffectActive) this.phase = SideloadUpdatePhase.Cancelled; this.operation = '更新已取消，已下载的数据会保留供重试'; this.message = this.operation;
    if (!this.installEffectActive) this.connection.close(); this.publish();
    if (!this.isBusy() && !this.installEffectActive) this.closePreparedRuntimePlan(this.state());
  }
  /** 适配器回调直接到执行层，避免 service.cancel 与 registry.cancel 相互递归。 */
  private cancelTransfer(): void {
    if (this.installationPending()) return;
    this.cancelled = true; testNapi.cancelSideloadPow();
    if (this.downloadTaskId > 0) DownloadManager.instance().cancel(this.downloadTaskId);
    const task = this.state();
    if (!this.busy && task !== undefined && task.ownerAttemptId === this.attemptId) this.transition(SideloadUpdatePhase.Cancelled, task);
    this.finishAttempt('更新已取消，已下载数据保留供重试', true);
  }
  private assertActive(): void { if (this.cancelled) throw new Error('更新已取消'); }
  private downloadProgress(view: DownloadTaskView): void {
    this.downloadTaskId = view.taskId;
    this.bytesDone = view.bytesDone; this.bytesTotal = view.bytesTotal; this.speedBps = view.speedBps;
    if (this.cancelled && !view.finished) DownloadManager.instance().cancel(view.taskId);
    this.updateDownloadView();
  }
  private updateDownloadView(verifying: boolean = false): void {
    this.downloadAdapter?.progress(this.bytesDone, this.bytesTotal, this.speedBps, this.operation, verifying);
    this.publish();
  }

  /** 只有解析并校验完整目标后才传递重试意图。相同版本名的另一份包不能沿用本次提示。 */
  private signingRetry(): SigningRetryScope | undefined {
    const target = this.state();
    if (target === undefined || target.ownerAttemptId !== this.attemptId || !this.activeSigningRetry ||
      !this.sameAssetIdentity(target.asset, this.activeSigningRetry.asset) || !this.sameInstalledBaseline(target)) return undefined;
    return this.activeSigningRetry;
  }

  /** 仅在确实呈现了下一步提示时保留对应选择。通常的网络、鉴权和取消事件不产生重试许可。 */
  private offerSigningRetry(error: Error): void {
    this.offeredSigningRetry = undefined;
    if (!(error instanceof SigningPreparationError) || !error.retryKey) return;
    const task = this.state();
    if (task === undefined || task.phase !== SideloadUpdatePhase.Failed || task.ownerAttemptId !== this.attemptId) return;
    const certificate = error.retryKey.startsWith('certificate-');
    this.offeredSigningRetry = { asset: task.asset,
      handoff: certificate ? (this.signingRetry()?.handoff ?? '') : error.retryKey,
      certificate: certificate ? error.retryKey : '' };
  }

  /** 下载已经结束后准备云端材料；密钥、令牌及云端响应不穿过View层。 */
  private async prepareMaterial(auth: DeveloperAuthSession, udid: string, recovery?: SigningVault): Promise<void> {
    if (ProductBuildProfile.storeChannel) throw new Error('当前产品不支持侧载自更新');
    if (this.busy) throw new Error('请等待当前更新步骤完成');
    this.busy = true; this.cancelled = false;
    const epoch = this.epoch; const owner = this.attemptId;
    let prepared = false;
    let certificateRequested = false;
    try {
      this.assertEffect(epoch, owner);
      this.operation = '正在获取华为签名证书'; this.publish();
      for (let attempt = 0; attempt < 2; attempt++) {
        try {
          await DeveloperSigningService.prepare(this.context, auth, recovery ?? this.signingVault(), udid,
            (): void => {
              if (recovery !== undefined) this.assertSigningRecovery(epoch, owner);
              else this.assertEffect(epoch, owner);
            }, recovery === undefined && attempt === 0 && this.refreshSigningMaterial, recovery !== undefined,
            (): void => {
              if (certificateRequested) throw new SigningPreparationError(SigningPreparationIssue.Response,
                '本次调试证书申请结果尚未确认，已保留申请记录，请稍后重试。');
              certificateRequested = true;
              this.activity.recordCheck('certificate', 'requested');
            }, this.signingRetry()?.certificate ?? '', (stage: string, result: string, value?: number): void => {
              if (this.epoch === epoch && owner === this.attemptId) this.activity.recordCheck(stage, result, value);
            });
          break;
        } catch (error) {
          this.assertEffect(epoch, owner);
          if (error instanceof SigningPreparationError) {
            const known = /\b(205389872|205389938|205389904)\b/.exec(error.message);
            this.activity.recordCheck('failure', error.issue, known ? Number(known[1]) : -1);
          }
          // 仅服务暂不可用自动重试一次；权限/身份/认证失效仍保留各自真实处理路径。
          if (attempt !== 0 || !(error instanceof SigningPreparationError) || error.issue !== SigningPreparationIssue.Service) throw error as Error;
          this.operation = '正在重新连接更新服务'; this.publish();
          await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 800); });
          this.assertEffect(epoch, owner);
        }
      }
      this.assertEffect(epoch, owner);
      prepared = true;
    } finally {
      if (prepared || this.signingVault().preparationPending()) this.refreshSigningMaterial = false;
      this.busy = false; this.downloadTaskId = 0; this.publish();
    }
  }

  /**
   * 手动预检不授予安装许可。保存有界副本、读取真实信息，再匹配官方历史收据；
   * busy/fence 与自动更新共用，游戏运行时不启动手机 Java 处理器。
   */
  async preparePickedPackage(uri: string, channel: string, requiredHostProtocol: number = 0, requiredHostProtocols: number[] = []): Promise<PreparedSideloadImport> {
    if(!Number.isInteger(requiredHostProtocol) || requiredHostProtocol<0 || requiredHostProtocol>999 || !Array.isArray(requiredHostProtocols)) throw new Error('JDK依赖要求无效，请重新选择');
    if(ProductBuildProfile.storeChannel || this.busy || this.working || this.installationPending() || this.fenceBlocked()) throw new Error('请先完成当前更新任务');
    this.gate.assertNoGame(this.context.filesDir); this.discardPreparedPackage();
    const token=util.generateRandomUUID().replace(new RegExp('-','g'),'');
    const imports = this.root + '/imports';
    SideloadFiles.ensureDirectory(imports);
    if (!this.ordinaryImportParents_() || !/^[0-9a-f]{32}$/.test(token)) throw new Error('更新导入目录无效');
    const directory = imports + '/' + token;
    fs.mkdirSync(directory);
    const path=directory+'/candidate.hap'; this.busy=true; this.cancelled=false;
    const generation=this.runtimeGeneration;
    try {
      const owner: ImportOwner = { schema: 1, token, pid: testNapi.desktopProcessId(), sha256: '' };
      if (!Number.isSafeInteger(owner.pid) || owner.pid <= 0) throw new Error('无法确认导入进程身份');
      SideloadFiles.write(directory + '/import-owner.json', JSON.stringify(owner));
      const size=await SideloadFiles.copyBounded(uri,path,2*1024*1024*1024);
      const hash=await SideloadFiles.sha256(path);
      const previous=this.state();
      if(previous!==undefined && previous.asset.sha256===hash) {
        // 只认领已存在、同原HAP的单槽发布journal；它不需要先有可运行的签名JDK，
        // 不新下载、不切换新槽，也不为这个picker请求授予签名/安装许可。
        AppJdkUpdatePlanRuntime.recoverPendingSlots(this.context,previous.id,hash);
      }
      // 手选包只解析有界元数据，用户的 Java 运行时与签名材料均不参与预检。
      const metadata = await NativeSigning.inspect(path);
      if (this.runtimeGeneration !== generation) throw new Error('运行环境已变化，请重新选择安装包');
      const product=GitHubUpdateAssetResolver.assetProduct(ProductBuildProfile.product);
      if(metadata['inspected']!==true || metadata['bundleName']!=='com.amcl.launcher' || metadata['product']!==product) throw new Error('请选择当前产品的官方未签名 HAP');
      const devices=metadata['deviceTypes']; const minimum=Number(metadata['minApi']);
      if(!Array.isArray(devices) || (devices as string[]).indexOf(deviceInfo.deviceType)<0 || !Number.isInteger(minimum) || minimum<1 || minimum>deviceInfo.sdkApiVersion) throw new Error('此安装包不支持当前设备或系统版本');
      const body=await DownloadManager.instance().fetchText(AppArtifactReceiptResolver.url(ProductBuildProfile.product,hash),[],15,16383);
      const asset=AppArtifactReceiptResolver.parse(body,ProductBuildProfile.product,hash);
      const kind=AppUpdatePolicy.releaseKind(asset.versionName,asset.releaseKind);
      const requirements=requiredHostProtocols.length>0 ? requiredHostProtocols : requiredHostProtocol>0 ? [requiredHostProtocol] : [];
      if(requirements.length>8 || requirements.some((value: number): boolean => !Number.isInteger(value) || value<1 || value>999 ||
        (asset.runtimeHostProtocols ?? [1]).indexOf(value)<0)) throw new Error('此安装包不支持用户所选JDK所需的宿主能力');
      if(kind==='preview' && channel!=='preview') throw new Error('这是预览版本，请先切换到预览通道再选择');
      if((AppUpdatePolicy.revision(asset.versionName)>0 && metadata['releaseKind']!==asset.releaseKind) ||
        asset.versionName!==metadata['versionName'] || asset.versionCode!==Number(metadata['versionCode']) ||
        asset.sourceRevision!==metadata['sourceRevision'] || JSON.stringify(asset.runtimeHostProtocols)!==JSON.stringify(metadata['runtimeHostProtocols'] === undefined ? [1] : metadata['runtimeHostProtocols']) ||
        (asset.runtimePlanProtocol === undefined ? 0 : asset.runtimePlanProtocol)!==(metadata['runtimePlanProtocol'] === undefined ? 0 : metadata['runtimePlanProtocol']) ||
        JSON.stringify(parseAppRuntimeRequirements(asset.runtimeRequiredCapabilities,asset.runtimeRequiredMajors)) !==
          JSON.stringify(parseAppRuntimeRequirements(metadata['runtimeRequiredCapabilities'] as string[] | undefined,metadata['runtimeRequiredMajors'] as number[] | undefined))) {
        throw new Error('安装包真实身份与官方原件收据不一致');
      }
      if(!AppUpdatePolicy.canInstall(UpdateChecker.currentVersionCode(),UpdateChecker.currentVersionName(),asset.versionCode,asset.versionName,channel,
        kind==='developer' && SideloadTransactionPolicy.manualDeveloper(asset),UpdateChecker.installedKind(),asset.releaseKind)) throw new Error('此原件不是可安装的更新；低编号、同名替换或倒序开发包不支持覆盖');
      const manifest=AppArtifactReceiptResolver.manifest(asset,channel);
      if(size!==asset.sizeBytes || hash!==asset.sha256) throw new Error('请选择 GitHub 或官网发布的原始未签名包；此文件与官方摘要不一致');
      if(generation!==this.runtimeGeneration) throw new Error('更新页面已重新打开，请重新选择安装包');
      owner.sha256 = hash;
      SideloadFiles.write(directory + '/import-owner.json', JSON.stringify(owner));
      this.preparedImport={token:token,path:path,manifest:manifest,sha256:hash,asset:asset};
      return {token:token,manifest:JSON.parse(JSON.stringify(manifest)) as UpdateManifest};
    } catch(error) {this.removeImportDirectory(directory);throw error as Error;}
    finally {this.busy=false;this.publish();}
  }
  /** 只回收预检创建的固定文件；活动更新持有的副本不由页面退出清理。 */
  /** 兑换只生成本机不透明选择标记，用户明确确认后才会走普通更新的排队、授权与安装。 */
  async preparePrivateTrial(code: string): Promise<PreparedSideloadImport> {
    if (!PrivateUpdateTrial.available() || this.busy || this.working || this.installationPending() || this.fenceBlocked() ||
      this.storageBlocked || this.completionPending()) throw new Error('请先完成当前更新任务');
    this.gate.assertNoGame(this.context.filesDir);
    this.discardPreparedPackage();
    const generation = this.runtimeGeneration;
    this.busy = true;
    try {
      const trial = await PrivateUpdateTrial.redeem(code);
      if (generation !== this.runtimeGeneration || this.installationPending() || this.fenceBlocked() || this.working) {
        trial.close();
        throw new Error('更新环境已变化，请重新验证');
      }
      const token = util.generateRandomUUID().replace(new RegExp('-', 'g'), '');
      this.preparedImport = { token: token, path: '', asset: trial.asset, manifest: trial.manifest,
        sha256: trial.asset.sha256, trial: trial };
      return { token: token, manifest: JSON.parse(JSON.stringify(trial.manifest)) as UpdateManifest };
    } finally { this.busy = false; }
  }

  /** 仅手选包拥有导入文件。定向验证不创建伪文件路径，释放时清掉本轮票据。 */
  private releaseSelection(value: SideloadImportSource): void {
    if (value.trial !== undefined) { value.trial.close(); return; }
    this.removeImportDirectory(value.path.substring(0, value.path.lastIndexOf('/')));
  }

  discardPreparedPackage(token: string = ''): void {
    const value=this.preparedImport;if(value===undefined || (token.length>0 && value.token!==token)) return;
    this.preparedImport=undefined;this.releaseSelection(value);
  }
  /** 只允许本应用私有根下两层既定目录；未知文件、子目录和链接使整项保留。 */
  private ordinaryImportParents_(): boolean {
    for (const path of [this.context.filesDir, this.root, this.root + '/imports']) {
      const stat = fs.lstatSync(path);
      if (!stat.isDirectory() || stat.isSymbolicLink()) return false;
    }
    return true;
  }

  /** 上次运行若还持有安装或恢复义务，不能拿无活动页面当作无引用证明。 */
  private cleanupOrphanImports_(): void {
    const base = this.root + '/imports';
    try {
      if (this.storageBlocked || this.busy || this.working || this.fenceBlocked() || this.installationPending()
        || this.completionPending() || !fs.accessSync(base) || !this.ordinaryImportParents_()) return;
      for (const token of fs.listFileSync(base)) {
        if (!/^[0-9a-f]{32}$/.test(token) || this.importSource?.token === token || this.preparedImport?.token === token) continue;
        this.removeImportDirectory(base + '/' + token, true);
      }
    } catch (_) { /* 维护暂不可用不改变事务状态。 */ }
  }

  private removeImportDirectory(directory: string, orphan: boolean = false): void {
    const token = directory.substring(directory.lastIndexOf('/') + 1);
    if (!/^[0-9a-f]{32}$/.test(token) || directory !== this.root + '/imports/' + token) return;
    try {
      if (!this.ordinaryImportParents_()) return;
      const location = fs.lstatSync(directory);
      if (!location.isDirectory() || location.isSymbolicLink()) return;
      const names = fs.listFileSync(directory);
      for (const name of names) {
        if (!IMPORT_FILES.includes(name)) return;
        const stat = fs.lstatSync(directory + '/' + name);
        if (!stat.isFile() || stat.isSymbolicLink()) return;
      }
      const marker = directory + '/import-owner.json';
      if (orphan) {
        if (!names.includes('import-owner.json') || fs.lstatSync(marker).size > 1024) return;
        const owner = JSON.parse(fs.readTextSync(marker)) as ImportOwner;
        if (owner.schema !== 1 || owner.token !== token || !Number.isSafeInteger(owner.pid) || owner.pid <= 0
          || typeof owner.sha256 !== 'string' || (owner.sha256 !== '' && !/^[0-9a-f]{64}$/.test(owner.sha256))
          || owner.pid === testNapi.desktopProcessId() || testNapi.desktopProcessAlive(owner.pid) !== 0) return;
        const task = this.transaction;
        if (task !== undefined && task.asset.sha256 === owner.sha256 && task.phase !== SideloadUpdatePhase.Verified
          && task.phase !== SideloadUpdatePhase.Superseded && task.phase !== SideloadUpdatePhase.Cancelled) return;
      }
      // 最后撤销所有权标记。中途 I/O 故障仍有足够身份可供下一次重试。
      for (const name of names) if (name !== 'import-owner.json') fs.unlinkSync(directory + '/' + name);
      if (names.includes('import-owner.json')) fs.unlinkSync(marker);
      fs.rmdirSync(directory);
    } catch (_) {
      // 接管进程、收据或磁盘状态未知时保留原件。只记录清理结果，不携带目录和导入标识。
      try { AppLogger.warn('SideloadUpdate', '导入暂存清理未确认，保留待核材料', undefined, LOG_DOMAIN_DOWNLOAD); }
      catch (_) { return; }
    }
  }

  /** 试用包还须经过 default 的专属通道核准。普通推荐、导入和正式产品一律走公开规则。 */
  private isPrivateTrial(asset: SideloadUpdateAsset): boolean {
    return ProductBuildProfile.product === 'default' && asset.source === 'private-trial';
  }

  /** 包内元数据检查和自签名由原生异步入口完成，游戏 JDK 只参与目标运行时兼容性核验。 */
  private async sign(epoch: number, owner: string): Promise<void> {
    const transaction = this.state();
    if (transaction === undefined) throw new Error('更新事务不存在');
    this.assertTargetBinding(transaction);
    // 原 App/JDK 计划可能在单槽替换中断。先用同一事务与原件恢复原槽，不依赖已有 Java。
    AppJdkUpdatePlanRuntime.recoverPendingSlots(this.context,transaction.id,transaction.asset.sha256);
    const directory = this.root + '/tasks/' + transaction.id;
    this.activity.recordCheck('inspect', 'native');
    const metadata = await NativeSigning.inspect(transaction.unsignedPath, this.isPrivateTrial(transaction.asset));
    this.assertEffect(epoch, owner); this.assertTargetBinding(transaction);
    if (metadata === undefined || metadata['inspected'] !== true || metadata['versionName'] !== transaction.asset.versionName ||
      (AppUpdatePolicy.revision(transaction.asset.versionName)>0 && metadata['releaseKind']!==transaction.asset.releaseKind) ||
      Number(metadata['versionCode']) !== transaction.asset.versionCode || (metadata['product'] !== transaction.asset.product && !(this.isPrivateTrial(transaction.asset) && metadata['product'] === 'default')) ||
      (transaction.asset.sourceRevision !== undefined && transaction.asset.sourceRevision !== metadata['sourceRevision']) ||
      !new RegExp('^[0-9a-f]{40}$').test(String(metadata['sourceRevision'] ?? ''))) throw new Error('无法核实目标应用的运行时兼容身份');
    const protocols = (metadata['runtimeHostProtocols'] === undefined ? [1] : metadata['runtimeHostProtocols']) as number[];
    if (!Array.isArray(protocols) || protocols.length === 0 || protocols.length > 8 ||
      protocols.some((value: number,index: number): boolean => !Number.isSafeInteger(value) || value < 1 || value > 999 || protocols.indexOf(value)!==index)) throw new Error('目标应用宿主能力声明无效');
    if (this.requirements(transaction).some((value: number): boolean => protocols.indexOf(value)<0)) throw new Error('目标HAP实际不支持所选JDK，请等待合格的新AMCL发行');
    transaction.asset.sourceRevision=String(metadata['sourceRevision']); transaction.asset.runtimeHostProtocols=protocols.slice();
    const planProtocol=metadata['runtimePlanProtocol'] === undefined ? 0 : metadata['runtimePlanProtocol'];
    if(typeof planProtocol!=='number' || !Number.isInteger(planProtocol) || planProtocol<0 || planProtocol>2)throw new Error('目标App/JDK恢复协议声明无效');
    transaction.asset.runtimePlanProtocol=planProtocol;
    const runtimeRequirements=parseAppRuntimeRequirements(metadata['runtimeRequiredCapabilities'] as string[] | undefined,
      metadata['runtimeRequiredMajors'] as number[] | undefined);
    transaction.asset.runtimeRequiredCapabilities=runtimeRequirements.runtimeRequiredCapabilities;
    transaction.asset.runtimeRequiredMajors=runtimeRequirements.runtimeRequiredMajors;
    this.activity.recordCheck('runtime', 'started', planProtocol);
    RuntimeAppDependency.assertTargetCompatibility(this.context,planProtocol);
    this.save(transaction);
    try { await AppJdkUpdatePlanRuntime.prepare(this.context,transaction.id,this.jdkTarget(transaction)); }
    catch(error) { const next=this.state()!; next.recoveryAction='runtime'; this.save(next); throw error as Error; }
    this.assertEffect(epoch,owner); this.assertTargetBinding(transaction);
    const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_SIGNATURE_INFO);
    const jobData: SigningJob = { sha256: transaction.asset.sha256, bundleName: info.name,
      versionCode: transaction.asset.versionCode, versionName: transaction.asset.versionName,
      product: transaction.asset.product, apiVersion: deviceInfo.sdkApiVersion,
      deviceType: deviceInfo.deviceType,
      sourceRevision: transaction.asset.sourceRevision, trial: this.isPrivateTrial(transaction.asset), appId: info.signatureInfo.appId,
      appIdentifier: info.signatureInfo.appIdentifier };
    const udid = this.connection.deviceUdid();
    if (udid) jobData.deviceUdid = udid;
    const privateRoot = directory + '/private';
    try {
      // 先标记阶段再解密；可恢复的旧证书/Profile由同一更新尝试自动刷新。
      this.operation = '正在为本机准备安装包';
      this.transition(SideloadUpdatePhase.Signing);
      // 密钥和口令只进入这次本机异步调用。重新核实 owner 后才能使用结果，不从上次目录读回凭据。
      const vault = this.signingVault();
      const stored = await vault.forSigning();
      const materialProof = stored.proof;
      this.assertEffect(epoch, owner); this.assertTargetBinding(transaction);
      this.activity.recordCheck('sign', 'native');
      const result = await NativeSigning.sign(transaction.unsignedPath, jobData, stored);
      this.assertEffect(epoch, owner); this.assertTargetBinding(transaction);
      this.assertActive();
      if (result['signed'] !== true || result['verified'] !== true || typeof result['payloadIdentity'] !== 'string') {
        const reasons: Record<string, string> = {
          'Profile debug required': '需要当前设备的调试授权，已停止安装',
          'Signing certificate chain invalid': '调试证书链无法核实，请重试更新',
          'Profile verification failed': '更新授权文件无法验签，请重试更新',
          'Signing alias unavailable': '本机签名密钥无法读取，请重试更新',
          'Profile identifier mismatch': '更新授权与当前安装身份不一致，请稍后重试更新',
          'Profile certificate mismatch': '更新证书与授权文件暂不匹配，请稍后重试更新',
          'Profile expired': '更新授权已过期，自动续期暂未完成，请稍后重试',
          'Signing certificate expired': '更新证书已过期，自动续期暂未完成，请稍后重试',
          'Profile device missing': '本机的更新授权暂未完成，请稍后重试',
          'Profile JIT permission missing': '更新授权缺少应用运行所需的权限，请稍后重试',
          'Signing certificate missing from chain': '更新证书暂未匹配当前密钥，请稍后重试'
          , 'Profile identifier trust unavailable': '当前安装身份暂未完成更新授权，请稍后重试'
          , 'Signature material proof mismatch': '本机更新授权校验未完成，请稍后重试'
          , 'HAP device incompatible': '更新包不支持当前设备类型，请重新检查本产品更新'
        };
        const reason = String(result['failureReason'] ?? '');
        const detail: Record<string, string> = {
          'Profile certificate mismatch':'profile-certificate', 'Profile device missing':'profile-device',
          'Profile JIT permission missing':'profile-acl', 'Profile verification failed':'profile-invalid',
          'Signing certificate expired':'expired', 'Profile expired':'expired', 'HAP verification failed':'signature-invalid',
          'Input digest mismatch':'source-mismatch', 'Signing alias unavailable':'missing',
          'Profile identifier trust unavailable':'identity', 'Profile identifier mismatch':'identity'
        };
        this.activity.recordCheck('verify', detail[reason] ?? 'failed');
        const message = reasons[reason];
        if (result['failureReason'] === 'HAP device incompatible') {
          const next = this.state()!; next.recoveryAction = 'package'; this.save(next);
        }
        if (message) {
          if (result['failureReason'] === 'HAP device incompatible') throw new Error(message);
          throw new SigningPreparationError(SigningPreparationIssue.Material, message);
        }
        throw new Error('更新包签名或身份核验未通过');
      }
      if (result['materialRevision'] !== materialProof.revision ||
        result['payloadIdentity'] !== transaction.asset.sourceRevision) throw new Error('本次签名与已核实的应用或材料不一致');
      transaction.signedSha256 = await SideloadFiles.sha256(transaction.signedPath); this.assertEffect(epoch, owner); this.assertTargetBinding(transaction);
      if (result['sha256'] !== transaction.signedSha256 || result['inputSha256'] !== transaction.asset.sha256 ||
        result['bytes'] !== fs.statSync(transaction.signedPath).size) throw new Error('签名后安装包已变化，请重试更新');
      transaction.expectedPayloadIdentity = result['payloadIdentity'] as string;
      const validFrom = Number(result['signatureValidFrom']);
      const validUntil = Number(result['signatureValidUntil']);
      const verifiedAt = Number(result['signatureVerifiedAt']);
      if (!Number.isFinite(validFrom) || !Number.isFinite(validUntil) || !Number.isFinite(verifiedAt) ||
        validUntil <= validFrom || verifiedAt < validFrom || verifiedAt >= validUntil || typeof result['materialRevision'] !== 'string') {
        throw new Error('签名有效期或材料修订证明缺失，请重新准备签名配置');
      }
      transaction.signatureValidFrom = validFrom; transaction.signatureValidUntil = validUntil;
      transaction.signatureVerifiedAt = verifiedAt; transaction.signingFreshUntil = validUntil;
      transaction.materialRevision = result['materialRevision'] as string;
      transaction.identityMode = String(result['identityMode'] ?? ''); transaction.profileTrust = String(result['profileTrust'] ?? '');
      this.activity.recordCheck('verify', transaction.identityMode, Number(result['bytes']));
      this.operation = '更新包已准备完成';
      this.transition(SideloadUpdatePhase.Ready, transaction);
      AppJdkUpdatePlanRuntime.markAppSigned(this.context,transaction.id,this.jdkTarget(transaction),transaction.signedPath);
      // 原版接手端不认识新的交接记录。只在新签名验签、当前计划落盘及正式库重读都成功后清退。
      try {
        const cleaned = await vault.finishKeyLoss(materialProof, (): void => {
          this.assertEffect(epoch, owner); this.assertTargetBinding(transaction);
          const state = this.state();
          if (!this.foreground || !this.hasPresentation() || state?.phase !== SideloadUpdatePhase.Ready ||
            state.id !== transaction.id || state.materialRevision !== materialProof.revision ||
            state.signedSha256 !== transaction.signedSha256 || !this.signatureTimeValid(state)) {
            throw new Error('签名清理等待本次应用核实');
          }
        });
        if (cleaned) this.record('签名恢复', '新签名已核实，已移除本次缺钥的旧加密资料');
      } catch (_) { this.record('签名恢复', '签名已完成，旧加密资料清理待核实'); }
      this.assertEffect(epoch, owner);
    } finally { this.signingVault().clearTemporary(privateRoot); }
  }

  /** 已验证事务唯一目标；设备侧先核对摘要，安装返回不等于最终成功。 */
  /**
   * 一次性安装边界由Executor裁决。Coordinator只持业务许可/Repository/Registry租约，
   * CLI返回、旧版本、断连、磁盘未知均不能推断BMS失败或再次派发。
   */
  private async install(pumpEpoch: number): Promise<void> {
    if (ProductBuildProfile.storeChannel) throw new Error('当前产品不支持侧载自更新');
    if (this.finishing && pumpEpoch !== this.finishingEpoch) throw new Error('已有更新步骤正在进行，请等待其完成');
    const transaction = this.state();
    if (transaction === undefined || transaction.phase !== SideloadUpdatePhase.Ready || this.busy || this.storageBlocked) throw new Error('更新包尚未准备完成');
    this.assertTargetBinding(transaction);
    this.busy = true; this.installEffectActive = true;
    const epoch = this.epoch; const owner = this.attemptId;
    transaction.ownerAttemptId = owner || transaction.ownerAttemptId || transaction.id;
    transaction.installProtocol = 2; transaction.installId = util.generateRandomUUID().replace(new RegExp('-', 'g'), '');
    transaction.restartNonce = util.generateRandomUUID().replace(new RegExp('-', 'g'), '');
    const identity = this.executionIdentity(transaction);
    const guards: InstallExecutionGuards = {
      assertCurrent: (): void => {
        this.assertActive();
        if (epoch !== this.epoch || owner !== this.attemptId) throw new InstallExecutionError('cancelled', '本轮更新已撤销');
        this.assertTargetBinding(transaction);
      },
      assertForeground: (): void => {
        if (!this.foreground || !this.hasPresentation()) throw new InstallExecutionError('foreground', '已暂停安装，返回 AMCL 后会继续');
      }
    };
    let proof: InstallExecutionObservation | undefined = undefined;
    let enteredExecutor = false;
    try {
      if (this.requirements(transaction).some((value: number): boolean => (transaction.asset.runtimeHostProtocols ?? [1]).indexOf(value)<0)) {
        this.transition(SideloadUpdatePhase.Downloaded); throw new Error('缓存目标应用不支持所选JDK，请重新核实合格发行');
      }
      if (!(await this.signatureFresh())) { this.transition(SideloadUpdatePhase.Downloaded); throw new Error('安装包签名证明已失效，请重新准备后更新'); }
      // 热 Ready 复用也必须重新核对持久计划；缓存中的旧签名不能绕过新发生的 JDK 变化。
      await AppJdkUpdatePlanRuntime.prepare(this.context,transaction.id,this.jdkTarget(transaction));
      this.assertEffect(epoch,owner);
      AppJdkUpdatePlanRuntime.markAppSigned(this.context,transaction.id,this.jdkTarget(transaction),transaction.signedPath);
      guards.assertCurrent(); guards.assertForeground();
      this.releaseFiles = DownloadTaskRegistry.instance().acquireReplacementLease();
      this.operation = '正在传送并核实安装准备'; this.transition(SideloadUpdatePhase.Transferring, transaction);
      enteredExecutor = true; await this.executor.prepare(identity, guards);
      // Executor此时持有安装EX、持久fence和Registry替换租约；仅本owner的冻结兼容槽
      // 可以切换，不能让普通JDK安装路径在这段时间争抢SH或放行新游戏。
      RuntimeAppDependency.prepareTarget(this.context,transaction.asset.runtimePlanProtocol ?? 0);
      await AppJdkUpdatePlanRuntime.restore(this.context,transaction.id,this.jdkTarget(transaction));
      // 兼容检查核最终实际槽，而非把将被安全替换的before误当目标App仍需读取的结果。
      AppJdkUpdatePlanRuntime.assertTargetDataCompatibility(this.context,this.jdkTarget(transaction));
      guards.assertCurrent(); guards.assertForeground();
      if (!(await this.signatureFresh())) throw new InstallExecutionError('preparation', '传送期间签名证明已失效，请重新准备更新包');
      guards.assertCurrent(); guards.assertForeground();
      proof = await this.executor.dispatch(identity, (): void => {
        const next = this.state()!;
        this.assertTargetBinding(next);
        if (!this.signatureTimeValid(next)) throw new InstallExecutionError('preparation', '签名证明已过期或系统时间改变，请重新准备');
        this.operation = '安装请求已可靠保存，正在派发';
        this.transition(SideloadUpdatePhase.DispatchIntent, next);
        this.activity.recordCheck('dispatch', 'started', next.asset.versionCode);
      }, guards);
      this.operation = '安装已请求，等待应用重新打开并核实系统结果';
      this.transition(SideloadUpdatePhase.Installing);
    } catch (error) {
      // prepare未派发可由本进程NoInvocation证明；派发可能成功时必须竞争remote撤销/观察。
      if (!enteredExecutor && !this.fenceBlocked()) {
        // 没安排安装effect，不能因Registry忙/前台消失凭空制造OutcomeUnknown或fence。
        if (!this.storageBlocked) {
          if ((error instanceof InstallExecutionError && error.kind === 'foreground') || (epoch !== this.epoch && this.automatic && owner === this.attemptId)) {
            this.operation = '安装包已准备好，返回 AMCL 后继续'; this.transition(SideloadUpdatePhase.Ready);
          } else this.fail(error as Error);
        }
        throw error as Error;
      }
      proof = await this.executor.revoke(identity);
      this.activity.recordCheck('dispatch', proof.bmSubmitted ? proof.kind : 'no-invocation', proof.code);
      if (proof.safeToRelease && !this.storageBlocked) {
        const next = this.state()!;
        if ((error instanceof InstallExecutionError && error.kind === 'foreground') || (epoch !== this.epoch && this.automatic && owner === this.attemptId && !this.cancelled)) {
          next.error = ''; this.operation = '安装包已准备好，返回 AMCL 后继续'; this.transition(SideloadUpdatePhase.Ready, next);
        } else {
          next.error = this.cancelled ? '更新已取消，原应用已保留' : (error as Error).message;
          next.failedPhase = next.phase; next.recoveryAction = 'retry';
          this.transition(this.cancelled ? SideloadUpdatePhase.Cancelled : SideloadUpdatePhase.Failed, next);
        }
        this.executor.complete(identity, proof, false);
        // complete已独立核实同一proof对象。只有可信REVOKED/NoInvocation且明确未提交bm，
        // 才允许高层owner进一步核对“全部槽仍before、无未决单槽journal”后退出恢复计划。
        // CLI退出、BMS失败或outcome-unknown均不能借这个入口清除已经切槽的保护。
        if (proof.bmSubmitted === false && (proof.kind === 'pre-install-failed' || proof.kind === 'revoked')) {
          this.closeNoInvocationRuntimePlan(this.state());
        } else if (this.cancelled || this.state()?.phase === SideloadUpdatePhase.Failed) this.closePreparedRuntimePlan(this.state());
        try { await this.executor.cleanupPayload(identity); } catch (_) { this.record('清理待重试', '安装载荷暂未清理，已保留诊断'); }
        this.releaseInstallGates();
      } else if (!this.storageBlocked) {
        const next = this.state()!; next.error = '安装副作用尚未核实，已保留保护，请查看更新状态';
        this.transition(SideloadUpdatePhase.ConfirmationPending, next);
      }
      throw error as Error;
    } finally {
      this.busy = false; this.installEffectActive = false;
      this.executor.releaseProcessLeases(identity);
      if (!this.fenceBlocked()) this.releaseInstallGates();
      await this.connection.close(); this.scheduleRecovery(); this.publish();
    }
  }

  /**
   * 新版本身份和旧执行权分别确认；启动恢复不调用安装，不以 CLI/AA 回调直接解 fence。
   * 完整匹配当前 installId/restartNonce 的 AA 只提前唤醒既有安全撤销/观察裁决路径：
   * BMS 失败或回执待重采时即使仍运行原版本，也无需先等五分钟才能开始核实。
   * 该唤醒不建立新更新许可，不重派 bm，更不能代替版本、UID 和载荷身份的成功证明。
   */
  recover(launchId: string = '', launchNonce: string = ''): void {
    const transaction = this.state();
    if((transaction?.phase===SideloadUpdatePhase.Verified || transaction?.phase===SideloadUpdatePhase.Superseded) && this.completionPending()) {
      this.confirmOnForeground=true;
      if(this.foreground&&!this.busy)this.reconcileInstallation(false).catch((): void=>{});
      return;
    }
    if (transaction === undefined || !this.installationPending()) return;
    const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
    const profile = JSON.parse(new util.TextDecoder().decodeWithStream(this.context.resourceManager.getRawFileContentSync('product-profile.json'))) as Record<string, Object>;
    // 同号的正式和测试包必须由接收进程自己的 profile 确认，不能只认数字名。
    const installedIdentityConfirmed = (AppUpdatePolicy.revision(transaction.asset.versionName)===0 ||
      (profile['releaseKind']===transaction.asset.releaseKind && info.versionName===transaction.asset.versionName)) &&
      SideloadTransactionPolicy.confirms(transaction, info.versionCode, info.appInfo.uid,
      String(profile['sourceRevision'] ?? ''), launchId, launchNonce, this.allowLegacySameVersionReceipt(), info.versionName);
    if (installedIdentityConfirmed) {
      if (transaction.installedIdentityVerified !== true) {
        transaction.installedIdentityVerified = true; transaction.confirmedAt = Date.now();
        transaction.error = '目标版本已运行，正在核实原安装执行权';
        this.transition(SideloadUpdatePhase.ConfirmationPending, transaction);
      }
    }
    // 缓存事务 id 与安装执行 id 是不同身份；这里不回退到 transaction.id，
    // 不接纳缺少 installId、错误 nonce 或别轮执行者的回调。目标确认标志也不在此写入。
    const matchingExecutionCallback = transaction.installId !== undefined &&
      launchId === transaction.installId && new RegExp('^[0-9a-f]{32}$').test(launchId) &&
      launchNonce === transaction.restartNonce && new RegExp('^[0-9a-f]{32}$').test(launchNonce);
    if (installedIdentityConfirmed || matchingExecutionCallback) {
      // 后台或已有核实操作时只保留前台核实意图；沿用现有 foreground/busy Guard，
      // 不在 AA 回调中绕过守卫、开放安装许可或启动另一轮更新。
      this.confirmOnForeground = true;
      if (this.foreground && !this.busy) this.reconcileInstallation().catch((): void => {});
    } else if (Date.now() - transaction.updatedAt > 5 * 60 * 1000 && transaction.phase !== SideloadUpdatePhase.ConfirmationPending) {
      transaction.error = '尚未确认系统安装结果，请查看更新状态并核实';
      this.transition(SideloadUpdatePhase.ConfirmationPending, transaction);
    }
    this.scheduleRecovery();
  }
  /** 使用持久化派发时间计算剩余期限，冷启动恢复也不会重新获得完整五分钟。 */
  private scheduleRecovery(): void {
    if (this.installTimer >= 0) clearTimeout(this.installTimer);
    this.installTimer = -1;
    if (this.transaction?.phase === SideloadUpdatePhase.Installing) {
      const delay = Math.max(1, this.transaction.updatedAt + 5 * 60 * 1000 + 1 - Date.now());
      this.installTimer = setTimeout((): void => { this.installTimer = -1; this.recover(); }, delay);
    } else if(this.transaction?.phase===SideloadUpdatePhase.ConfirmationPending && this.foreground && this.recoveryObservations<3) {
      const delays: number[]=[1000,3000,10000];
      this.installTimer=setTimeout((): void=>{
        this.installTimer=-1;
        if(!this.foreground || this.busy || this.finishing) return;
        this.recoveryObservations++;
        // observe 只收取原执行证据，不再次派发 bm，也不抢先 revoke 正常延迟启动的 worker。
        this.reconcileInstallation(false).catch((): void=>{
          this.message='暂未取得更新结果，请连接无线调试后重新检查';this.publish();
        }).finally((): void=>{this.scheduleRecovery();});
      },delays[this.recoveryObservations]);
    }
  }
  /** 旧诊断事务可能仍持有安装租约，仅在原调试身份下按原证据核实结局。新事务采用正常版本策略。 */
  private allowLegacySameVersionReceipt(): boolean { return ProductBuildProfile.product === 'default' && DiagnosticPolicy.hasTestHooks(); }

  private transition(phase: SideloadUpdatePhase, draft?: SideloadUpdateTransaction): void {
    const next = draft ?? this.state();
    if (next === undefined) return;
    next.phase = phase; next.updatedAt = Math.max(next.createdAt, next.updatedAt, Date.now()); this.save(next);
    if (next.ownerAttemptId === this.attemptId || this.attemptId.length === 0) this.phase = phase;
    this.record(phase, next.error || this.operation || phase);
    if (phase === SideloadUpdatePhase.Verified && next.completion?.done!==false) this.activity.finish(LedgerState.SUCCESS, '已由新进程确认目标身份和一次性安装执行权收尾');
    else if (phase === SideloadUpdatePhase.Failed) this.finishAttempt(next.error || '更新失败');
    else if (phase === SideloadUpdatePhase.Cancelled) this.finishAttempt('更新已取消', true);
    this.publish();
  }
  private fail(error: Error): void {
    if (this.storageBlocked || this.installationPending()) { this.record('等待核实', error.message); return; }
    const next = this.state(); if (next === undefined) return;
    next.error = error.message; next.failedPhase = next.phase;
    if (next.recoveryAction !== 'runtime' && next.recoveryAction !== 'package') next.recoveryAction = next.phase === SideloadUpdatePhase.Signing ? 'material' : 'retry';
    if (this.cancelled) this.transition(SideloadUpdatePhase.Cancelled, next);
    else if (next.phase === SideloadUpdatePhase.AwaitingRestart) this.save(next);
    else this.transition(SideloadUpdatePhase.Failed, next);
  }
  /** 先可靠持久提交，再替换内存；未知耐久性封所有后续effect，不写第二次假失败覆盖现场。 */
  private save(value: SideloadUpdateTransaction): void {
    try {
      const next = this.repository.commit(value, this.transaction?.revision ?? 0);
      this.transaction = next; this.publish();
    } catch (error) {
      this.storageBlocked = true; this.automatic = false; this.working = false;
      this.invalidateLoginEffect(); this.loginBusy = false; this.loginVisible = false; this.loginUrl = '';
      this.phase = SideloadUpdatePhase.StorageBlocked; this.clearConnectionTimer();
      this.failure = SideloadTransactionRepository.durabilityUnknown(error as Error)
        ? '更新记录的持久化结果暂不确定，已停止安装，请重新打开并核实'
        : '更新记录保存失败，已停止安装，请检查存储后重新核实';
      this.message = this.failure; this.publish(); throw error as Error;
    }
  }

  /** 冷启动只清本域固定临时文件，包括写入中断的 pending；加密保险库与用户原文件不动。 */
  private cleanInterruptedSecrets(): void {
    try {
      const tasks = this.root + '/tasks';
      if (fs.accessSync(tasks)) {
        for (const id of fs.listFileSync(tasks)) {
          if (!new RegExp('^[0-9a-f]{32}$').test(id)) continue;
          const directory = tasks + '/' + id + '/private';
          if (!fs.accessSync(directory)) continue;
          // Vault掌握固定材料名单及新pending-dir规则，不能保留另一份过时的明文清理器。
          this.signingVault().clearTemporary(directory);
        }
      }
      for (const name of fs.listFileSync(this.root)) {
        if (new RegExp('^(transaction\\.json|activity\\.json|install-fence\\.json|amcl-signing-runner\\.jar|hap-sign-tool\\.jar|connection-port\\.json)\\.[0-9a-f-]{36}\\.pending-dir$').test(name)) {
          const directory = this.root + '/' + name;
          if (fs.statSync(directory).isDirectory()) {
            const files = fs.listFileSync(directory);
            if (files.every((file: string): boolean => file === 'content.pending')) {
              const content = directory + '/content.pending'; if (fs.accessSync(content)) fs.unlinkSync(content);
              fs.rmdirSync(directory);
            }
          }
          continue;
        }
        if (!new RegExp('^key-[0-9a-f]{32}$').test(name)) continue;
        this.signingVault().clearTemporary(this.root + '/' + name);
        for (const file of ['result.json', 'new.p12', 'new.csr', 'restore-input.json', 'source.apk', 'profile-check.p7b', 'profile-check.json']) {
          const path = this.root + '/' + name + '/' + file;
          if (fs.accessSync(path)) fs.unlinkSync(path);
        }
      }
    } catch (_) { /* 文件暂不可访问时保留；不依据外部名称扩大清理范围。 */ }
  }

  /** 成功后清原始包与签名包，保留事务和诊断小文件；旧事务包在下次成功时一并回收。 */
  private cleanPackages(): void {
    try {
      // 成功后释放活动导入副本；预检未开始安装的副本由其页面生命周期单独管理。
      if(this.importSource!==undefined) {
        this.releaseSelection(this.importSource);
        this.importSource=undefined;
      }
      const tasks = this.root + '/tasks';
      if (!fs.accessSync(tasks)) return;
      for (const id of fs.listFileSync(tasks)) {
        if (!new RegExp('^[0-9a-f]{32}$').test(id)) continue;
        for (const name of ['unsigned.hap', 'signed.hap']) {
          const path = tasks + '/' + id + '/' + name;
          if (fs.accessSync(path)) fs.unlinkSync(path);
        }
      }
    } catch (_) { /* 清理失败不撤销已确认的安装成功，下次维护可重试。 */ }
  }

  /**
   * 显式核实只观察或撤销原执行权，不重派。未知持久化先重新可靠提交再恢复业务；
   * BMS成功还须真实已装身份，旧script protocol1保持unknown而不伪造新CAS能力。
   */
  async reconcileInstallation(allowRevoke: boolean = true): Promise<void> {
    if (this.busy || !this.foreground) return;
    if (this.storageBlocked) {
      const loaded = this.repository.load();
      if (loaded === undefined) throw new Error('更新记录缺失，请保留现场核实');
      const committed = this.repository.commit(loaded, loaded.revision ?? 0);
      this.transaction = committed; this.storageBlocked = false; this.failure = ''; this.publish();
    }
    const task = this.state();
    if (task === undefined || (!this.installationPending() && !this.fenceBlocked() && !this.completionPending())) return;
    this.busy = true;
    const identity = this.executionIdentity(task);
    try {
      // 冷Verified不能凭持久布尔清计划：先核当前包、UID、source/product，再只观察原终态。
      if(task.phase===SideloadUpdatePhase.Verified || task.phase===SideloadUpdatePhase.Superseded) {
        const current=this.supersedingIdentity(task);
        if(!this.installedTargetMatches(task) && current===undefined)throw new Error('当前安装身份与待收尾App事务不符，保留原计划');
        const terminal=await this.executor.observe(identity, true);
        if(!terminal.safeToRelease || terminal.installId!==identity.installId || terminal.nonce!==identity.nonce ||
          task.completion!==undefined && !this.sameTerminal(task.completion,terminal))throw new Error('原安装终态尚未核实，保留完成交接');
        const next=this.state()!;
        if(next.completion===undefined || current!==undefined&&next.completion.mode==='target'){
          next.completion=this.makeCompletion(next,terminal,current);next.phase=current===undefined?SideloadUpdatePhase.Verified:SideloadUpdatePhase.Superseded;this.save(next);
        }
        await this.finishCompletion(terminal);
        return;
      }
      let proof = allowRevoke ? await this.executor.revoke(identity) : await this.executor.observe(identity, true);
      if (allowRevoke && !proof.safeToRelease) proof = await this.executor.observe(identity, true);
      this.activity.recordCheck('bms', proof.kind, proof.code);
      this.activity.recordCheck('restart', task.installedIdentityVerified === true ? 'confirmed' : 'pending');
      if (!proof.safeToRelease || proof.installId !== identity.installId || proof.nonce !== identity.nonce ||
        (proof.kind === 'bms-success' && (!this.installSucceeded(proof) || task.installedIdentityVerified !== true))) {
        const next = this.state()!;
        next.error = task.installedIdentityVerified === true ? '目标版本已运行，旧安装执行权仍待核实' : proof.message;
        this.transition(SideloadUpdatePhase.ConfirmationPending, next); return;
      }
      const next = this.state()!;
      // 外部覆盖也可能装上同一个目标；目标身份不能把已撤销或失败的这一次安装改写成成功。
      const installed = next.installedIdentityVerified === true && this.installSucceeded(proof);
      if (installed) {
        const current=this.installedTargetMatches(next)?undefined:this.supersedingIdentity(next);
        if(!this.installedTargetMatches(next)&&current===undefined){next.error='旧目标曾被确认，但当前实际包不匹配，保留原执行权核实';this.transition(SideloadUpdatePhase.ConfirmationPending,next);return;}
        next.error = ''; next.confirmedAt = Date.now(); next.completion=this.makeCompletion(next,proof,current);
        this.transition(current===undefined?SideloadUpdatePhase.Verified:SideloadUpdatePhase.Superseded, next);
      }
      else {
        next.error = next.installedIdentityVerified === true ? '目标版本已存在，但本次系统安装未成功，请核对当前版本' :
          (proof.kind === 'revoked' || proof.kind === 'pre-install-failed' ? '安装执行权已安全撤销，可重试更新' : '系统已确认本次安装失败，原应用已保留');
        next.failedPhase = task.phase; next.recoveryAction = 'retry'; this.transition(SideloadUpdatePhase.Failed, next);
      }
      // Verified/Failed已由权威平台proof保存；日志IO失败只阻断安全收尾并留可重试原件，
      // 不能经过普通fail路径改写该BMS事实。下一次核实仍消费相同执行权与固定终态。
      await this.activity.waitForFinishAsync();
      if(installed){await this.finishCompletion(proof);return;}
      this.executor.complete(identity, proof, installed);
      // 冷启动核实也可能证明原worker从未取得执行权；沿用同一专用收尾，不依赖当前UI阶段猜测。
      if (!installed && proof.bmSubmitted === false && (proof.kind === 'pre-install-failed' || proof.kind === 'revoked')) {
        this.closeNoInvocationRuntimePlan(next);
      }
      try { await this.executor.cleanupPayload(identity); } catch (_) { this.record('清理待重试', '安装载荷暂未清理，已保留诊断'); }
      this.releaseInstallGates();
      this.confirmOnForeground = false;
    } finally {
      this.busy = false; this.executor.releaseProcessLeases(identity); await this.connection.close(); this.publish();
    }
  }

  /** 两层租约一起结束；幂等用于安装异常、新进程确认和明确失败后的重试。 */
  private releaseInstallGates(): void {
    const release = this.releaseFiles; this.releaseFiles = undefined; release?.();
  }

  /**
   * 安装内容与固定可信定位组成同一身份；镜像 ready/租约只影响传输可用性，不代表换包。
   * 官网 URL 自带摘要与文件名，旧事务缺失时不凭相同 tag/code 扩大其可信范围。
   */
  private sameAssetIdentity(left: SideloadUpdateAsset, right: SideloadUpdateAsset): boolean {
    return left.tag === right.tag && left.versionCode === right.versionCode && left.versionName === right.versionName &&
      left.product === right.product && left.name === right.name && left.sha256 === right.sha256 &&
      left.sizeBytes === right.sizeBytes && left.legacyUniversal === right.legacyUniversal &&
      left.url === right.url && left.websiteUrl === right.websiteUrl && left.releaseKind === right.releaseKind &&
      left.source === right.source && left.artifactId === right.artifactId && JSON.stringify(left.baseStable) === JSON.stringify(right.baseStable);
  }
  /** 仅供已有高层计划的原owner重试比较；不可替代新来源准入或原件SHA的实际文件核验。 */
  private samePlanContent(left: SideloadUpdateAsset,right: SideloadUpdateAsset): boolean {
    return left.sha256===right.sha256 && left.product===right.product && left.versionName===right.versionName &&
      left.versionCode===right.versionCode && left.name===right.name;
  }

  /** 高层 App/JDK 计划只接收当前已冻结原件的实际包内能力，路径与秘钥不进入此公开身份。 */
  private jdkTarget(task: SideloadUpdateTransaction): AppJdkUpdateTarget {
    return {product:task.asset.product,versionName:task.asset.versionName,versionCode:task.asset.versionCode,
      sha256:task.asset.sha256,sourceRevision:task.asset.sourceRevision ?? task.expectedPayloadIdentity,
      runtimeHostProtocols:task.asset.runtimeHostProtocols?.slice() ?? [1],runtimePlanProtocol:task.asset.runtimePlanProtocol ?? 0,
      runtimeRequiredCapabilities:task.asset.runtimeRequiredCapabilities?.slice(),runtimeRequiredMajors:task.asset.runtimeRequiredMajors?.slice()};
  }
  /** 用户意图只绑定逻辑App事务和不可变原件，重试Attempt不更换这份身份。 */
  private appBinding(task: SideloadUpdateTransaction): AppUpdateBinding {
    return {transactionId:task.id,assetSha256:task.asset.sha256,product:task.asset.product,versionName:task.asset.versionName,versionCode:task.asset.versionCode};
  }
  /** CLI 返回、重启和包版本都不能单独证明本轮系统安装成功。 */
  private installSucceeded(proof: InstallExecutionObservation): boolean {
    return proof.safeToRelease && proof.bmSubmitted && proof.kind === 'bms-success' && proof.code === 0;
  }
  /** 只保存重核所需终态字段；原始账号/证书/远端日志不进入完成记录。 */
  private makeCompletion(task: SideloadUpdateTransaction,proof: InstallExecutionObservation,superseder?: AppUpdateSuperseder): SideloadUpdateCompletion {
    if(!this.installSucceeded(proof) || proof.installId!==(task.installId ?? '') || proof.nonce!==task.restartNonce || task.installedIdentityVerified!==true)throw new Error('App完成证明不属于本事务');
    const event: AppUpdateCompletionEvent={transactionId:task.id,assetSha256:task.asset.sha256,product:task.asset.product,
      versionName:task.asset.versionName,versionCode:task.asset.versionCode,installId:proof.installId,sourceRevision:task.expectedPayloadIdentity,
      uid:task.beforeUid,verifiedAt:task.confirmedAt,runtimeIntentId:task.runtimeIntentId};
    return {schema:1,event:event,mode:superseder===undefined?'target':'superseded',superseder:superseder,
      terminalKind:proof.kind,terminalCode:proof.code,terminalBmSubmitted:proof.bmSubmitted,
      executionReleased:false,runtimeClosed:false,subscriptionCommitted:false,intentConfirmed:false,done:false};
  }
  private sameTerminal(value: SideloadUpdateCompletion,proof: InstallExecutionObservation): boolean {
    return value.terminalKind===proof.kind && value.terminalCode===proof.code && value.terminalBmSubmitted===proof.bmSubmitted &&
      value.event.installId===proof.installId;
  }
  /** 每次冷重入重新读系统及当前包内资料，不能以旧installedIdentityVerified代替现状。 */
  private installedTargetMatches(task: SideloadUpdateTransaction): boolean {
    const info=bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
    const profile=JSON.parse(new util.TextDecoder().decodeWithStream(this.context.resourceManager.getRawFileContentSync('product-profile.json'))) as Record<string,Object>;
    const product=profile['name']==='default'?'sideload':profile['name'];
    return info.name==='com.amcl.launcher' && info.versionCode===task.asset.versionCode && info.versionName===task.asset.versionName &&
      info.appInfo.uid===task.beforeUid && profile['sourceRevision']===task.expectedPayloadIdentity && product===task.asset.product;
  }
  /** 更高code维修包只收原执行权；当前真实UID/product/source必须合格，不把它冒作原目标。 */
  private supersedingIdentity(task: SideloadUpdateTransaction,historical: boolean = false): AppUpdateSuperseder | undefined {
    if(task.installedIdentityVerified!==true&&!historical)return undefined;
    const info=bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
    const profile=JSON.parse(new util.TextDecoder().decodeWithStream(this.context.resourceManager.getRawFileContentSync('product-profile.json'))) as Record<string,Object>;
    const product=profile['name']==='default'?'sideload':profile['name'],source=profile['sourceRevision'];
    const protocols=(profile['runtimeHostProtocols']===undefined?[1]:profile['runtimeHostProtocols']) as number[];
    if(info.name!=='com.amcl.launcher'||(historical?info.versionCode<task.asset.versionCode:info.versionCode<=task.asset.versionCode)||info.appInfo.uid!==task.beforeUid||product!==task.asset.product||
      typeof info.versionName!=='string'||info.versionName.length===0||typeof source!=='string'||!new RegExp('^[0-9a-f]{40}$').test(source)||
      !Array.isArray(protocols)||protocols.length===0||protocols.length>8||protocols.some((value: number,index: number): boolean=>!Number.isInteger(value)||value<1||value>999||protocols.indexOf(value)!==index))return undefined;
    return {product:task.asset.product,versionName:info.versionName,versionCode:info.versionCode,uid:info.appInfo.uid,sourceRevision:source,runtimeHostProtocols:protocols.slice()};
  }
  /**
   * 仅无fence、无高层计划、无新绑定的旧Verified可作纯历史归档。当前非低code且身份已变化、同UID/product/source
   * 必须独立核实；不推断旧BMS、不给后来新intent发事件，也不要求旧asset具有新增字段。
   */
  private migrateLegacySuperseded(): void {
    const task=this.state();
    if(task===undefined||task.phase!==SideloadUpdatePhase.Verified||task.completion!==undefined||task.runtimeIntentId!==undefined||
      this.fenceBlocked()||AppJdkUpdatePlanRuntime.pending(this.context))return;
    // 当前仍精确运行原目标时沿用既有历史终态，不制造一次新的维修接管或完成事件。
    if(this.installedTargetMatches(task))return;
    const current=this.supersedingIdentity(task,true);if(current===undefined)return;
    task.phase=SideloadUpdatePhase.Superseded;task.legacySuperseded={schema:1,current:current,recordedAt:Date.now()};
    task.error='原已终结更新仅作历史归档，不确认本次新安装，也不授予新的JDK续作许可';this.save(task);
  }
  private sameSuperseder(left: AppUpdateSuperseder | undefined,right: AppUpdateSuperseder | undefined): boolean {
    return left!==undefined&&right!==undefined&&JSON.stringify(left)===JSON.stringify(right);
  }
  /**
   * 原事务内逐步确认关键完成义务。每个effect后可靠写步骤；死亡后重入同一身份幂等执行。
   * 高层sidecar和JDK意图在可等待远端清理之前收尾，AppStorage仅在最后通知UI。
   */
  private async finishCompletion(proof: InstallExecutionObservation): Promise<void> {
    let task=this.state()!;
    if(!this.installSucceeded(proof) || (task.phase!==SideloadUpdatePhase.Verified&&task.phase!==SideloadUpdatePhase.Superseded) || task.completion===undefined ||
      (task.completion.mode==='target'?!this.installedTargetMatches(task):!this.sameSuperseder(task.completion.superseder,this.supersedingIdentity(task))) ||
      !this.sameTerminal(task.completion,proof))throw new Error('App完成交接身份不成立');
    const identity=this.executionIdentity(task);
    // 原终态日志也必须完成耐久交接；失败不改写已知BMS事实，但在释放fence前保留原收尾入口。
    this.activity.finish(task.completion.mode==='target'?LedgerState.SUCCESS:LedgerState.INTERRUPTED,
      task.completion.mode==='target'?'已核实原App/BMS终态，必要交接按原事务继续':'维修版本已核实原执行权，不宣称旧目标仍在运行');
    await this.activity.waitForFinishAsync();
    if(!task.completion.executionReleased || this.fenceBlocked()) {
      this.executor.complete(identity,proof,true);task.completion.executionReleased=true;this.save(task);task=this.state()!;
    }
    if(!task.completion!.runtimeClosed || AppJdkUpdatePlanRuntime.pending(this.context)) {
      if(task.completion!.mode==='superseded')AppJdkUpdatePlanRuntime.superseded(this.context,task.id,this.jdkTarget(task),task.completion!.superseder!);
      else AppJdkUpdatePlanRuntime.verified(this.context,task.id,this.jdkTarget(task));
      task.completion!.runtimeClosed=true;this.save(task);task=this.state()!;
    }
    if(!task.completion!.subscriptionCommitted) {
      if(task.completion!.mode==='target' && AppUpdatePolicy.releaseKind(task.beforeVersionName ?? '',task.beforeReleaseKind)==='developer' && AppUpdatePolicy.releaseKind(task.asset.versionName,task.asset.releaseKind)!=='developer') {
        const applied=await new PreferenceManager(this.context).commitAppUpdateChannel(AppUpdatePolicy.channel(task.updateChannel ?? 'stable'),task.subscriptionRevision);
        task.completion!.subscriptionResult=applied?'applied':'newer-selection-or-legacy';
      }else task.completion!.subscriptionResult='not-required';
      task.completion!.subscriptionCommitted=true;this.save(task);task=this.state()!;
    }
    this.releaseInstallGates();
    if(!task.completion!.intentConfirmed) {
      if(task.runtimeIntentId!==undefined){
        if(task.completion!.mode==='superseded')RuntimeAppDependency.supersedeApp(this.context,task.runtimeIntentId,this.appBinding(task));
        else RuntimeAppDependency.markAppVerified(this.context,task.completion!.event);
      }
      task.completion!.intentConfirmed=true;this.save(task);task=this.state()!;
    }
    if(!task.completion!.done){task.completion!.done=true;this.save(task);}
    if(task.completion!.mode==='target')AppStorage.setOrCreate<boolean>('amclSideloadUpdateCompleted',true);
    this.confirmOnForeground=false;
    // 远端payload是可再生清理义务，不再隔断关键完成事件的持久交接。
    try {await this.executor.cleanupPayload(identity);}catch(_){this.record('清理待重试','更新已完成，远端候选清理保留诊断');}
    this.cleanPackages();this.publish();
    this.cleanupOrphanImports_();
  }
  /** 首页冷启动可以重放匹配的完成事件；不撤销或重新派发尚在安装中的事务。 */
  async resumeVerifiedCompletion(): Promise<void> {
    this.migrateLegacySuperseded();
    if((this.transaction?.phase===SideloadUpdatePhase.Verified||this.transaction?.phase===SideloadUpdatePhase.Superseded) && (this.completionPending()||this.fenceBlocked()))await this.reconcileInstallation(false);
  }
  private completionPending(): boolean {
    if(this.transaction?.phase!==SideloadUpdatePhase.Verified&&this.transaction?.phase!==SideloadUpdatePhase.Superseded)return false;
    if(this.transaction.completion!==undefined && !this.transaction.completion.done)return true;
    try{return AppJdkUpdatePlanRuntime.pending(this.context);}catch(_){return true;}
  }
  /** 兼容单要求历史事务；新用户意图以整个支持集合为准，不能丢失第二个JDK的依赖。 */
  private requirements(task: SideloadUpdateTransaction): number[] {
    return task.requiredHostProtocols?.slice() ?? (task.requiredHostProtocol===undefined ? [] : [task.requiredHostProtocol]);
  }

  /**
   * 只有高层owner确认尚未开始切槽才可回收准备计划。签名/准备的在途Promise先退出；
   * restoring或未知现场由桥拒绝回收并继续保留，取消不能伪造整个跨系统事务已经结束。
   */
  private closePreparedRuntimePlan(task: SideloadUpdateTransaction | undefined): void {
    if (task === undefined || !new RegExp('^[0-9a-f]{40}$').test(task.asset.sourceRevision ?? task.expectedPayloadIdentity)) return;
    try { AppJdkUpdatePlanRuntime.cancelBeforeRestore(this.context,task.id,this.jdkTarget(task)); }
    catch (_) { AppLogger.warn('SideloadUpdate','已保留发生切槽或尚未核实的App/JDK计划',undefined,LOG_DOMAIN_DOWNLOAD); }
  }

  /** 调用方必须已通过Executor.complete核实NoInvocation；桥仍会独立拒绝任何已改槽或未知现场。 */
  private closeNoInvocationRuntimePlan(task: SideloadUpdateTransaction | undefined): void {
    if(task===undefined)return;
    try {AppJdkUpdatePlanRuntime.cancelNoInvocation(this.context,task.id,this.jdkTarget(task));}
    catch (_) {AppLogger.warn('SideloadUpdate','未派发系统安装，但JDK计划已有变化或仍待核实，继续保留',undefined,LOG_DOMAIN_DOWNLOAD);}
  }

  /** 原安装基线也是复用条件；UID、发行名或编号改变后必须重新建立事务和签名证明。 */
  private sameInstalledBaseline(task: SideloadUpdateTransaction): boolean {
    const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
    return task.beforeVersionCode === info.versionCode && task.beforeUid === info.appInfo.uid &&
      task.beforeVersionName === info.versionName;
  }

  /**
   * 签名前、各异步返回及安装 Guard 重核同一冻结目标和持久 owner；Java 只能证明原件
   * 符合 job，不能代替这里对“用户本次选择”与 job/执行事务的绑定。只抛错，不撤销 fence。
   */
  private assertTargetBinding(task: SideloadUpdateTransaction): void {
    const current = this.state(); const target = this.attemptTarget;
    if (task.asset.source === 'private-trial' && (!this.isPrivateTrial(task.asset) || !this.importSource?.trial ||
      !this.sameAssetIdentity(task.asset, this.importSource.trial.asset))) {
      throw new InstallExecutionError('preparation', '请重新验证测试包授权');
    }
    if (target === undefined || !this.sameAssetIdentity(task.asset, target) ||
      current === undefined || current.id !== task.id || !this.sameAssetIdentity(current.asset, target) ||
      current.ownerAttemptId !== this.attemptId || task.ownerAttemptId !== this.attemptId ||
      !this.sameInstalledBaseline(task) || !this.sameInstalledBaseline(current) ||
      task.sameVersionTest || (task.updateChannel ?? 'stable') !== this.attemptChannel) {
      throw new InstallExecutionError('preparation', '更新目标或当前安装身份已改变，请重新检查更新');
    }
  }

  /**
   * 重试关系仅是诊断元数据，不授予更新许可。调用方须明确传当前活动id，且该活动
   * 必须绑定到原持久事务的可继续阶段。当前候选还需按完整安装资产身份匹配，不能
   * 用相同标题/versionName把不同版本或同tag换包连成重试；Activity再核实失败结局。
   * 旧清单若尚无delivery摘要、需联网解析，保守省略重试关系，仍立即独立开账，
   * 不为获得可选关联延迟正常流程，也不事后改写已记录manifest。
   */
  private retryActivityForTarget(requested: number, requestedVersion: string): number {
    if (!Number.isSafeInteger(requested) || requested <= 0 || requested !== this.activity.activityId()) return 0;
    const task = this.state();
    if (task === undefined || task.activityId !== requested ||
      [SideloadUpdatePhase.Failed, SideloadUpdatePhase.Cancelled, SideloadUpdatePhase.Downloaded,
        SideloadUpdatePhase.Ready, SideloadUpdatePhase.AwaitingRestart].indexOf(task.phase) < 0 ||
      task.sameVersionTest) return 0;
    if (this.manifest === undefined || this.manifest.delivery === undefined) return 0;
    let candidate: SideloadUpdateAsset;
    try { candidate = GitHubUpdateAssetResolver.fromDelivery(this.manifest, ProductBuildProfile.product); }
    catch (_) { return 0; }
    const asset = task.asset;
    // 显示版本只作完整性附加核对；tag/code/product/摘要等资产身份仍须全部匹配。
    if (candidate.versionName !== requestedVersion) return 0;
    return this.sameAssetIdentity(candidate, asset) && this.sameInstalledBaseline(task) ? requested : 0;
  }

  // 以下前置授权和唯一推进器由原VM迁入；UI只观察其公开快照。
  /** 一次显式更新在首个await前开账并建立新许可；重复/忙态不另建推进器。 */
  private startWorkflow(retryOf: number = 0): void {
      if (this.working || this.finishing || this.isBusy() || this.storageBlocked) return;
      if (ProductBuildProfile.storeChannel) { this.message = '请通过应用市场更新'; return; }
      if (this.phase === SideloadUpdatePhase.Installing) { this.message = '系统正在安装，请等待应用重新打开'; return; }
      if (this.phase === SideloadUpdatePhase.ConfirmationPending) { this.reconcile(); return; }
      if (this.phase === SideloadUpdatePhase.Verified &&
        (this.manifest === undefined || (!UpdateChecker.canInstall(this.manifest,this.manifest.updateChannel ?? 'stable') && this.importSource === undefined))) return;
      // 先撤下上一轮内存候选。异步解析完成前 advance 不得凭旧 Ready/Downloaded 事务推进。
      const refreshSigning = this.signingIssue === SigningPreparationIssue.Material || this.recoveryAction === 'material';
      this.attemptTarget = undefined;
      try { this.beginAttempt(this.version, true, retryOf); }
      catch (error) { this.message = (error as Error).message; return; }
      this.materialRenewalAttempted = false;
      if (refreshSigning) this.refreshSigningMaterial = true;
      this.epoch++; this.automatic = true; this.working = true;
      this.signingIssue = SigningPreparationIssue.None;
      this.message = '正在核实更新版本'; this.failure = ''; this.connectionReady = false;
      this.connectionRetry = false; this.connectionAttempts = 0;
      this.accountReady = false; this.accountRetry = false; this.loginCancelled = false;
      this.needsLogin = false; this.loginReason = ''; this.clearConnectionTimer();
      const epoch = this.epoch;
      // 三条异步链独立推进；有旧证书也必须检查账号，未打开调试不影响用户先完成登录。
      this.downloadWorkflow(epoch);
      this.checkConnection();
      this.checkAccount();
    }

  /** 在线核实本轮账号，Missing/Expired转官方登录；网络故障保留凭据与重试能力。 */
  async checkAccount(): Promise<void> {
      if (!this.automatic || this.checkingAccount || this.finishing || this.loginVisible || this.loginCancelled) return;
      const epoch = this.epoch;
      this.checkingAccount = true; this.accountReady = false; this.accountRetry = false;
      // 本次核验决定是否需要交互登录；网络暂态不得沿用上一次的登录请求。
      this.needsLogin = false;
      this.accountMessage = '正在检查华为登录状态'; this.publish();
      try {
        const status = await this.auth.restore();
        if (!this.active(epoch)) return;
        if (status === DeveloperAuthState.Valid) {
          this.accountReady = true; this.needsLogin = false;
          this.accountMessage = '华为登录有效，将自动校验签名配置并继续更新';
        } else if (status === DeveloperAuthState.Missing || status === DeveloperAuthState.Expired) {
          this.loginReason = status === DeveloperAuthState.Expired ? '华为登录已过期，请重新登录后继续更新' :
            '尚未登录华为账号，请登录后继续更新';
          this.accountMessage = this.loginReason; this.needsLogin = true;
        } else if (status !== DeveloperAuthState.Cancelled) {
          this.accountMessage = '暂时无法核实登录状态，请稍后重试'; this.accountRetry = true;
        }
      } catch (_) {
        if (this.active(epoch)) { this.accountMessage = '暂时无法核实华为登录状态，请重试'; this.accountRetry = true; }
      } finally { if (epoch === this.epoch) this.checkingAccount = false; }
      if (!this.active(epoch)) return;
      this.activity.recordCheck('account', this.accountReady ? 'verified' : this.needsLogin ? 'missing' : 'unavailable');
      this.record('账号检查', this.accountMessage);
      if (this.needsLogin) await this.login();
      else if (this.accountReady) await this.advance();
    }

  /** 只为匹配本轮代次的候选排队，原件复用不复用旧活动或安装许可。 */
  private async downloadWorkflow(epoch: number): Promise<void> {
      const service = this;
      try {
        if (this.manifest === undefined) throw new Error('请返回检查更新后重试');
        // 无论是否有缓存，都先经产品解析器取得本次完整候选。解析后复制，防止外部对象
        // 在排队/账号授权期间变化；镜像健康和临时 lease 不属于安装内容身份。
        const resolved = this.importSource?.asset ?? await GitHubUpdateAssetResolver.resolve(this.manifest, ProductBuildProfile.product);
        if (!this.active(epoch)) return;
        const asset = JSON.parse(JSON.stringify(resolved)) as SideloadUpdateAsset;
        this.attemptChannel = this.manifest.updateChannel ?? 'stable';
        const state = service.state();
        const reusable = state !== undefined && this.sameAssetIdentity(state.asset, asset) &&
          this.sameInstalledBaseline(state) && !state.sameVersionTest &&
          (state.updateChannel ?? 'stable') === this.attemptChannel &&
          (state.phase === SideloadUpdatePhase.Downloaded || state.phase === SideloadUpdatePhase.AwaitingRestart ||
            state.phase === SideloadUpdatePhase.Ready);
        // 真实原件仍须同时符合大小与摘要；Ready 不能只凭旧签名证明跳过此处。
        const cached = reusable && state !== undefined && fs.accessSync(state.unsignedPath) &&
          fs.statSync(state.unsignedPath).size === asset.sizeBytes && await SideloadFiles.sha256(state.unsignedPath) === asset.sha256;
        if (!this.active(epoch)) return;
        if (cached && state !== undefined) {
          this.activity.recordCheck('source', 'cache', state.asset.sizeBytes);
          this.gate.assertNoGame(this.context.filesDir);
          if (this.installationPending() || this.fenceBlocked()) throw new Error('请先核实上一次安装结果');
          state.activityId = this.activity.activityId(); state.ownerAttemptId = this.attemptId;
          state.requiredHostProtocol=this.requiredHostProtocol || undefined;
          state.requiredHostProtocols=this.requiredHostProtocols.length>0 ? this.requiredHostProtocols.slice() : undefined;
          state.runtimeIntentId=this.runtimeIntentId;
          state.subscriptionRevision=this.subscriptionSnapshotSet?this.subscriptionRevision:state.subscriptionRevision;
          if(state.phase===SideloadUpdatePhase.Ready && this.requiredHostProtocols.some((value: number): boolean =>
            (state.asset.runtimeHostProtocols ?? [1]).indexOf(value)<0)) state.phase=SideloadUpdatePhase.Downloaded;
          this.save(state);
          if(state.runtimeIntentId!==undefined)RuntimeAppDependency.bindApp(this.context,state.runtimeIntentId,this.appBinding(state));
          this.attemptTarget = asset;
          this.assertTargetBinding(state);
        } else {
          await service.download(asset);
        }
        if (this.active(epoch)) { this.synchronize(); await this.advance(); }
      } catch (error) {
        if (this.active(epoch)) {
          this.failure = (error as Error).message; this.message = this.failure; this.working = false; this.automatic = false;
          service.finishAttempt(this.failure, service.state()?.phase === SideloadUpdatePhase.Cancelled);
          this.phase = service.state()?.phase === SideloadUpdatePhase.Cancelled ? 'cancelled' : 'failed';
          this.invalidateLoginEffect(); this.loginBusy = false; this.loginVisible = false; this.loginUrl = ''; this.clearConnectionTimer();
          service.connection.close();
        }
      }
    }

  /** 前台有界发现/完整信任验证；旧代次结果不向新尝试写入UDID或就绪事实。 */
  async checkConnection(): Promise<void> {
      if (this.checking || this.finishing || !this.automatic || !this.foreground) return;
      const epoch = this.epoch;
      this.clearConnectionTimer();
      this.checking = true; this.connectionReady = false;
      this.connectionAttempts++;
      this.connectionMessage = '正在检查开发者调试连接，请留意系统授权提示'; this.publish();
      try {
        if (this.runtimeConnectionReset !== undefined) await this.runtimeConnectionReset;
        // 回收等待期间可再次换代/后台；新检查只在当前许可和窗口事实仍成立时启动。
        if (!this.active(epoch) || !this.foreground) return;
        this.connection.setDevicePort(this.port);
        const udid = await this.connection.check();
        if (!this.active(epoch)) return;
        this.udid = udid; this.connectionReady = true;
        this.port = String(this.connection.currentPort());
        this.connectionMessage = '开发者选项、无线调试和设备信任已通过连接验证';
        this.activity.recordCheck('device', 'verified');
        this.record('调试连接', '自动检查及设备信任验证通过');
        this.synchronize();
        await this.advance();
      } catch (error) {
        if (this.active(epoch)) {
          this.port = String(this.connection.currentPort());
          this.connectionMessage = (this.connection.discoveryMethod === 'local-discovery' ? '已自动获取本机端口。' : '') + (error as Error).message;
          // 信任提示被拒绝或等待结束后不反复唤起系统授权；端口尚未发现最多自动检查三次。
          const status = this.connection.trustResult;
          this.connectionRetry = status === 'refused' || status === 'timeout' ||
            this.connectionMessage.includes('调试提示') || this.connectionAttempts >= 3;
          if (status === 'refused' || status === 'timeout') {
            // 终态会话不能复用于下一次检查。停止的只是本应用启动的私有 host。
            this.activity.recordCheck('device', status, status === 'refused' ? 3 : 2);
            await this.connection.close().catch((): void => {});
            if (!this.active(epoch)) return;
          } else {
            this.activity.recordCheck('device', this.connectionRetry ? 'blocked' : 'retry', this.connectionAttempts);
          }
          this.activity.event('调试连接', this.connectionMessage);
        }
      } finally {
        if (epoch === this.epoch) {
          this.checking = false;
          // 下载和登录可能都已经结束。不能寄望下一次进度事件刷新转圈和手动复检按钮。
          if (this.active(epoch)) this.publish();
          // 用户在系统弹窗允许或开启无线调试后，自动重试实际连接，无需再手动推进流程。
          if (this.active(epoch) && this.foreground && !this.connectionReady && !this.connectionRetry) {
            this.connectionTimer = setTimeout((): void => { this.connectionTimer = -1; this.checkConnection(); }, 5000);
          }
        }
      }
    }

  /** 用户明确复检启动新一组有界尝试，不重复下载。 */
  retryConnection(): void {
      if (this.checking) return;
      if (this.runtimeConnectionResetFailed) this.resetRuntimeConnection();
      this.connectionRetry = false; this.connectionAttempts = 0; this.checkConnection();
    }

  /** 仅打开公开系统设置入口，helper往返保留Attempt，不读/代改安全开关。 */
  async openDebugSettings(): Promise<boolean> {
      if (this.context === undefined || this.finishing) return false;
      this.connectionReady = false;
      this.connectionRetry = false; this.connectionAttempts = 0;
      this.connectionMessage = '请在开发者选项中开启无线调试，返回 AMCL 后会自动检查并继续';
      for (const uri of ['system_wireless_commissioning:', 'system_and_updates:', 'settings:']) {
        try {
          await this.context.startAbility({ bundleName: 'com.huawei.hmos.settings',
            abilityName: 'com.huawei.hmos.settings.MainAbility', uri: uri });
          return true;
        } catch (_) { /* 深链不可用时只回退公开设置入口，不修改任何系统开关。 */ }
      }
      this.connectionMessage = '无法直接打开设置，请手动进入“设置 → 系统 → 开发者选项”开启无线调试';
      return false;
    }

  /** 每轮最多一个连接复检timer；后台、取消及旧绑定回收都解除。 */
  private clearConnectionTimer(): void {
      if (this.connectionTimer >= 0) clearTimeout(this.connectionTimer);
      this.connectionTimer = -1;
    }

  /**
   * 官方登录effect捕获独立会话对象和代次。同Attempt关闭/重开与Runtime重绑都会退役旧effect；
   * 旧begin返回不再通过this.auth getter清理，避免把新会话当成旧会话关闭。
   */
  async login(): Promise<void> {
      if (this.loginBusy || this.finishing || !this.automatic) return;
      const epoch = this.epoch;
      this.invalidateLoginEffect();
      const effect = this.loginEffectGeneration;
      this.loginCancelled = false; this.accountReady = false;
      this.needsLogin = true;
      if (!this.loginReason) this.loginReason = '请登录华为账号以继续更新';
      this.accountMessage = this.loginReason;
      this.loginBusy = true; this.loginVisible = true; this.loginUrl = '';
      this.loginMessage = '正在建立安全登录会话…'; this.publish();
      let capturedAuth: DeveloperAuthSession | undefined = undefined;
      try {
        // 私有登录目录初始化也可能失败，仍进入本effect的固定错误投影，不让异常穿出命令入口。
        const auth = this.auth;
        capturedAuth = auth;
        const url = await auth.begin((success: boolean, message: string): void => {
          if (!this.loginEffectCurrent(epoch, effect, auth)) return;
          // 消费终态一次。成功保留已验证的captured Auth供签名使用；失败关闭本对象并允许显式重登。
          this.loginEffectGeneration++;
          if (!success) { auth.close(); this.authSession = undefined; }
          this.loginMessage = message;
          this.loginBusy = false; this.loginVisible = !success; this.loginUrl = '';
          this.needsLogin = !success;
          this.accountReady = success && auth.signedIn(); if (this.accountReady) this.accountRetry = false;
          this.accountMessage = success ? '华为登录已验证，正在准备签名证书' : message;
          this.record('华为授权', this.accountMessage);
          if (success) this.advance();
        });
        if (!this.loginEffectCurrent(epoch, effect, auth)) return;
        this.loginUrl = url; this.loginVisible = true; this.loginMessage = '登录成功后将自动返回并继续更新'; this.publish();
      } catch (_) {
        if (this.loginEffectCurrent(epoch, effect, capturedAuth)) {
          this.invalidateLoginEffect();
          this.loginBusy = false; this.loginVisible = true; this.loginUrl = '';
          this.loginMessage = '无法打开华为授权页面，请检查网络后重试'; this.accountMessage = this.loginMessage; this.publish();
        }
      }
    }

  /** 用户关闭登录只取消此AuthSession，原件下载仍保留，整轮安装等待新的授权。 */
  closeLogin(): void {
      this.invalidateLoginEffect(); this.loginBusy = false; this.loginVisible = false; this.loginUrl = ''; this.needsLogin = true;
      this.accountReady = false; this.loginCancelled = true;
      this.accountMessage = '授权已取消，下载完成后将等待你继续';
      this.record('华为授权', this.accountMessage);
    }

  /** 当前主文档失败撤销旧授权，保留本轮和可恢复Sheet，错误正文不含Token。 */
  loginFailed(message: string): void {
      this.invalidateLoginEffect(); this.loginBusy = false; this.loginUrl = ''; this.loginMessage = message;
      this.needsLogin = true; this.accountReady = false; this.loginVisible = true;
      this.record('华为授权', message);
    }

  /** 只清已经拥有的旧对象，不使用getter初始化新会话；调用处同步撤销旧effect后才允许重开。 */
  private invalidateLoginEffect(): void {
    this.loginEffectGeneration++;
    const previous = this.authSession;
    this.authSession = undefined;
    previous?.close();
  }
  /** begin URL、交换回调、异常都必须同时匹配Attempt代次、登录effect及会话对象。 */
  private loginEffectCurrent(epoch: number, effect: number, auth: DeveloperAuthSession | undefined): boolean {
    return this.active(epoch) && effect === this.loginEffectGeneration && this.authSession === auth;
  }

  /** 签名恢复只属于已明确授权的本轮更新。退到后台、重绑、切换目标或撤销登录都不能换钥。 */
  private assertSigningRecovery(epoch: number, owner: string): void {
    this.assertEffect(epoch, owner);
    if (!this.foreground || !this.hasPresentation()) throw new InstallExecutionError('foreground', '请返回更新页面后继续');
    if (!this.active(epoch) || !this.accountReady || !this.auth.signedIn() || !this.connectionReady ||
      this.loginCancelled || this.loginVisible || !this.udid) {
      throw new SigningPreparationError(SigningPreparationIssue.Permission, '请重新核实开发者授权和设备连接');
    }
    const task = this.state();
    if (task === undefined) throw new InstallExecutionError('preparation', '原更新任务已改变，请重新检查');
    this.assertTargetBinding(task);
  }

  /** 唯一签名/安装pump；锁归finishingEpoch，await后再次核许可、前台和目标。 */
  private async advance(): Promise<void> {
      const service = this;
      if (!this.automatic || this.attemptTarget === undefined || this.finishing || !this.foreground || !this.hasPresentation() || this.loginVisible || this.loginCancelled ||
        !this.connectionReady || service === undefined || service.isBusy()) return;
      const phase = service.state()?.phase;
      if (phase !== SideloadUpdatePhase.Downloaded && phase !== SideloadUpdatePhase.AwaitingRestart && phase !== SideloadUpdatePhase.Ready) return;
      // Unavailable等待用户显式重检；进度/订阅publish不能形成无界账号轮询。
      if (!this.accountReady && this.accountRetry) return;
      // 无论是否保存过签名配置，都不能绕过本轮登录核实；长下载期间过期也会自动重新核实/登录。
      if (!this.accountReady || !this.auth.signedIn()) { await this.checkAccount(); return; }
      this.finishing = true; this.finishingEpoch = this.epoch; this.publish();
      const epoch = this.epoch;
      let waitForLogin: boolean = false;
      let waitForForeground: boolean = false;
      try {
        const owner = this.attemptId;
        const recovered = await this.signingVault().recoverMissingKey(this.context,
          (): void => { this.assertSigningRecovery(epoch, owner); },
          async (stage: SigningVault): Promise<void> => {
            this.record('签名准备', '签名密钥缺失，保留原加密记录并重新核实当前安装身份');
            this.accountMessage = '原签名密钥不可用，正在核实安装身份并重新准备证书';
            await service.prepareMaterial(this.auth, this.udid, stage);
          }, this.signingRetry()?.handoff ?? '');
        if (!this.active(epoch)) return;
        if (!recovered && !service.materialAvailable()) {
          this.accountMessage = '正在获取当前应用的签名证书';
          await service.prepareMaterial(this.auth, this.udid);
          if (!this.active(epoch)) return;
          this.synchronize();
        }
      if (phase === SideloadUpdatePhase.Ready && !(await this.signatureFresh())) this.transition(SideloadUpdatePhase.Downloaded);
      if (this.state()?.phase !== SideloadUpdatePhase.Ready) await service.signPrepared();
        if (!this.active(epoch)) return;
        if (!this.foreground) { waitForForeground = true; this.message = '安装包已准备好，返回 AMCL 后继续'; return; }
      await service.install(epoch);
      } catch (error) {
        if (this.active(epoch)) {
          if (service.state()?.phase === SideloadUpdatePhase.Installing || service.state()?.phase === SideloadUpdatePhase.ConfirmationPending) {
            this.failure = ''; this.message = '安装已派发，等待应用重新打开确认';
            service.record('等待安装确认', '调试连接已结束，保留待确认状态');
          } else if (error instanceof InstallExecutionError && error.kind === 'foreground') {
            waitForForeground = true; this.message = '已暂停安装，返回 AMCL 后继续';
          } else if (DeveloperAuthSession.isExpired(error as Error)) {
            waitForLogin = true; this.accountReady = false; this.needsLogin = true;
            this.loginReason = '华为登录已过期，请重新登录后继续更新'; this.accountMessage = this.loginReason;
          } else {
            this.failure = (error as Error).message; this.message = this.failure;
            // 签名材料准备发生在下载完成之后。只记活动失败会让冷启动误以为仍在等待下一步。
            // 保留已校验的原件和加密草稿，并且只对本轮、派发前的事务提交失败状态。
            const current = service.state();
            if (current !== undefined && current.ownerAttemptId === this.attemptId &&
              current.phase === SideloadUpdatePhase.Downloaded && !this.storageBlocked &&
              !this.installEffectActive && !this.fenceBlocked() && error instanceof SigningPreparationError) {
              current.error = this.failure;
              current.failedPhase = SideloadUpdatePhase.PreparingMaterial;
              current.recoveryAction = 'retry';
              try { this.transition(SideloadUpdatePhase.Failed, current); }
              catch (_) { return; } // 持久化异常由 save 进入存储阻断，不再写第二次。
            } else service.finishAttempt(this.failure);
            // 没有材料只是准备前的正常状态，不能作为“必须导入”的错误依据。
            // 登录仍有效时保留账号成功事实；签名准备统一自动处理，失败只提供重新检查/重试。
            this.offerSigningRetry(error as Error);
            const materialRecovery = service.state()?.recoveryAction === 'material';
            this.signingIssue = error instanceof SigningPreparationError ? error.issue :
              materialRecovery ? SigningPreparationIssue.Material : SigningPreparationIssue.Preparation;
            if (service.state()?.recoveryAction === 'runtime' || service.state()?.recoveryAction === 'package') {
              this.signingIssue = SigningPreparationIssue.None;
            }
            if (this.accountReady) this.accountMessage = '华为登录已验证';
          }
        }
      } finally {
        // 已取消的一轮仍须释放推进锁，否则下一次重试会永久被finishing拦住。
        if (this.finishingEpoch === epoch) { this.finishing = false; this.finishingEpoch = -1; }
        if (epoch === this.epoch && !waitForLogin && !waitForForeground) {
          this.working = false; this.automatic = false; this.publish();
          this.clearConnectionTimer();
          if (this.phase !== SideloadUpdatePhase.Installing) service.connection.close();
        }
      }
      this.publish();
      if (waitForLogin && this.active(epoch)) await this.login();
    }

  /** UI核实命令只观察/撤销旧执行权，不调用第二次安装；失败继续保留保护。 */
  async reconcile(): Promise<void> {
      const epoch = this.epoch;
      if (this.finishing) return;
      this.finishing = true; this.finishingEpoch = this.epoch; this.publish();
      try { await this.reconcileInstallation(); this.failure = ''; }
      catch (error) { this.failure = this.completionPending()?'原安装事实已保留，完成交接待重试：'+(error as Error).message:
        '暂未取得安装回执，请检查无线调试或重新打开 AMCL 后再核实'; this.message = this.failure; }
      finally { if (this.finishingEpoch === epoch) { this.finishing = false; this.finishingEpoch = -1; } this.publish(); }
    }

  /** Promise结果仅能提交给仍获许可且代次相同的Attempt。 */
  private active(epoch: number): boolean { return this.automatic && epoch === this.epoch; }

  /** 显式绑定当前Context；同files域的Ability重建沿用业务状态，旧事件用generation拒绝。 */
  bindRuntime(context: common.UIAbilityContext): number {
    if (context.filesDir !== this.context.filesDir) throw new Error('更新运行环境存储身份不一致');
    if (context !== this.context) {
      this.context = context; this.runtimeGeneration++; this.epoch++;
      this.presentations.clear(); this.foreground = false; this.windowInteractive = false; this.gate.setForeground(false);
      this.checking = false; this.checkingAccount = false; this.connectionReady = false; this.accountReady = false;
      this.connectionRetry = false; this.connectionAttempts = 0;
      this.connectionMessage = '运行环境已重新绑定，等待核实当前调试连接';
      this.accountMessage = '运行环境已重新绑定，等待重新核实华为登录';
      this.clearConnectionTimer(); this.invalidateLoginEffect();
      this.loginBusy = false; this.loginVisible = false; this.loginUrl = ''; this.loginCancelled = false;
      try { this.vault = new SigningVault(context); } catch (_) { this.storageBlocked = true; }
      this.resetRuntimeConnection();
      // 立即通知旧投影退役；旧UI不能等到下一次登录成功才发现自己不再有展示/写命令归属。
      this.publish();
      // 候选解析/原件散列尚未完成时没有可推进的 attemptTarget。Runtime 换代会使旧 await
      // 返回失去写权，必须按新 epoch 重做这段只读核验；继续使用原 Attempt/清单副本，
      // 不重新开账、不从旧 transaction 补造已核实目标，也不重开下载/签名/安装 effect。
      if (this.automatic && this.working && this.attemptTarget === undefined && !this.isBusy() &&
        !this.storageBlocked && !this.installationPending()) this.downloadWorkflow(this.epoch);
    }
    return this.runtimeGeneration;
  }
  runtime(): number { return this.runtimeGeneration; }
  /** 串行回收跨Runtime连接；错误保留给check投影，只有显式重检或新绑定再试，不产生未处理拒绝。 */
  private resetRuntimeConnection(): void {
    const previous = this.runtimeConnectionReset;
    const reset = (previous ?? Promise.resolve()).catch((): void => {}).then((): Promise<void> => this.connection.close());
    this.runtimeConnectionReset = reset; this.runtimeConnectionResetFailed = false;
    reset.catch((): void => { if (this.runtimeConnectionReset === reset) this.runtimeConnectionResetFailed = true; });
  }
  /** Ability是实际前后台事实源，窗口ACTIVE只能更新交互性，不能单独绕过后台。 */
  setAbilityForeground(value: boolean): void {
    this.abilityForeground = value; this.setForeground(this.windowInteractive, this.runtimeGeneration);
    if (value && this.confirmOnForeground && !this.busy) this.reconcileInstallation().catch((): void => {});
  }
  /** UI端口输入只改变本轮待验证值，网络连接仍经SideloadConnection严格校验。 */
  setPort(value: string): void { this.port = value; }

  attachPresentation(id: string): void { this.presentations.set(id, true); this.gate.setForeground(this.foreground); }
  detachPresentation(id: string): void { this.presentations.delete(id); this.gate.setForeground(this.foreground && this.hasPresentation()); }
  /** 写命令与窗口事实必须来自当前Runtime下仍挂载的专属展示面，UUID不充当永久许可。 */
  ownsPresentation(id: string, generation: number): boolean {
    return generation === this.runtimeGeneration && this.presentations.has(id);
  }
  private hasPresentation(): boolean { return this.presentations.size > 0; }
  private installationPending(): boolean {
    const p = this.transaction?.phase;
    return p === SideloadUpdatePhase.Installing || p === SideloadUpdatePhase.ConfirmationPending || p === SideloadUpdatePhase.DispatchIntent;
  }
  /** 开始命令只有一个Owner；忙态附着当前快照而非另建VM推进器。 */
  requestUpdate(params: SideloadUpdatePageParams, retryOf: number = 0): string {
    if (this.storageBlocked || this.installationPending() || this.fenceBlocked() || this.completionPending()) { this.reconcile(); this.publish(); return 'reconciling'; }
    if (this.working || this.finishing || this.isBusy()) return 'attached';
    const required=params.requiredHostProtocol ?? 0;
    if(!Number.isInteger(required) || required<0 || required>999)return 'rejected';
    this.requiredHostProtocol=required;
    const requirements=params.requiredHostProtocols ?? (required>0 ? [required] : []);
    if(!Array.isArray(requirements) || requirements.length>8 || requirements.some((value: number,index: number): boolean =>
      !Number.isInteger(value) || value<1 || value>999 || requirements.indexOf(value)!==index) || (required>0 && requirements.indexOf(required)<0))return 'rejected';
    this.requiredHostProtocols=requirements.slice();
    if(params.runtimeIntentId!==undefined && (typeof params.runtimeIntentId!=='string'||!new RegExp('^[0-9a-f]{32}$').test(params.runtimeIntentId)))return 'rejected';
    this.runtimeIntentId=params.runtimeIntentId;
    // 尚未终结的跨App/JDK计划必须保留原恢复入口。不能先覆写transaction再让prepare报错，
    // 否则会丢掉已恢复槽位所绑定的原目标；同内容的明确重试仍复用旧缓存事务ID。
    const previous=this.state();
    // 真正重试沿用原选择代次；新的明确候选请求才重新冻结。旧事务缺字段不补造覆盖权。
    try{this.subscriptionRevision=retryOf>0&&previous?.activityId===retryOf?previous.subscriptionRevision:new PreferenceManager(this.context).appUpdateSelectionRevision();}
    catch(error){this.failure='无法冻结更新订阅：'+(error as Error).message;this.publish();return 'rejected';}
    this.subscriptionSnapshotSet=true;
    let runtimePending=false;
    try {runtimePending=AppJdkUpdatePlanRuntime.pending(this.context);}
    catch (_) {this.failure='App/JDK兼容记录暂不可安全读取，请保留现场后重新核实';this.message=this.failure;this.publish();return 'rejected';}
    if(runtimePending && previous===undefined){this.failure='上次App/JDK计划尚未完成且安装记录缺失，请保留现场后核实';this.message=this.failure;this.publish();return 'rejected';}
    if (runtimePending && previous !== undefined) {
      let candidate=this.preparedImport?.token===params.importToken ? this.preparedImport?.asset :
        this.importSource?.token===params.importToken ? this.importSource?.asset : undefined;
      if(candidate===undefined && params.manifest!==undefined) {
        try {candidate=GitHubUpdateAssetResolver.fromDelivery(params.manifest,ProductBuildProfile.product);} catch (_) { /* 无完整候选不替换未知计划。 */ }
      }
      if(candidate===undefined || candidate.sha256!==previous.asset.sha256 || candidate.product!==previous.asset.product ||
        candidate.versionName!==previous.asset.versionName || candidate.versionCode!==previous.asset.versionCode || candidate.name!==previous.asset.name) {
        this.message='请先继续上次 App/JDK 返回计划，已保留原安装包与恢复记录';this.publish();return 'rejected';
      }
    }
    if(params.importToken!==undefined) {
      const imported=this.preparedImport?.token===params.importToken ? this.preparedImport : this.importSource;
      if(imported===undefined || imported.token!==params.importToken || params.manifest===undefined ||
        UpdateChecker.targetKey(imported.manifest,ProductBuildProfile.product)!==UpdateChecker.targetKey(params.manifest,ProductBuildProfile.product)) return 'rejected';
      if (imported.trial !== undefined && (!this.isPrivateTrial(imported.asset) || !PrivateUpdateTrial.available() ||
        !this.sameAssetIdentity(imported.trial.asset, imported.asset))) return 'rejected';
      if (this.importSource !== undefined && this.importSource.token !== imported.token) {
        this.releaseSelection(this.importSource);
      }
      this.importSource=imported;this.preparedImport=undefined;
      params={manifest:JSON.parse(JSON.stringify(imported.manifest)) as UpdateManifest,autoStart:true,requiredHostProtocol:required,requiredHostProtocols:requirements.slice(),runtimeIntentId:this.runtimeIntentId};
    } else {
      if(this.importSource!==undefined) this.releaseSelection(this.importSource);
      this.importSource=undefined;
    }
    // 路由只提供值快照，后续修改调用方的 manifest 不能改变本轮通道或资产来源。
    this.manifest = params.manifest === undefined ? undefined : JSON.parse(JSON.stringify(params.manifest)) as UpdateManifest;
    // 即使页面传入了看似官方的开发 manifest，也必须先有本轮选择器取得的内部令牌。
    if (AppUpdatePolicy.releaseKind(this.manifest?.versionName ?? '',this.manifest?.releaseKind) === 'developer' && this.importSource === undefined) return 'rejected';
    this.version = params.manifest?.versionName ?? this.transaction?.asset.versionName ?? '';
    this.startWorkflow(retryOf); this.publish(); return this.working ? 'started' : 'rejected';
  }
  requestCancel(id: string): boolean {
    if (id.length > 0 && id !== this.attemptId) return false;
    if (this.installationPending() || this.completionPending()) return false;
    this.cancel(); return true;
  }
  /** Snapshot永不导出密钥/Token/UDID/nonce，也不把内部对象引用交给外部写入。 */
  snapshot(): SideloadUpdateSnapshot {
    this.synchronize(); const value = new SideloadUpdateSnapshot();
    value.revision = this.snapshotRevision; value.attemptId = this.attemptId; value.runtimeGeneration = this.runtimeGeneration;
    value.bytesDone = this.downloadView()?.bytesDone ?? this.bytesDone;
    value.bytesTotal = this.downloadView()?.bytesTotal ?? this.bytesTotal;
    value.speedBps = this.downloadView()?.speedBps ?? this.speedBps;
    value.message = this.message;
    value.version = this.version;
    value.releaseKind = this.manifest?.versionName===this.version ? this.manifest?.releaseKind : this.transaction?.asset.releaseKind;
    value.phase = this.phase;
    value.materialReady = this.materialReady;
    value.working = this.working;
    value.finishing = this.finishing;
    value.checking = this.checking;
    value.connectionReady = this.connectionReady;
    value.connectionRetry = this.connectionRetry;
    value.connectionMessage = this.connectionMessage;
    value.accountMessage = this.accountMessage;
    value.accountReady = this.accountReady;
    value.checkingAccount = this.checkingAccount;
    value.accountRetry = this.accountRetry;
    value.loginVisible = this.loginVisible;
    value.loginUrl = this.loginUrl;
    value.loginMessage = this.loginMessage;
    value.loginBusy = this.loginBusy;
    value.loginReason = this.loginReason;
    value.needsLogin = this.needsLogin;

    value.signingIssue = this.signingIssue;
    value.port = this.port;
    value.progress = this.progress;
    value.transfer = this.transfer;
    value.failedPhase = this.failedPhase;
    value.recoveryAction = this.recoveryAction;
    value.activityId = this.currentActivityId;
    value.downloadTaskId = this.currentDownloadTaskId;
    value.downloadState = this.downloadState;
    return value;
  }
  private publish(): void {
    this.snapshotRevision++; const value = this.snapshot();
    const attention = this.needsAttention();
    if (attention !== this.attentionPublished) {
      this.attentionPublished = attention;
      const revision = AppStorage.get<number>('amclSideloadUpdateAttentionRevision') ?? 0;
      AppStorage.setOrCreate<number>('amclSideloadUpdateAttentionRevision', revision + 1);
    }
    if (this.automatic && !this.pumpScheduled && !this.finishing && !this.isBusy() && !this.storageBlocked) {
      this.pumpScheduled = true;
      Promise.resolve().then((): void => { this.pumpScheduled = false; this.advance(); });
    }
    this.listeners.forEach((listener: (snapshot: SideloadUpdateSnapshot) => void): void => { try { listener(JSON.parse(JSON.stringify(value)) as SideloadUpdateSnapshot); } catch (_) { /* 单个失效UI不能阻断提交或其他观察者。 */ } });
  }
  private synchronize(): void {
    this.materialReady = this.materialAvailable(); const transaction = this.transaction;
    if (this.storageBlocked) { this.phase = SideloadUpdatePhase.StorageBlocked; this.message = this.failure || this.message; }
    if (!this.storageBlocked && transaction !== undefined && (this.attemptId.length === 0 || transaction.ownerAttemptId === this.attemptId)) {
      this.phase = transaction.phase; this.failedPhase = transaction.failedPhase ?? ''; this.recoveryAction = transaction.recoveryAction ?? '';
      if (this.failure) this.message = this.failure;
      else if (transaction.error) this.message = transaction.error;
      else if (transaction.phase === SideloadUpdatePhase.Verified) this.message = '更新完成，已运行新版本';
      else if (transaction.phase === SideloadUpdatePhase.Superseded) this.message = transaction.legacySuperseded!==undefined?
        '历史已终结更新已归档，不确认本次新安装，也不授予新的JDK续作许可':'维修版本已核实并结束原执行权，旧目标不作为当前运行版本';
      else if (this.operation) this.message = this.operation;
    } else if (this.operation && !this.failure) this.message = this.operation;
    const download = this.downloadView(); this.currentActivityId = this.activity.activityId(); this.currentDownloadTaskId = download?.id ?? '';
    this.downloadState = download?.state ?? ''; const total = download?.bytesTotal ?? this.bytesTotal;
    const done = download?.bytesDone ?? this.bytesDone; const speed = download?.speedBps ?? this.speedBps;
    this.progress = download?.progress ?? (total > 0 ? Math.min(100, done * 100 / total) : 0);
    this.transfer = total > 0 ? formatBytes(done) + ' / ' + formatBytes(total) : '';
    if (speed > 0) this.transfer += ' · ' + formatBytes(speed) + '/s';
    if (!this.storageBlocked && !this.installEffectActive && transaction !== undefined && transaction.phase !== SideloadUpdatePhase.Installing && transaction.phase !== SideloadUpdatePhase.DispatchIntent && transaction.phase !== SideloadUpdatePhase.ConfirmationPending && this.fenceBlocked()) { this.phase = SideloadUpdatePhase.ConfirmationPending; this.message = transaction.error || '安装执行权仍待核实，请查看更新状态'; }
    if (download?.state === 'waiting') this.message = '更新包排队中 · 前方还有 ' + Math.max(0, download.queuePosition - 1) + ' 个任务';
    if(this.completionPending()){this.phase=SideloadUpdatePhase.ConfirmationPending;this.message=this.failure||'原安装终态已保留，正在完成交接；可重新核实';}
  }

  /** 仅由可信已提交事务构造Executor输入，不使用UI、网页或用户材料的任意字段。 */
  private executionIdentity(task: SideloadUpdateTransaction): InstallExecutionIdentity {
    return { installId: task.installId ?? task.id, ownerAttemptId: task.ownerAttemptId ?? task.id,
      nonce: task.restartNonce, bundleName: 'com.amcl.launcher', product: task.asset.product,
      beforeVersionCode: task.beforeVersionCode, beforeUid: task.beforeUid, versionCode: task.asset.versionCode,
      targetVersionName: task.asset.versionName,
      expectedPayloadIdentity: task.expectedPayloadIdentity, signedPath: task.signedPath, signedSha256: task.signedSha256,
      protocol: task.installProtocol ?? 1, legacyTransactionId: task.id };
  }
  /** 签名器证明按真实时间/材料修订检查；时钟回拨与材料变化都回到重签。 */
  private async signatureFresh(): Promise<boolean> {
    const task = this.state(); if (task === undefined) return false;
    if (!this.signatureTimeValid(task)) return false;
    if (!Number.isFinite(task.signatureValidFrom) || !Number.isFinite(task.signatureValidUntil) || !Number.isFinite(task.signatureVerifiedAt) ||
      !task.materialRevision) return false;
    try { return await this.signingVault().materialRevision() === task.materialRevision; } catch (_) { return false; }
  }
  /** 没有新清单也必须提供恢复入口，不能让已装latest但未知执行权的用户无处核实。 */
  needsAttention(): boolean { return !(this.confirmOnForeground && this.busy) && (this.storageBlocked || this.installationPending() || this.fenceBlocked() || this.completionPending()); }

  /** 平台创建失败只保留保护状态，UI快照不能因为Vault不可用再抛启动异常。 */
  private signingVault(): SigningVault {
    if (this.vault === undefined) throw new InstallExecutionError('storage', '签名存储暂不可用，请检查存储后核实');
    return this.vault;
  }
  /** 读取保护记录异常按blocked处理，绝不能变成“没有fence”。 */
  private fenceBlocked(): boolean { try { return new InstallFence(this.context.filesDir).blocked(); } catch (_) { return true; } }
  /** 旧runtime/Attempt异步结果只能清理自己的资源，不能提交签名或材料到新绑定。 */
  private assertEffect(epoch: number, owner: string): void {
    this.assertActive();
    if (epoch !== this.epoch || owner !== this.attemptId) throw new InstallExecutionError('stale-effect', '更新运行环境已改变，请等待当前资源收尾');
  }

  /** 同步派发checkpoint也检查时间窗，上传或HUKS核实期间过期不得发起bm。 */
  private signatureTimeValid(task: SideloadUpdateTransaction): boolean {
    const now = Date.now(); const from = task.signatureValidFrom ?? NaN;
    const until = task.signatureValidUntil ?? NaN; const verified = task.signatureVerifiedAt ?? NaN;
    return Number.isFinite(from) && Number.isFinite(until) && Number.isFinite(verified) && now >= from && now >= verified && now < until;
  }
}
