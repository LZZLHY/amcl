/**
 * DownloadTask.ets — 一体化下载任务编排
 *
 * 编排 MC 版本下载的完整流程：
 *   获取元数据后同时下载主程序、依赖库与资源。加载器按实际依赖在独立沙箱安装，
 *   所有分支完成后才合并并提交实例。暂停、取消和失败都等待分支归还写入权。
 *
 * 参考 PCL2 McInstallLoader 的合并安装机制。
 */

import { fileIo as fs } from '@kit.CoreFileKit';
import { PhaseDetailModel } from './UnifiedDownloadTask';
import { McDownloader } from '../download/McDownloader';
import { ModLoaderType, modLoaderDisplayName } from '../modloader/ModLoaderTypes';
import { removeDirRecursive, isVersionInstalled,
  removeVersionInstallCommit } from 'commons';
import { ModLoaderManager } from '../modloader/ModLoaderManager';
import { formatSpeed } from 'commons';
// Phase 6.3 (S3-2): PhaseRunner 抽象 + 6 个 phase 类
import {
  PhaseRunner, IDownloadPhase, PhaseContext, PhaseProgress, versionPhaseDependencies,
} from './PhaseRunner';
import { DownloadFlowState } from './phases/DownloadFlowState';
import { CancelledError } from 'commons';
import { ActivityLogger } from 'commons';
import { LogTags } from 'commons';
import { LOG_DOMAIN_DOWNLOAD } from 'commons';
import { PreparePhase } from './phases/PreparePhase';
import { ClientPhase } from './phases/ClientPhase';
import { LibrariesPhase } from './phases/LibrariesPhase';
import { AssetsPhase } from './phases/AssetsPhase';
import { ModloaderPhase } from './phases/ModloaderPhase';
import { MergePhase } from './phases/MergePhase';
import { safeBaseName } from '../modloader/MavenUtils';
import { claimVersionInstall, newVersionInstallOwner } from '../version/VersionInstallLease';
import { MODPACK_PENDING_FILE } from 'commons';
import { cleanInstallTree, persistInstallIntent, persistPendingOwner, publishVersion } from './InstallFileWork';
import { McInstallSession, MC_INSTALL_PENDING, listMcInstallRecovery, ownsMcInstallDirectory } from '../version/McInstallSession';

const TAG = LogTags.SVC_DOWNLOAD_TASK;

/**
 * v5: UI 展示用的简版失败文件信息（从 DownloadFailedFile 精简，避免 UI 层直接依赖 Manager 类型）
 */
export interface FailedFileBrief {
  basename: string;
  errorKind: string;
  errorMessage: string;
  httpStatus: number;
  triedUrls: string[];
}

export enum DownloadPhase {
  PREPARE = 'prepare',
  CLIENT = 'client',
  LIBRARIES = 'libraries',
  ASSETS = 'assets',
  MODLOADER = 'modloader',
  MERGE = 'merge',
  DONE = 'done',
  ERROR = 'error',
  // v5 新增：用户取消 / 暂停态
  ABORTED = 'aborted',
  PAUSED = 'paused',
}

export interface PhaseDetail {
  phase: DownloadPhase;
  label: string;
  status: 'pending' | 'running' | 'done' | 'error';
  current: number;
  total: number;
  message: string;
}

@Observed
export class DownloadStateModel {
  versionName: string = '';
  phase: string = '';
  progress: number = 0;
  speed: string = '';
  bytesDone: number = 0;
  bytesTotal: number = 0;
  etaSeconds: number = -1;
  durationMs: number = 0;
  phaseDetails: PhaseDetailModel[] = [];
  currentFiles: string[] = [];
  failedFiles: FailedFileBrief[] = [];
  errorKind: string = '';
  errorMessage: string = '';

  reset(): void {
    this.versionName = '';
    this.phase = '';
    this.progress = 0;
    this.speed = '';
    this.bytesDone = 0;
    this.bytesTotal = 0;
    this.etaSeconds = -1;
    this.durationMs = 0;
    this.phaseDetails = [];
    this.currentFiles = [];
    this.failedFiles = [];
    this.errorKind = '';
    this.errorMessage = '';
  }
}

export type DownloadTaskCallback = (task: DownloadTask) => void;

// v5: 阶段权重（字节级加权进度，按 MC 1.20.4 ~230 MB 实测校准）
// PREPARE/MERGE 权重小，CLIENT~15MB/LIBRARIES~35MB/ASSETS~170MB 占大头，MODLOADER 视为"安装耗时"
const PHASE_WEIGHTS_MC: Record<string, number> = {
  'prepare':   2,
  'client':   15,
  'libraries': 25,
  'assets':   45,
  'modloader': 10,
  'merge':     3,
};
const PHASE_WEIGHTS_MC_NO_LOADER: Record<string, number> = {
  'prepare':   2,
  'client':   16,
  'libraries': 28,
  'assets':   51,
  'merge':     3,
};

export class DownloadTask {
  // 输入
  gameVersion: string;
  loaderType: ModLoaderType | null;
  loaderVersion: string;
  versionName: string;
  mcDir: string;
  filesDir: string;

