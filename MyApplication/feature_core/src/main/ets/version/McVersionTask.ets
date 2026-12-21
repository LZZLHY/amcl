/**
 * McVersionTask.ets — 把 DownloadTask（MC 整版下载）包装为 UnifiedDownloadAdapter
 *
 * 设计要点：
 *   - 持有底层 `DownloadTask` + 它的 `DownloadStateModel`（@Observed）
 *   - 在 `task.onStateChange` 里同步刷 `view` + `dlState`（dlState 给详情子视图复用）
 *   - 终态映射（DONE/ERROR/ABORTED/PAUSED）转 UnifiedTaskState
 *
 * 详情视图（Screen 10b）直接复用现有 `components/DownloadSheet.ets`，
 * 通过 `getDlState()` 拿到原始 `DownloadStateModel`。
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  UnifiedDownloadAdapter, UnifiedTaskView, UnifiedTaskState, TaskCategory,
} from '../download/UnifiedDownloadTask';
import {
  DownloadTask, DownloadPhase, DownloadStateModel, FailedFileBrief,
} from '../download/DownloadTask';
import { ModLoaderType, modLoaderDisplayName } from '../modloader/ModLoaderTypes';
import { DownloadTaskRegistry } from '../download/DownloadTaskRegistry';

const TAG = 'McVersionTask';

/** 阶段标签 -> 中文映射 */
function phaseLabel(p: string): string {
  switch (p) {
    case DownloadPhase.PREPARE:   return '准备版本信息';
    case DownloadPhase.CLIENT:    return '主程序 jar';
    case DownloadPhase.LIBRARIES: return '依赖库';
    case DownloadPhase.ASSETS:    return '游戏资源';
    case DownloadPhase.MODLOADER: return '安装 ModLoader';
    case DownloadPhase.MERGE:     return '合并版本';
    default:                       return p;
  }
}

/** 子标题按任务真实加载器命名，与安装阶段采用同一张名称表。 */
function loaderSubtitle(loaderType: ModLoaderType | null, loaderVersion: string): string {
  if (!loaderType) return '原版';
  const name = modLoaderDisplayName(loaderType) || loaderType;
  if (loaderVersion.length > 0) return name + ' ' + loaderVersion;
  return name;
}

/** DownloadPhase -> UnifiedTaskState */
function mapPhase(p: string): string {
  switch (p) {
    case DownloadPhase.PREPARE:   return UnifiedTaskState.PREPARING;
    case DownloadPhase.CLIENT:
    case DownloadPhase.LIBRARIES:
    case DownloadPhase.ASSETS:
    case DownloadPhase.MODLOADER:
    case DownloadPhase.MERGE:     return UnifiedTaskState.DOWNLOADING;
    case DownloadPhase.DONE:      return UnifiedTaskState.DONE;
    case DownloadPhase.ERROR:     return UnifiedTaskState.ERROR;
    case DownloadPhase.ABORTED:   return UnifiedTaskState.ABORTED;
    case DownloadPhase.PAUSED:    return UnifiedTaskState.PAUSED;
    default:                       return UnifiedTaskState.DOWNLOADING;
  }
}

export class McVersionTask implements UnifiedDownloadAdapter {
  readonly view: UnifiedTaskView = new UnifiedTaskView();
  /** 底层 task，详情子视图通过 getter 暴露 */
  private task_: DownloadTask;
  /**
   * @Observed DownloadStateModel —— 公开字段，供 DownloadTasksSheet 里的
   * DownloadSheet `@ObjectLink dlState` 直接绑定（ArkTS 要求 ObjectLink 绑定必须
   * 是字段访问，不能是方法调用返回值）。
   */
  readonly dlState: DownloadStateModel = new DownloadStateModel();
  /** 保留峰值查询兼容性。活动记录根据已验证的交付总量单独封账。 */
  private maxBytesEver_: number = 0;
  /** 出队时确定的活动身份；与 view、底层 logger、账本和重试父身份共用，排队前为 0。 */
  get startedAtMs(): number { return this.view.startedAtMs; }
  /** 可选：每次状态变化后回调（供整合包安装转发基础版本下载的细粒度进度）。 */
  onProgress: ((v: UnifiedTaskView) => void) | null = null;
  /** 作为整合包内部子流程时，由父任务统一通知队列，避免同一帧发出两套刷新。 */
  embedded: boolean = false;