  // 状态
  phase: DownloadPhase = DownloadPhase.PREPARE;
  progress: number = 0;
  speed: string = '';
  speedBps: number = 0;
  filesDone: number = 0;
  filesTotal: number = 0;
  progressEstimated: boolean = false;
  /** 已验证工作量贯穿合并和提交；实时速率、ETA 与在途分母可在阶段结束时清零。 */
  verifiedBytes: number = 0;
  verifiedFiles: number = 0;
  receivedBytes: number = 0;
  cachedBytes: number = 0;
  plannedBytes: number = 0;
  processedBytes: number = 0;
  phaseDetails: PhaseDetailModel[] = [];
  cancelled: boolean = false;
  errorMessage: string = '';
  // v5: 附加字段供 UI 展示
  etaSeconds: number = -1;       // 剩余秒数，-1 未知
  durationMs: number = 0;        // 任务已用时（从 start 到现在或终态）
  bytesDone: number = 0;         // 当前在途分支已处理的字节，包含预检复用
  bytesTotal: number = 0;        // 当前在途分支已知总量
  // 失败文件列表（完成回调里从 view.failedFiles 填）
  failedFilePaths: string[] = [];
  failedFileDetails: FailedFileBrief[] = [];
  // 顶层 error 的试过源列表
  lastTriedUrls: string[] = [];

  // 回调
  onStateChange: DownloadTaskCallback | null = null;

  /**
   * 绑定活动账本（活动账本 · L2-b）。
   *
   * 必须在 start 之前调 —— 引擎一开跑就会写 native 日志，绑定晚了那些行归属不上。
   */
  setActivityId(activityId: number): void {
    this.downloader.activityId = activityId;
    // 本类自己的编排日志（阶段推进 / 清理 / 失败原因）也要归属进同一本账本，
    // 否则账本里只有 native 下载行、看不到「卡在哪个阶段」。（缺陷 1 修复）
    this.alog_ = new ActivityLogger(activityId);
  }

  /**
   * 绑定当前活动的 logger（活动账本 · 缺陷 1 修复）。
   *
   * 构造时还不知道 activityId（由 McVersionTask 构造后调 setActivityId 传入），
   * 而 ActivityLogger 的 activityId 是 readonly，因此这里先给个不归属的 0，
   * setActivityId 时整体替换。
   */
  private alog_: ActivityLogger = new ActivityLogger(0);

  // 内部
  private downloader: McDownloader;
  private modLoaderManager: ModLoaderManager = new ModLoaderManager();
  private tempDir: string = '';
  // 不同分支有独立回调和取消句柄。直到全部真实 Native owner 退出才允许重试或归还目录。
  private branches_: Map<string, McDownloader> = new Map<string, McDownloader>();
  // v5: 当前 awaited Promise — cancelAndAwait 等它 settle 再 resolve
  private activeTaskPromise: Promise<void> | null = null;
  // v5: 记录启动时间 — 用于 UI 显示"已用 0:35"
  private startTimeMs: number = 0;
  // v5: 用户显式选"清理"时才删 tempDir（否则保留让重试复用 version.json）
  private cleanupRequested: boolean = false;
  // v5.2 L2: 区分 pause 和 cancel
  private _pauseRequested: boolean = false;
  // v6: retry 时保留 tempDir，避免重新下载 client.jar
  private _isRetry: boolean = false;
  // v5: 上次失败时从哪个阶段开始（retry 从这里继续）
  private lastFailedPhase: DownloadPhase = DownloadPhase.ERROR;
  // Phase 6.5: 当前活跃的 PhaseRunner / 共享状态（cancel/pause/resume 透传给它）
  private runner_: PhaseRunner | null = null;
  private flowState_: DownloadFlowState | null = null;
  /** 父整合包与基础版本共用租约身份；普通版本自行生成，跨任务不得复用。 */
  private directoryOwner_: string;
  /** 整合包子任务由父会话负责；普通任务才保存自己的意图。 */
  private installSession_: McInstallSession | undefined = undefined;

  constructor(
    gameVersion: string,
    loaderType: ModLoaderType | null,
    loaderVersion: string,
    versionName: string,
    mcDir: string,
    filesDir: string,
    directoryOwner?: string
  ) {
    if (safeBaseName(gameVersion) !== gameVersion) {
      throw new Error('gameVersion 不是安全文件名');
    }
    if (safeBaseName(versionName) !== versionName) {
      throw new Error('versionName 不是安全文件名');
    }
    this.gameVersion = gameVersion;
    this.loaderType = loaderType;
    this.loaderVersion = loaderVersion;
    this.versionName = versionName;
    this.mcDir = mcDir;
    this.filesDir = filesDir;
    this.directoryOwner_ = directoryOwner ?? newVersionInstallOwner();
    if (directoryOwner === undefined) {
      let previous = listMcInstallRecovery(filesDir, mcDir, versionName).find((record: McInstallSession): boolean =>
        record.gameVersion === gameVersion
        && record.loaderType === (loaderType ?? '') && record.loaderVersion === loaderVersion);
      this.installSession_ = previous ?? { schemaVersion: 1, id: this.directoryOwner_, gameVersion: gameVersion,
        versionName: versionName, loaderType: loaderType ?? '', loaderVersion: loaderVersion, mcDir: mcDir, complete: false };
      this.directoryOwner_ = this.installSession_.id;
      this._isRetry = previous !== undefined;
    }
    this.downloader = new McDownloader(mcDir);
    // 活动账本（L2-b）：activityId 由外部（McVersionTask）在构造后赋值，
    // 见 setActivityId。这里先留 0（不归属）。
    // 每个安装意图拥有独占临时根；同对象重试及已确认的冷启动恢复复用同一持久身份。
    this.tempDir = mcDir + '/download-temp/' + this.directoryOwner_;
    this.initPhaseDetails();
  }

  private initPhaseDetails(): void {
    let details: PhaseDetailModel[] = [
      new PhaseDetailModel(DownloadPhase.PREPARE, '获取版本信息'),
      new PhaseDetailModel(DownloadPhase.CLIENT, '下载 client.jar'),
      new PhaseDetailModel(DownloadPhase.LIBRARIES, '下载 libraries'),
      new PhaseDetailModel(DownloadPhase.ASSETS, '下载 assets'),
    ];
    if (this.loaderType) {
      // NeoForge、Quilt 各有安装器和运行消息，阶段模型也应使用对应名称。
      const loaderLabel = (modLoaderDisplayName(this.loaderType) || this.loaderType) + ' 安装';
      details.push(new PhaseDetailModel(DownloadPhase.MODLOADER, loaderLabel));
    }
    details.push(new PhaseDetailModel(DownloadPhase.MERGE, '合并版本'));
    for (const detail of details) {
      if (detail.phase === DownloadPhase.CLIENT) detail.unit = 'bytes';
      else if (detail.phase === DownloadPhase.LIBRARIES || detail.phase === DownloadPhase.ASSETS) detail.unit = 'files';
    }
    this.phaseDetails = details;
  }

  /**
   * 同步取消（兼容旧调用方）。UI 标志位立即翻黑，但 C++ 任务可能还在收敛。
   * v5 强烈推荐用 `cancelAndAwait(cleanupFiles)` 替代。
   */
  cancel(): void {
    this._pauseRequested = false;
    this.cancelled = true;
    if (this.flowState_) this.flowState_.cancelled = true;
    this.downloader.cancel();
    if (this.runner_) this.runner_.cancel(false);
  }

  /**
   * v5: 取消并等待真正收敛（NAPI 报 aborted）。
   * UI 层调此方法后可安全开启新任务，无资源冲突。
   * 若 cleanupFiles=true，额外对引擎做 deleteTaskFiles + 清掉 tempDir。
   */
  cancelAndAwait(cleanupFiles: boolean = false): Promise<void> {
    // 明确取消可以覆盖尚在等待传输停止的暂停，反向操作不能复活取消。
    this._pauseRequested = false;
    return this.stopAndAwait_(cleanupFiles);
  }

  /** 暂停和取消都要等当前阶段与原生写入者结束。只由执行入口发布最终阶段。 */
  private async stopAndAwait_(cleanupFiles: boolean): Promise<void> {
    this.cancelled = true;
    if (this.flowState_) this.flowState_.cancelled = true;
    this.cleanupRequested = cleanupFiles;
    this.downloader.cancel();
    if (this.runner_) this.runner_.cancel(cleanupFiles);
    // 等 start() 的 Promise settle（reject '已取消' 或 resolve）
    if (this.activeTaskPromise) {
      try {
        await this.activeTaskPromise;
      } catch (e) {
        // expected: Error '已取消' 或其他失败；全部吞掉，调用方通过 this.phase 判断结果
      }
    } else if (this.phase !== DownloadPhase.DONE) {
      // 排队取消没有 start() 的 catch 来同步状态；明确落 ABORTED，确保后续 retry
      // 真正从 prepare 开跑，而不是被内部 phase 守卫静默吞掉。
      this.phase = DownloadPhase.ABORTED;
      this.errorMessage = '已取消';
      this.notify();
    }
    // 清理磁盘
    if (cleanupFiles) {
      await this.deleteResidualFiles();
    }
  }

  /** 重新核验全部分支。成功文件复用内容校验，未完成文件继续使用原来的暂存与断点。 */
  async retry(): Promise<void> {
    if (this.phase !== DownloadPhase.ERROR && this.phase !== DownloadPhase.ABORTED
        && this.phase !== DownloadPhase.PAUSED) {
      this.alog_.warn(TAG, `retry() called in phase=${this.phase}, ignoring`, null, LOG_DOMAIN_DOWNLOAD)
      return;
    }
    // retry 会创建新的 native task；旧失败/取消 task 若仍占有 canonical path，
    // 新 task 会被 Engine ownership 表拒绝。必须先确认旧 execution 已 purge。
    if (!this.purgeNativeOwners()) {
      throw new Error('旧下载任务仍在收敛，请稍后重试');
    }
    this._pauseRequested = false;
    this._isRetry = true;
    // 并行任务的完成顺序无法由阶段下标表达。保持详情行对象身份，重置本轮所有统计。
    for (const detail of this.phaseDetails) {
      detail.status = 'pending';
      detail.current = 0;
      detail.total = 0;
      detail.fraction = 0;
      detail.message = '';
      detail.bytesDone = 0;
      detail.bytesTotal = 0;
      detail.speedBps = 0;
      detail.etaSeconds = -1;
      detail.estimated = false;
      detail.verifiedBytes = 0;
      detail.verifiedFiles = 0;
      detail.receivedBytes = 0;
      detail.cachedBytes = 0;
    }
    this.branches_.clear();
    this.progress = 0;
    this.updateActiveStats_();
    this.errorMessage = '';
    this.failedFilePaths = [];
    this.failedFileDetails = [];
    this.lastTriedUrls = [];
    this.cancelled = false;
    this.cleanupRequested = false;
    this.lastFailedPhase = DownloadPhase.ERROR;
    // BUG-4 fix: 在 notify 前将 phase 从 ERROR 改为 PREPARE，
    // 避免 onStateChange 回调误判为终态 ERROR 而把 mcDownloading 置 false → FAB 消失
    this.phase = DownloadPhase.PREPARE;
    this.notify();

    // 清理统一在 startWithLease_ 取得租约后执行，重试不能抢先删除其他写入者的目录。
    return this.start();
  }