  constructor(
    gameVersion: string,
    loaderType: ModLoaderType | null,
    loaderVersion: string,
    versionName: string,
    mcDir: string,
    filesDir: string,
    directoryOwner?: string,
  ) {
    this.view.id = 'mc:' + versionName;
    this.view.category = TaskCategory.MC_VERSION;
    this.view.phaseWeighted = true;
    // 领域输入由执行owner直接消费；页面离开、排队或卡片重试均沿用同一份固定元信息。
    this.view.activityMcDir = mcDir;
    this.view.activityGameVersion = gameVersion;
    this.view.activityLoaderType = loaderType ?? 'vanilla';
    this.view.activityLoaderVersion = loaderVersion;
    this.view.title = versionName;
    this.view.subtitle = loaderSubtitle(loaderType, loaderVersion);
    this.view.state = UnifiedTaskState.PREPARING;
    this.view.canViewDetail = true;
    this.view.canCancel = true;
    this.view.canPause = true;

    this.task_ = new DownloadTask(gameVersion, loaderType, loaderVersion, versionName, mcDir, filesDir, directoryOwner);
    // 身份在实际开始/重试前绑定，不能使用构造时间把排队和多次重试写入同一本账本。
    this.dlState.versionName = versionName;
    this.dlState.phase = DownloadPhase.PREPARE;
    this.dlState.phaseDetails = this.task_.phaseDetails;
    this.view.stages = this.task_.phaseDetails;

    this.task_.onStateChange = (t: DownloadTask) => this.handleStateChange_(t);
  }

  /** 暴露底层 task —— 仅 sheet "重试失败文件" / "查看错误" 等高级操作用 */
  getTask(): DownloadTask {
    return this.task_;
  }

  /** 返回曾观察到的最大工作量，供已有诊断调用方使用。 */
  getMaxBytesEver(): number {
    return this.maxBytesEver_;
  }

  start(): Promise<void> {
    // 兼容直接调用适配器的宿主；生产队列已在通知开账之前设置 startedAtMs。
    if (this.view.startedAtMs <= 0) this.view.startedAtMs = Date.now();
    this.task_.setActivityId(this.startedAtMs);
    return this.task_.start().catch((e: Error) => {
      // DownloadTask 在 catch 内部已经把 phase 设为 ERROR + 填了 errorMessage，
      // 这里只是把异常透传给 registry（让 enqueue 的 Promise reject）
      throw e;
    });
  }

  cancel(cleanupFiles: boolean): Promise<void> {
    return this.task_.cancelAndAwait(cleanupFiles);
  }

  pause(): Promise<void> {
    return this.task_.pause();
  }

  resume(): Promise<void> {
    // 取消后保留文件再继续时，调度器已分配新活动号。普通暂停恢复仍传回原号。
    this.task_.setActivityId(this.startedAtMs);
    return this.task_.resume();
  }

  retry(): Promise<void> {
    this.task_.setActivityId(this.startedAtMs);
    return this.task_.retry();
  }

  purgeNativeOwner(): boolean {
    return this.task_.purgeNativeOwners();
  }

  dispose(): void {
    // task 自身没有 dispose；GC 处理。这里把回调断开避免循环引用
    this.task_.onStateChange = null;
  }

  // ============================================================
  //  内部：DownloadTask 状态 -> UnifiedTaskView + DownloadStateModel
  // ============================================================