  /** 暂停只请求停止，不在另一个 Promise 上迟到地将 ABORTED 改写为 PAUSED。 */
  async pause(): Promise<void> {
    if (!this.activeTaskPromise || this.cancelled) return;
    this._pauseRequested = true;
    await this.stopAndAwait_(false);
  }

  /**
   * v5: 继续（调用方必须在 pause/PAUSED/ERROR/ABORTED 后调用）。
   * 实现上等同 retry — 引擎会走断点续传跳过已下好的文件。
   */
  async resume(): Promise<void> {
    return this.retry();
  }

  /** Registry owner barrier：释放本 DownloadTask 历次阶段创建的全部 native task。 */
  purgeNativeOwners(): boolean {
    let allPurged = this.downloader.purgeNativeOwners();
    for (const branch of Array.from(this.branches_.values())) {
      if (!branch.purgeNativeOwners()) allPurged = false;
    }
    return allPurged;
  }

  /**
   * v5: 清理磁盘残留。
   * 等待本消费者停写，只清独占暂存与匹配 pending owner 的未交付实例。
   * 公共 libraries/assets 不属于本安装的可删除文件，返回 0 表示未统计递归清理字节。
   */
  async deleteResidualFiles(): Promise<number> {
    // 排队任务没有版本归属；即使 UI 明确请求清理，也不能删除另一个安装或已有实例。
    // 先确认 Native 已停写。这里只清自身暂存，不删除共享 libraries/assets。
    await this.settleNativeOwners_();
    let freed = 0;
    // 清 tempDir（fetchVersionInfo 缓存）
    await this.cleanTempDir();
    // 只有匹配持久 owner 的未交付普通实例可清理；整合包目录交给父安装器。
    let targetDir = this.mcDir + '/versions/' + this.versionName;
    if (this.installSession_ !== undefined && ownsMcInstallDirectory(targetDir, this.directoryOwner_)
      && !isVersionInstalled(this.mcDir, this.versionName)) {
      // 迁库失败时主 JAR 和 JSON 也可能已经落地。只清安装器独占的文件，保留玩家加入的存档或配置。
      const owned = [MC_INSTALL_PENDING, this.versionName + '.jar', this.versionName + '.json'];
      if (fs.listFileSync(targetDir).every((name: string): boolean => owned.indexOf(name) >= 0))
        removeDirRecursive(targetDir);
    }
    if (this.installSession_ !== undefined) {
      this.installSession_.complete = true;
      await persistInstallIntent(this.filesDir, this.installSession_);
    }
    this.alog_.info(TAG, `deleteResidualFiles: freed=${freed} bytes`, LOG_DOMAIN_DOWNLOAD)
    return freed;
  }

  private notify(): void {
    if (this.onStateChange) {
      this.onStateChange(this);
    }
  }

  private failPhase(phase: DownloadPhase, message: string): void {
    for (let detail of this.phaseDetails) {
      if (detail.phase === phase) {
        detail.status = 'error';
        detail.message = message;
      }
    }
    this.notify();
  }

  /** 只汇总仍在执行的分支。多个不同阶段同时下载时，不展示某一个分支的过期 ETA。 */
  private updateActiveStats_(): void {
    this.speedBps = 0;
    this.bytesDone = 0;
    this.bytesTotal = 0;
    this.filesDone = 0;
    this.filesTotal = 0;
    this.etaSeconds = -1;
    this.progressEstimated = false;
    let count = 0;
    let unknown = false;
    this.verifiedBytes = 0;
    this.verifiedFiles = 0;
    this.receivedBytes = 0;
    this.cachedBytes = 0;
    this.plannedBytes = 0;
    this.processedBytes = 0;
    for (const detail of this.phaseDetails) {
      // 仅主程序、依赖库和资源有可归属的文件清单。安装器步骤和合并百分比不代表交付文件。
      if (detail.phase === DownloadPhase.CLIENT || detail.phase === DownloadPhase.LIBRARIES ||
          detail.phase === DownloadPhase.ASSETS) {
        this.verifiedBytes += detail.verifiedBytes;
        this.verifiedFiles += detail.verifiedFiles;
        this.receivedBytes += detail.receivedBytes;
        this.cachedBytes += detail.cachedBytes;
        // 已经发现的计划贯穿后续阶段。传输中的暂存可回退，成功件永远按实际校验结果保留。
        this.plannedBytes += Math.max(0, detail.bytesTotal, detail.verifiedBytes);
        this.processedBytes += detail.status === 'running' ? Math.max(detail.verifiedBytes, detail.bytesDone) : detail.verifiedBytes;
      }
      if (detail.status !== 'running') continue;
      count++;
      this.speedBps += detail.speedBps;
      this.bytesDone += Math.max(0, detail.bytesDone);
      this.bytesTotal += Math.max(0, detail.bytesTotal);
      if (detail.bytesTotal <= 0 && detail.bytesDone > 0) unknown = true;
      if (detail.phase === DownloadPhase.CLIENT) {
        this.filesTotal++;
        if (detail.total > 0 && detail.current === detail.total) this.filesDone++;
      } else if (detail.phase === DownloadPhase.LIBRARIES || detail.phase === DownloadPhase.ASSETS) {
        this.filesTotal += detail.total;
        this.filesDone += detail.current;
      }
      this.progressEstimated = this.progressEstimated || detail.estimated;
      this.etaSeconds = count === 1 ? detail.etaSeconds : -1;
    }
    if (unknown) this.bytesTotal = 0;
    this.speed = this.speedBps > 0 ? formatSpeed(this.speedBps) : '';
  }

  private branch_(name: string): McDownloader {
    const branch = new McDownloader(this.mcDir);
    branch.activityId = this.downloader.activityId;
    this.branches_.set(name, branch);
    return branch;
  }

  // ============================================================
  //  主执行流程
  // ============================================================

  async start(): Promise<void> {
    // v5: 一次只允许一个 active task。如果已有 activeTaskPromise，等它完成再重新开始。
    if (this.activeTaskPromise) {
      this.alog_.warn(TAG, 'start() called while task already running, awaiting old one...', null, LOG_DOMAIN_DOWNLOAD)
      try { await this.activeTaskPromise; } catch (e) { /* ignore */ }
    }
    const p = this.startWithLease_();
    this.activeTaskPromise = p;
    try {
      await p;
    } catch (e) {
      // 原生归还期间，显式取消可以覆盖暂停。等写入者与租约交回后再按最后意图发布一次；
      // 真正的 I/O 失败仍走错误分支，不能仅凭收到过暂停请求就吞掉。
      if (this.cancelled && CancelledError.is(e as Object)) {
        const paused = this._pauseRequested;
        this.phase = paused ? DownloadPhase.PAUSED : DownloadPhase.ABORTED;
        this.errorMessage = paused ? '' : CancelledError.DEFAULT_MESSAGE;
        this.notify();
        if (paused) return;
        throw e as Error;
      }
      // ⚠️ 2026-08-04：doStart 的**前置检查**（"版本 X 已存在"、目录准备等）
      //   抛在 phase try/catch 之外，那条路径一次 notify 都不发，phase 会
      //   一直停在 PREPARE。上层 McVersionTask.mapPhase(PREPARE) = PREPARING，于是
      //   view 永久卡"准备中"：isInProgressState 恒真 → Registry.remove() 拒绝清理，
      //   enqueue 同 id 又被"已在进行中"顶掉 → 这个版本在杀进程前再也装不了。
      //   这里补一次终态 + notify，保证任何抛出路径都能被 UI 观察到。
      if (this.phase !== DownloadPhase.ERROR && this.phase !== DownloadPhase.ABORTED) {
        this.phase = this.cancelled ? DownloadPhase.ABORTED : DownloadPhase.ERROR;
        if (this.errorMessage.length === 0) {
          let err = e as Error;
          this.errorMessage = err.message !== undefined ? err.message : String(e);
        }
        this.notify();
      }
      throw e as Error;
    } finally {
      // 注意：不把 activeTaskPromise 置 null 在这里 — 外层 cancelAndAwait 可能正在 await 它。
      // 下一次 start() 开头会处理。
      if (this.activeTaskPromise === p) this.activeTaskPromise = null;
    }
  }

  /**
   * v5 / Phase 6.5: 内部实际执行体。外层 start() 包装让 cancelAndAwait 能 await。
   *
   * 2026-05-06 重构 (Phase 6.5)：原 ~180 行硬编码的 6 阶段 try/catch 替换为：
   *   1. 构造 DownloadFlowState 共享状态容器
   *   2. 构造 6 个 IDownloadPhase 实例（loaderType=null 时跳过 ModloaderPhase）
   *   3. PhaseRunner 按依赖调度，进度回调走 handlePhaseProgress 翻译成老 phaseDetails 模型
   * 公开 API（start/cancel/cancelAndAwait/retry/pause/resume/onStateChange）签名零改动。
   */
  /** 在任何目标目录清理前取得共享租约；整个基础版本流水线都属于同一写入者。 */
  private async startWithLease_(): Promise<void> {
    let release = claimVersionInstall(this.mcDir, this.versionName, this.directoryOwner_);
    try { await this.doStart(); } finally { release(); }
  }