  private handleStateChange_(t: DownloadTask): void {
    const previous = this.view.state;
    const done = t.phase === DownloadPhase.DONE;
    // 活跃分支的统计在合并时自然归零，交付时改用全计划已验事实。公开视图和详情使用同一份结果。
    this.view.plannedBytes = t.plannedBytes;
    this.view.processedBytes = t.processedBytes;
    this.view.verifiedBytes = t.verifiedBytes;
    this.view.verifiedFiles = t.verifiedFiles;
    this.view.receivedBytes = t.receivedBytes;
    this.view.cachedBytes = t.cachedBytes;
    const bytesDone = done ? t.verifiedBytes : t.bytesDone;
    const bytesTotal = done ? t.verifiedBytes : t.bytesTotal;
    this.maxBytesEver_ = Math.max(this.maxBytesEver_, bytesTotal, t.plannedBytes);

    // ---- 同步 dlState（DownloadSheet 用） ----
    this.dlState.phase = t.phase;
    this.dlState.progress = t.progress;
    this.dlState.speed = t.speed;
    this.dlState.phaseDetails = t.phaseDetails;
    if (this.view.stages !== t.phaseDetails) this.view.stages = t.phaseDetails;
    this.dlState.etaSeconds = t.etaSeconds;
    this.dlState.durationMs = t.durationMs;
    this.dlState.bytesDone = bytesDone;
    this.dlState.bytesTotal = bytesTotal;
    this.dlState.errorKind = '';
    this.dlState.errorMessage = t.errorMessage || '';
    // 明细由版本任务按轮替换；普通进度不再复制数组，收齐后才一次交给详情层。
    this.dlState.failedFiles = t.failedFileDetails;

    // ---- 同步 view（TaskCard 用） ----
    this.view.state = mapPhase(t.phase);
    this.view.progress = t.progress;
    this.view.bytesDone = bytesDone;
    this.view.bytesTotal = bytesTotal;
    this.view.etaSeconds = t.etaSeconds;
    this.view.durationMs = t.durationMs;
    this.view.speedBps = t.speedBps;
    this.view.progressEstimated = !done && t.progressEstimated;
    this.view.errorKind = '';
    this.view.errorMessage = t.errorMessage || '';

    // 多分支并行时卡片和整合包父任务必须看到相同的阶段与计数，不能把 JAR 字节数拼成文件数。
    const labels: string[] = [];
    for (const detail of t.phaseDetails) {
      if (detail.status !== 'running') continue;
      if (detail.phase === DownloadPhase.ASSETS && detail.total === 0) labels.push('准备游戏资源');
      else if (detail.phase === DownloadPhase.MODLOADER) labels.push(detail.label);
      else labels.push(phaseLabel(detail.phase));
    }
    this.view.currentLabel = labels.length > 0 ? labels.join(' · ') : phaseLabel(t.phase);
    this.view.filesDone = done ? t.verifiedFiles : t.filesDone;
    this.view.filesTotal = done ? t.verifiedFiles : t.filesTotal;

    // 操作可用性
    let phase = t.phase;
    let active2 = phase !== DownloadPhase.DONE && phase !== DownloadPhase.ERROR
              && phase !== DownloadPhase.ABORTED && phase !== DownloadPhase.PAUSED;
    this.view.canPause = active2;
    this.view.canResume = phase === DownloadPhase.PAUSED || phase === DownloadPhase.ABORTED;
    this.view.canCancel = active2 || phase === DownloadPhase.PAUSED;
    this.view.canRetry = phase === DownloadPhase.ERROR || phase === DownloadPhase.ABORTED
                     || phase === DownloadPhase.PAUSED;
    this.view.canViewDetail = true;

    // 通知 registry（让 stats bar / FAB 跟着刷新）
    try {
      // 同一状态下的字段变动由 @ObjectLink 观察；只有阶段状态切换才要求重建筛选与业务投影。
      if (!this.embedded) DownloadTaskRegistry.instance().notifyChange(previous === this.view.state && active2);
    } catch (e) {
      let err = e as Error;
      hilog.warn(0x0000, TAG, 'notifyChange threw: %{public}s', err.message);
    }

    // 转发细粒度进度（整合包安装的 base 阶段订阅此回调）
    if (this.onProgress !== null) {
      try { this.onProgress(this.view); } catch (e) { /* ignore */ }
    }
  }

}