  /**
   * 终态回调早于Native栈退出。显式清理可有限等待后拒绝；持有Registry action/版本
   * 租约的执行finally必须继续保留owner直到真实退出，不能warn后释放槽位冒充空闲。
   * 等待只轮询已有purge屏障，不启动新下载或删除任何材料。
   */
  private async settleNativeOwners_(holdOwner: boolean = false): Promise<void> {
    for (let attempt = 0; holdOwner || attempt < 120; attempt++) {
      try { if (this.purgeNativeOwners()) return; }
      catch (_) { /* 查询失败不授予释放权，下一轮继续确认。 */ }
      if (holdOwner && attempt === 120) {
        this.alog_.warn(TAG, '安装文件仍在收敛，继续保留执行槽位、版本租约和暂存材料', null, LOG_DOMAIN_DOWNLOAD);
      }
      await new Promise<void>((resolve): void => { setTimeout(resolve, 250); });
    }
    throw new Error('下载执行仍在收敛，已保留文件，请稍后重试');
  }

  private async doStart(): Promise<void> {
    this.cancelled = false;
    this.errorMessage = '';
    this.startTimeMs = Date.now();
    this.alog_.info(TAG, `Start: game=${this.gameVersion} loader=${this.loaderType || 'none'} ver=${this.loaderVersion} name=${this.versionName}`, LOG_DOMAIN_DOWNLOAD)

    // 源偏好由准备阶段的真实版本清单响应更新。进入目录写入前确认任务仍有效。
    if (this.cancelled) throw new CancelledError();
    // 检查目标版本是否已安装（统一标准：jar > 1MB）
    let targetDir = this.mcDir + '/versions/' + this.versionName;
    // 持久 pending 所有权防止重启后普通安装把整合包半成品当作可随意删除的目录。
    let reserved = false;
    try { reserved = fs.statSync(targetDir + '/' + MODPACK_PENDING_FILE).isFile(); } catch (e) { /* absent */ }
    if (reserved) {
      let pending = JSON.parse(fs.readTextSync(targetDir + '/' + MODPACK_PENDING_FILE)) as Record<string, string>;
      if (pending['id'] !== this.directoryOwner_) throw new Error('该版本属于未完成的整合包安装，请从下载页继续');
    }
    if (isVersionInstalled(this.mcDir, this.versionName)) {
      // commit 已持久化而进程在更新会话/移除 pending 前退出：只收尾，不重复安装。
      if (this.installSession_ !== undefined && ownsMcInstallDirectory(targetDir, this.directoryOwner_)) {
        this.installSession_.complete = true;
        await persistInstallIntent(this.filesDir, this.installSession_);
        fs.unlinkSync(targetDir + '/' + MC_INSTALL_PENDING);
        this.phase = DownloadPhase.DONE;
        this.progress = 100;
        await this.cleanTempDir();
        this.notify();
        return;
      }
      throw new Error('版本 ' + this.versionName + ' 已存在');
    }
    if (!reserved && this.installSession_ !== undefined) {
      // 先保存意图，再创建实例。已有未归属目录不做猜测式删除；恢复重跑校验与合并，
      // 原有 client staging 和用户加入的配置一直保留。
      this.installSession_.complete = false;
      await persistInstallIntent(this.filesDir, this.installSession_);
      if (this.cancelled) throw new CancelledError();
      let exists = false;
      try { fs.lstatSync(targetDir); exists = true; } catch (e) { /* absent */ }
      // mkdir 成功而 marker 尚未写入就退出，只能在持久意图恢复且目录仍为空时接管。
      // 一旦有任何用户文件或链接，仍拒绝猜测归属。
      let recoverEmpty = exists && this._isRetry && fs.lstatSync(targetDir).isDirectory()
        && !fs.lstatSync(targetDir).isSymbolicLink() && fs.listFileSync(targetDir).length === 0;
      if (exists && !ownsMcInstallDirectory(targetDir, this.directoryOwner_) && !recoverEmpty)
        throw new Error('目标目录已有内容且不属于本次安装，请保留原目录并选择其他名称');
      if (!exists) {
        try { fs.mkdirSync(this.mcDir + '/versions', true); } catch (e) { /* exists */ }
        fs.mkdirSync(targetDir);
      }
      if (!exists || recoverEmpty) {
        await persistPendingOwner(targetDir + '/' + MC_INSTALL_PENDING, this.directoryOwner_);
      }
    }
    removeVersionInstallCommit(this.mcDir, this.versionName);

    if (this._isRetry || reserved) {
      this.alog_.info(TAG, 'Retry mode: preserving tempDir to reuse client.jar / version.json', LOG_DOMAIN_DOWNLOAD)
    } else {
      await this.cleanTempDir();
    }
    if (this.cancelled) throw new CancelledError();
    this._isRetry = false;
    try { fs.mkdirSync(this.mcDir, true); } catch (e) { /* exists */ }
    try { fs.mkdirSync(this.mcDir + '/versions', true); } catch (e) { /* exists */ }
    try { fs.mkdirSync(this.mcDir + '/libraries', true); } catch (e) { /* exists */ }
    try { fs.mkdirSync(this.tempDir, true); } catch (e) { /* exists */ }
    let tempVersionDir = this.tempDir + '/versions/' + this.gameVersion;
    try { fs.mkdirSync(tempVersionDir, true); } catch (e) { /* exists */ }

    // ----------------------------------------
    // Phase 6.5: 构造 PhaseRunner + phase 序列
    // ----------------------------------------
    let state = new DownloadFlowState(
      this.gameVersion,
      this.loaderType,
      this.loaderVersion,
      this.versionName,
      this.mcDir,
      this.filesDir,
      this.tempDir,
    );

    // 选用合适的权重表（与现有 PHASE_WEIGHTS_MC* 字典一一对应）
    let weights: Record<string, number> = this.loaderType ? PHASE_WEIGHTS_MC : PHASE_WEIGHTS_MC_NO_LOADER;

    let phases: IDownloadPhase[] = [
      new PreparePhase(state, this.downloader, weights['prepare']),
      new ClientPhase(state, this.branch_('client'), weights['client']),
      new LibrariesPhase(state, this.branch_('libraries'), weights['libraries']),
      new AssetsPhase(state, this.branch_('assets'), weights['assets']),
    ];
    if (this.loaderType !== null) {
      phases.push(new ModloaderPhase(state, this.modLoaderManager, weights['modloader']));
    }
    phases.push(new MergePhase(state, weights['merge']));

    let ctx: PhaseContext = {
      taskId: 'dl-' + this.startTimeMs.toString(),
      versionName: this.versionName,
      gameVersion: this.gameVersion,
      loaderType: this.loaderType ? String(this.loaderType) : 'vanilla',
      mcDir: this.mcDir,
      filesDir: this.filesDir,
    };

    // 只在元数据完成后并行，Forge 的沙箱要等主程序就绪。合并严格等待所有必需分支。
    let runner = new PhaseRunner(phases, ctx, versionPhaseDependencies(ctx.loaderType));
    this.runner_ = runner;
    this.flowState_ = state;

    try {
      await runner.run((p: PhaseProgress): void => {
        this.handlePhaseProgress(p);
      });

      // 只有全部 phase 成功后才发布 durable commit marker。marker 写入失败必须让安装失败，
      // 防止半安装目录被后续扫描识别为可启动版本。
      // 最后一次取消检查与发起持久提交之间没有 await。提交已开始后等待实际结果，
      // 不能删除正在刷盘的文件或把已经发布的实例改报为已取消。
      if (this.cancelled) throw new CancelledError();
      await publishVersion(this.mcDir, this.versionName);
      if (this.installSession_ !== undefined) {
        this.installSession_.complete = true;
        await persistInstallIntent(this.filesDir, this.installSession_);
        if (ownsMcInstallDirectory(targetDir, this.directoryOwner_)) fs.unlinkSync(targetDir + '/' + MC_INSTALL_PENDING);
      }
      for (let d of this.phaseDetails) {
        if (d.status === 'running' || d.status === 'pending') {
          d.status = 'done';
        }
      }
      this.phase = DownloadPhase.DONE;
      this.progress = 100;
      this.durationMs = Date.now() - this.startTimeMs;
      this.alog_.info(TAG, `Download complete: ${this.versionName} (dur=${this.durationMs}ms)`, LOG_DOMAIN_DOWNLOAD)
      this.notify();

    } catch (e) {
      let msg = (e as Error).message || String(e);
      this.durationMs = Date.now() - this.startTimeMs;

      // v5: 区分用户取消 vs 真失败
      // L-7 修复：用 CancelledError 类型 + instanceof 判定，替代脆弱的中文字符串匹配。
      // CancelledError.is() 内部保留字符串后备，兼容历史代码 / NAPI 抛 'cancelled' 字面量。
      let isAborted = CancelledError.is(e as Object);
      this.phase = isAborted ? DownloadPhase.ABORTED : DownloadPhase.ERROR;
      this.errorMessage = isAborted ? CancelledError.DEFAULT_MESSAGE : msg;
      // 失败后仍须等待并发分支真正退出。只展示首个业务错误，不能用被连带取消的阶段覆盖。
      const failed = runner.getFailedPhase() || this.phaseDetails.find((d: PhaseDetailModel): boolean =>
        d.status === 'running')?.phase || DownloadPhase.ERROR;
      this.lastFailedPhase = failed as DownloadPhase;
      for (const detail of this.phaseDetails) {
        // 失败详情由 failPhase 标记，取消或暂停不保留虚假的运行中分支、速率或剩余时间。
        if (detail.status === 'running') detail.status = 'pending';
      }
      this.updateActiveStats_();

      if (isAborted) {
        this.alog_.info(TAG, `Download aborted by user at phase=${this.lastFailedPhase}`, LOG_DOMAIN_DOWNLOAD)
      } else {
        this.alog_.error(TAG, `Download failed at phase=${this.lastFailedPhase}: ${msg}`, null, LOG_DOMAIN_DOWNLOAD)
        this.failPhase(this.lastFailedPhase, msg);

        // v5: 从 DownloadManager 拉最近的任务视图，提取 failedFiles/triedUrls 给 UI
        try {
          const branch = this.branches_.get(failed);
          if (branch !== undefined) {
            // 共享任务在下个事件轮就可回收，保存本分支的终态事实，不能等其它分支收尾后再查旧 ID。
            const view = branch.failureView;
            if (view) {
              this.lastTriedUrls = view.triedUrls || [];
              this.failedFilePaths = [];
              this.failedFileDetails = [];
              // 大范围失败也分片整理，保留全部路径和原始原因，避免单次构造上万条展示对象。
              let failureIndex = 0;
              for (let ff of (view.failedFiles || [])) {
                if (++failureIndex % 96 === 0) await new Promise<void>((resolve): void => { setTimeout(resolve, 0); });
                this.failedFilePaths.push(ff.localPath);
                let brief: FailedFileBrief = {
                  basename: ff.basename,
                  errorKind: ff.lastError ? ff.lastError.kind : '',
                  errorMessage: ff.lastError ? ff.lastError.message : '',
                  httpStatus: ff.lastError ? ff.lastError.httpStatus : 0,
                  triedUrls: ff.triedUrls || [],
                };
                this.failedFileDetails.push(brief);
              }
            }
          }
        } catch (fe) { /* best-effort */ }
      }

      // 失败后保留带 owner 的实例和临时材料；整合包父任务可沿原恢复计划继续。
      // 这里没有删除操作，日志必须反映保留行为，避免被误当成目录已删除的证据。
      try {
        // 失败不是用户授权清理：保留带 owner 的实例及用户配置，后续继续同一意图。
        this.alog_.info(TAG, `Retained incomplete target dir for recovery: ${targetDir}`, LOG_DOMAIN_DOWNLOAD);
      } catch (e2) { /* ignore */ }

      // 中止原因先交给 start 统一裁决，暂停不能短暂广播成可移除的取消终态。
      if (isAborted && this.cancelled) throw new CancelledError();
      this.notify();
      throw new Error(this.errorMessage);
    } finally {
      // 失败与取消保留现场；显式清理由 cancelAndAwait 在真实收敛后处理。
      // 已交付成功的清理失败只记日志，不能把完整实例改报安装失败。
      await this.settleNativeOwners_(true);
      if (this.phase === DownloadPhase.DONE) await this.cleanTempDir();
      // 2026-05-05 沙箱化: 无论成功失败都清理 installSandboxDir。
      // Phase 6.5: 由 ModloaderPhase 写入 state.installSandboxDir，从这里读出来清理。
      let sandbox = state.installSandboxDir;
      if (sandbox.length > 0) {
        await cleanInstallTree(sandbox);
        this.alog_.info(TAG, `Sandbox cleaned: ${sandbox}`, LOG_DOMAIN_DOWNLOAD)
      }
      this.runner_ = null;
      this.flowState_ = null;
    }
  }

  /** 按阶段名原地更新；分支切换没有先后完成含义，只有 Runner 确认成功才能标记完成。 */
  private handlePhaseProgress(p: PhaseProgress): void {
    const detail = this.phaseDetails.find((item: PhaseDetailModel): boolean => item.phase === p.phase);
    if (!detail || detail.status === 'done' || this.cancelled) return;
    detail.status = p.status === 'done' ? 'done' : 'running';
    detail.fraction = p.phaseProgress ?? p.progress;
    detail.speedBps = Math.max(0, p.speedBps);
    detail.etaSeconds = p.etaSeconds ?? -1;
    if (p.bytesDone !== undefined) detail.bytesDone = p.bytesDone;
    if (p.bytesTotal !== undefined) detail.bytesTotal = p.bytesTotal;
    if (p.current !== undefined) detail.current = p.current;
    if (p.total !== undefined) detail.total = p.total;
    if (p.progressEstimated !== undefined) detail.estimated = p.progressEstimated;
    if (p.verifiedBytes !== undefined) detail.verifiedBytes = p.verifiedBytes;
    if (p.verifiedFiles !== undefined) detail.verifiedFiles = p.verifiedFiles;
    if (p.receivedBytes !== undefined) detail.receivedBytes = p.receivedBytes;
    if (p.cachedBytes !== undefined) detail.cachedBytes = p.cachedBytes;
    if (detail.status === 'done') {
      // 只在阶段的 Promise 确认成功后采用完整计划。未知大小时保留已验证的真实字节，未拿到的数值不猜。
      if (detail.bytesTotal > 0) detail.verifiedBytes = detail.bytesTotal;
      if (detail.phase === DownloadPhase.CLIENT) detail.verifiedFiles = 1;
      // 加载器的 3/3 是安装步骤，不能把它投影为整合包详情里的三个已校验文件。
      else if ((detail.phase === DownloadPhase.LIBRARIES || detail.phase === DownloadPhase.ASSETS) &&
        detail.total > 0) detail.verifiedFiles = detail.total;
      detail.estimated = false;
    }
    if (p.message) detail.message = p.message;
    const running = this.phaseDetails.find((item: PhaseDetailModel): boolean => item.status === 'running');
    this.phase = (running?.phase ?? p.phase) as DownloadPhase;
    this.progress = Math.max(0, Math.min(99, Math.round(p.progress * 100)));
    this.updateActiveStats_();
    if (this.startTimeMs > 0) this.durationMs = Date.now() - this.startTimeMs;
    this.notify();
  }

  // ============================================================
  //  工具方法
  // ============================================================
  // Phase 6.5 重构后，installModLoader / findLoaderJson 移到 ModloaderPhase；
  // migrateSandboxLibraries / migrateLibrariesRecursive 移到 MergePhase；
  // writeTextFile / fileExists 移到对应 phase 的 static helper。

  private cleanTempDir(): Promise<void> { return cleanInstallTree(this.tempDir); }
}
