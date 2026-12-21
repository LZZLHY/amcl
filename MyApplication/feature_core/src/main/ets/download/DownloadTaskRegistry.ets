/**
 * DownloadTaskRegistry.ets — 全局下载任务注册中心（2026-05-22）
 *
 * 单例 + 监听器模式：所有下载入口（Index.beginDownload / ModBrowsePage.executeInstall
 * / SettingsTab JDK 按钮 / 自动 JDK bootstrap）改为 `registry.enqueue(adapter)`。
 *
 * 主要职责：
 *   - 持有 adapter 引用，避免 GC
 *   - 统一 `start / cancel / pause / resume / retry / purge` API
 *   - 提供 view 快照给 `DownloadTasksSheet` 渲染
 *   - 通过 `addListener` 让 UI 在 task 状态变化时刷新（@ObjectLink 已经处理单字段刷新；
 *     listener 主要负责"新增 / 移除"这种数组级变化）
 *
 * 注意：Registry 使用 FIFO 公平队列，并以 maxConcurrent 限制同时运行任务数。
 *
 * 相关文档：docs/guides/download-multi-task-design.md § 四.2 + § 五 Phase 2
 */

import { AppLogger } from 'commons';
import { LOG_DOMAIN_DOWNLOAD } from 'commons';
import { ProcessActivityCoordinator } from './ProcessActivityCoordinator';
import { getTaskActivityOwner, reserveTaskActivityId } from './TaskActivityOwner';
import {
  UnifiedDownloadAdapter, UnifiedTaskView, UnifiedTaskState,
  isInProgressState, isTerminalState, aggregateProgress, TaskCategory, TaskRetryStrategy,
} from './UnifiedDownloadTask';

const TAG = 'DownloadTaskRegistry';

/** 监听器签名：任意 task 增/删/状态变化时被调用 */
// true 只表示同一批活动卡片的进度字段有变化，未带参数的原有监听器继续收到所有事件。
export type RegistryListener = (progressOnly?: boolean) => void;

class PendingStart {
  /** 首次执行/重试开启新活动，暂停恢复沿用同一活动。 */
  newAttempt: boolean;
  startState: string;
  action: () => Promise<void>;
  resolve: () => void;
  reject: (error: Error) => void;

  constructor(startState: string, action: () => Promise<void>,
              resolve: () => void, reject: (error: Error) => void, newAttempt: boolean = true) {
    this.newAttempt = newAttempt;
    this.startState = startState;
    this.action = action;
    this.resolve = resolve;
    this.reject = reject;
  }
}

export class DownloadTaskRegistry {
  private static _instance: DownloadTaskRegistry | null = null;

  /** id -> adapter 映射（id 是 adapter.view.id） */
  private adapters_: Map<string, UnifiedDownloadAdapter> = new Map();
  /** 等待旧 Native 释放的准入预约；异步等待期间同 ID 仍只能有一个候选 owner。 */
  private admissions_: Map<string, UnifiedDownloadAdapter> = new Map();
  /** 排队和暂停任务都已离开运行槽，由取消者独占原活动，直至清理和结束记录已交接。 */
  private cancellations_: Map<string, Promise<void>> = new Map();
  /** 维持插入顺序的 id 数组（Map.values() 顺序在 ArkTS 严格模式下不保证） */
  private orderedIds_: string[] = [];
  private listeners_: RegistryListener[] = [];
  private progressOnly_: boolean = true;
  /** Registry 层任务并发上限；native 内部线程并发仍由引擎自行控制。 */
  maxConcurrent: number = 3;
  private waitingIds_: string[] = [];
  private runningIds_: string[] = [];
  private pendingStarts_: Map<string, PendingStart> = new Map();
  /** 开账期间仍持有运行槽；取消必须阻止尚未调用的producer，不能被start中的复位覆盖。 */
  private openingIds_: Set<string> = new Set<string>();
  private cancelledOpenings_: Set<string> = new Set<string>();
  /** 重试准入反馈属于原请求代次；迟到拒绝不能覆盖同 adapter 后来一次尝试的提示。 */
  private retryFeedback_: Map<string, number> = new Map();
  private nextRetryFeedback_: number = 0;
  /** 依赖任务的 UI 身份归属。成员可独立展示，但执行、取消、重试仍由整组 owner 统一负责。 */
  private attachedOwners_: Map<string, string> = new Map();
  /** 应用覆盖安装持有的空闲租约；含解压/验证/processor 阶段，不能只观察 Native 下载终态。 */
  private replacementHeld_: boolean = false;
  private acquireFileLease_: (() => number) | undefined = undefined;
  private releaseFileLease_: ((token: number) => void) | undefined = undefined;
  /** Entry注入进程内真实Native共享租约，HAR不反向依赖libentry或UIContext。 */
  setFileLeaseProvider(acquire: () => number, release: (token: number) => void): void {
    this.acquireFileLease_ = acquire; this.releaseFileLease_ = release;
  }
  /** 终态只开放适配器已声明的恢复方式，generic取消不得提升执行能力。 */
  private enableRecovery_(adapter: UnifiedDownloadAdapter): void {
    const strategy = adapter.retryStrategy ?? TaskRetryStrategy.INTERNAL;
    adapter.view.retryStrategy = strategy;
    adapter.view.canRetry = strategy === TaskRetryStrategy.INTERNAL;
    adapter.view.canRecoverExternally = strategy === TaskRetryStrategy.EXTERNAL_UPDATE || strategy === TaskRetryStrategy.EXTERNAL_EXPORT;
  }

  /** 在同一 ArkTS 事件循环内原子检查并封住新入队，返回幂等释放函数。 */
  acquireReplacementLease(): () => void {
    if (this.replacementHeld_ || this.activeCount() > 0 || this.waitingCount() > 0 ||
      this.runningIds_.length > 0 || this.pendingStarts_.size > 0 || this.admissions_.size > 0 || this.cancellations_.size > 0) {
      throw new Error('下载、解压或文件安装任务尚未结束，请完成后再更新应用');
    }
    this.replacementHeld_ = true;
    let released = false;
    return (): void => { if (!released) { released = true; this.replacementHeld_ = false; } };
  }

  static instance(): DownloadTaskRegistry {
    if (!DownloadTaskRegistry._instance) {
      DownloadTaskRegistry._instance = new DownloadTaskRegistry();
    }
    return DownloadTaskRegistry._instance;
  }

  /** 更新父活动与其下载子任务共用单调主键分配器，避免同毫秒与并行 JDK/游戏包下载撞账。 */
  reserveActivityId(minimum: number = 0): number {
    return reserveTaskActivityId(minimum);
  }

  // ============================================================
  //  注册 / 启动
  // ============================================================

  /**
   * 把 adapter 加入 FIFO 队列。最多同时运行 maxConcurrent 个任务；返回 Promise reflect 终态。
   */
  enqueue(adapter: UnifiedDownloadAdapter): Promise<void> {
    // 排队、旧 Native 等待及整个 action 都是持续任务。同步占位封住共享游戏准入窗口；
    // 仅 Promise 真正结束才释放，不依据 view.state 或下载 complete 回调。
    let release: (() => void) | undefined = undefined;
    try {
      release = ProcessActivityCoordinator.instance().acquireFileTask('下载或安装任务');
      return this.enqueueInternal_(adapter).finally(release);
    } catch (error) {
      if (release !== undefined) release();
      return Promise.reject(error as Error);
    }
  }

  /**
   * 首页一次安装可跨越多次暂停。普通 enqueue 仍在每次 action 结束时归还文件预约，
   * 仅原安装的完成通知继续等待，避免暂停误触发 Fabric API，或把后来重试当成原请求成功。
   */
  async enqueueVersionInstall(adapter: UnifiedDownloadAdapter): Promise<void> {
    await this.enqueue(adapter);
    const view = adapter.view;
    if (view.state === UnifiedTaskState.DONE) return;
    const original = view.startedAtMs;
    await new Promise<void>((resolve, reject): void => {
      const observe = (): void => {
        const replaced = this.adapters_.get(view.id) !== adapter || view.startedAtMs !== original;
        if (!replaced && (this.runningIds_.indexOf(view.id) >= 0 || this.isCancelling(view.id) ||
          !isTerminalState(view.state))) return;
        // 通知时仍在遍历监听器，下一微任务再解除订阅，避免跳过相邻观察者。
        Promise.resolve().then((): void => this.removeListener(observe));
        if (!replaced && view.state === UnifiedTaskState.DONE) resolve();
        else reject(new Error(replaced ? '原安装任务已变化' : view.errorMessage || '已取消'));
      };
      this.addListener(observe);
      observe();
    });
  }

  /** 原入队算法；外层预约同时覆盖异步旧 owner 清理等待。 */
  private enqueueInternal_(adapter: UnifiedDownloadAdapter): Promise<void> {
    if (this.replacementHeld_) return Promise.reject(new Error('应用正在更新，暂不可开始文件任务'));
    let id = adapter.view.id;
    if (id.length === 0) {
      return Promise.reject(new Error('adapter.view.id 不能为空'));
    }
    if (this.admissions_.has(id)) return Promise.reject(new Error('任务正在等待旧下载资源释放：' + adapter.view.title));
    if (this.cancellations_.has(id)) return Promise.reject(new Error('任务仍在结束：' + adapter.view.title));

    let existing = this.adapters_.get(id);
    if (existing) {
      if (!isTerminalState(existing.view.state) || this.runningIds_.indexOf(id) >= 0) {
        AppLogger.warn(TAG, `enqueue rejected: task id=${id} already active (state=${existing.view.state})`, null, LOG_DOMAIN_DOWNLOAD);
        return Promise.reject(new Error('任务 "' + adapter.view.title + '" 已在进行中'));
      }
      // ⚠️ 2026-08-04：这里原来是"一次 purge 不成功就直接 reject"。
      //   但 native 侧从 cancel/失败到真正 execution-settled 需要等 worker + curl 收敛，
      //   实测可达数秒；单次判定过于苛刻，用户点重新下载就收到「旧 native 资源尚未释放」，
      //   只能自己反复点。给一个有限等待窗口（~3s，每 300ms 一次），和
      //   JdkInstallTask.retry() 里已验证过的做法保持一致。
      if (!this.tryPurgeNativeOwner_(id, existing)) {
        let pendingAdapter: UnifiedDownloadAdapter = adapter;
        let staleAdapter: UnifiedDownloadAdapter = existing;
        // 在第一个 await 前预约 ID。释放资源的等待者也是 owner，后到者不能绕过它。
        this.admissions_.set(id, pendingAdapter);
        return this.purgeThenEnqueue_(id, pendingAdapter, staleAdapter).finally((): void => {
          if (this.admissions_.get(id) === pendingAdapter) this.admissions_.delete(id);
        });
      }
      this.removeInternal_(id);
    }

    return this.commitEnqueue_(id, adapter);
  }

  /**
   * 等旧 native execution 收敛后再入队。窗口内每 300ms 复查一次，最多 ~3s。
   * 期间若该 id 已被别处清理（用户手动清理 / purgeFinished），直接走正常入队。
   */
  private async purgeThenEnqueue_(
    id: string,
    adapter: UnifiedDownloadAdapter,
    stale: UnifiedDownloadAdapter,
  ): Promise<void> {
    AppLogger.info(TAG,
      `enqueue: waiting for native purge of stale task id=${id}`, LOG_DOMAIN_DOWNLOAD);
    for (let i = 0; i < 10; i++) {
      await new Promise<void>((r: () => void): void => { setTimeout((): void => r(), 300); });
      if (this.adapters_.get(id) !== stale) break;          // 已被别处清理
      if (this.tryPurgeNativeOwner_(id, stale)) break;
    }
    if (this.adapters_.get(id) === stale) {
      if (!this.tryPurgeNativeOwner_(id, stale)) {
        throw new Error('任务 "' + adapter.view.title + '" 的旧下载资源仍在释放，请稍后再试');
      }
      this.removeInternal_(id);
    }
    return this.commitEnqueue_(id, adapter);
  }

  /** 冷启动只把未结安装登记成可操作的卡片，不开账、不占队列槽、不写目录。已有任务永远优先。
   * 扫描结果可跨事件轮，提交时再次核对同名、待准入、停止中和已有卡片，并且只刷新列表一次。 */
  restoreInactive(tasks: UnifiedDownloadAdapter[]): number {
    if (this.replacementHeld_) return 0;
    let added = 0;
    for (const task of tasks) {
      const view = task.view;
      if (!view.restored || view.startedAtMs !== 0 || view.category !== TaskCategory.MODPACK ||
          (view.state !== UnifiedTaskState.PAUSED && view.state !== UnifiedTaskState.DONE) ||
          this.adapters_.has(view.id) || this.admissions_.has(view.id) || this.cancellations_.has(view.id)) continue;
      this.adapters_.set(view.id, task);
      this.orderedIds_.push(view.id);
      added++;
    }
    if (added > 0) this.notify();
    return added;
  }

  /** 真正落地入队（adapters_ 登记 + waiting/pending 配对 + drain）。 */
  private commitEnqueue_(id: string, adapter: UnifiedDownloadAdapter): Promise<void> {
    if (this.replacementHeld_) return Promise.reject(new Error('应用正在更新，暂不可开始文件任务'));
    // 异步 purge 后必须重新检查，不得把另一个新任务当作已删除的 stale 直接覆盖。
    if (this.adapters_.has(id)) return Promise.reject(new Error('任务已被新的下载占用：' + adapter.view.title));
    this.adapters_.set(id, adapter);
    this.orderedIds_.push(id);
    adapter.view.retryStrategy = adapter.retryStrategy ?? TaskRetryStrategy.INTERNAL;
    adapter.view.canRecoverExternally = false;
    adapter.view.state = UnifiedTaskState.WAITING;
    adapter.view.progress = 0;
    adapter.view.queuePosition = 0;
    // 同 scheduleAction_：入队前清掉可能残留的同 id waiting 条目，
    // 保证 waitingIds_ 与 pendingStarts_ 严格一一对应（失步会导致任务永久卡 PREPARING）。
    let staleWaiting = this.waitingIds_.indexOf(id);
    if (staleWaiting >= 0) {
      this.waitingIds_.splice(staleWaiting, 1);
      AppLogger.warn(TAG,
        `enqueue: removed stale waiting entry for id=${id}`, null, LOG_DOMAIN_DOWNLOAD);
    }
    AppLogger.info(TAG, `enqueue: id=${id} category=${adapter.view.category} title=${adapter.view.title}`, LOG_DOMAIN_DOWNLOAD);

    return new Promise<void>((resolve: () => void, reject: (error: Error) => void) => {
      let pending = new PendingStart(UnifiedTaskState.PREPARING,
        (): Promise<void> => adapter.start(), resolve, reject);
      this.pendingStarts_.set(id, pending);
      this.waitingIds_.push(id);
      this.updateQueuePositions_();
      this.notify();
      this.drainQueue_();
    });
  }

  // ============================================================
  //  操作（按 id 派发到 adapter）
  // ============================================================

  /**
   * 注册同一事务的依赖任务，不把它放进 FIFO 或 runningIds_。
   * 父任务已占调度槽，子文件在其内部受限并发；再次入队子任务会造成单槽队列自锁。
   * 只允许现存独立 owner 创建唯一成员，避免其他任务接管成员的进度或 native 所有权。
   */
  attachTask(ownerId: string, adapter: UnifiedDownloadAdapter): void {
    if (!this.adapters_.has(ownerId) || this.attachedOwners_.has(ownerId))
      throw new Error('依赖任务缺少有效的安装任务');
    const id = adapter.view.id;
    if (id.length === 0 || id === ownerId || this.adapters_.has(id))
      throw new Error('依赖任务标识重复：' + id);
    this.adapters_.set(id, adapter);
    this.attachedOwners_.set(id, ownerId);
    this.orderedIds_.push(id);
    AppLogger.info(TAG, `attach: owner=${ownerId} id=${id} title=${adapter.view.title}`, LOG_DOMAIN_DOWNLOAD);
    this.notify();
  }

  /**
   * owner 新一轮解析前替换旧的依赖视图。调用方必须先释放上一轮全部 native owner；
   * 本方法只清 UI/操作关系，既不启动下载，也不删除暂存文件。
   */
  clearAttachedTasks(ownerId: string): void {
    const ids: string[] = [];
    this.attachedOwners_.forEach((owner: string, id: string): void => { if (owner === ownerId) ids.push(id); });
    for (const id of ids) this.removeInternal_(id);
    if (ids.length > 0) this.notify();
  }

  cancel(id: string, cleanupFiles: boolean = false, onStarted?: (owner: UnifiedDownloadAdapter) => void): Promise<void> {
    // 排队取消先拒绝原 enqueue Promise，再异步清理；独立预约覆盖取消真正收口，
    // 防止列表已显示 Aborted 时共享游戏插入并在退出时终止文件清理。
    let release: (() => void) | undefined = undefined;
    try {
      release = ProcessActivityCoordinator.instance().acquireFileTask('文件任务清理');
      return this.cancelInternal_(id, cleanupFiles, onStarted).finally(release);
    } catch (error) {
      if (release !== undefined) release();
      return Promise.reject(error as Error);
    }
  }

  /** 选择确认会先持久化计划，须在写入前检查取消是否仍占用本任务。 */
  isCancelling(id: string): boolean {
    return this.cancellations_.has(id);
  }

  /** 运行中的生产者在 executeAttempt_ 收尾。已经交还运行槽的任务由取消请求收尾。 */
  private cancelInternal_(id: string, cleanupFiles: boolean, onStarted?: (owner: UnifiedDownloadAdapter) => void): Promise<void> {
    if (this.replacementHeld_) return Promise.reject(new Error('应用正在更新，暂不可修改文件任务'));
    let cancelling = this.cancellations_.get(id);
    if (cancelling !== undefined) return cancelling;
    const ownerId = this.attachedOwners_.get(id);
    if (ownerId !== undefined) return this.cancel(ownerId, cleanupFiles,onStarted);
    let a = this.adapters_.get(id);
    if (!a) {
      AppLogger.warn(TAG, `cancel: id=${id} not found`, null, LOG_DOMAIN_DOWNLOAD);
      return Promise.resolve();
    }
    if (this.openingIds_.has(id)) {
      // 此时producer尚未执行，只登记取消意图；开账完成后由同一执行finally封ABORTED。
      if (onStarted) onStarted(a);
      this.cancelledOpenings_.add(id);
      a.view.canCancel = false;
      return Promise.resolve();
    }
    let waitingIndex = this.waitingIds_.indexOf(id);
    if (waitingIndex >= 0) {
      this.waitingIds_.splice(waitingIndex, 1);
      let pending = this.pendingStarts_.get(id);
      this.pendingStarts_.delete(id);
      a.view.state = UnifiedTaskState.ABORTED;
      a.view.queuePosition = 0;
      // 2026-08-04：取消**队列中**的任务过去只改 state，不复位操作标志、也从不通知
      // adapter。后果：卡片上「取消」按钮还在（canCancel 仍为 true）、重试按钮却没有
      // （canRetry 仍为 false），于是既不能重试也不能删除 —— 只能等进程重启。
      // 现在补齐两件事：给 adapter 一次释放资源的机会，并把标志改成"可重试、不可取消"。
      a.view.canCancel = false;
      a.view.canPause = false;
      a.view.canResume = false;
      a.view.canRetry = false;
      let adapter: UnifiedDownloadAdapter = a;
      // 先登记取消 owner，再调用可能同步通知的 adapter，避免重入启动下一轮。
      if (pending?.newAttempt === true || adapter.view.startedAtMs <= 0) adapter.view.startedAtMs = this.reserveActivityId();
      // 回调可同步触发清理或再次取消。先登记本次清理，再报告独立的活动号。
      const completion = Promise.resolve().then(async (): Promise<void> => {
        if (onStarted) onStarted(adapter);
        // 排队取消仍是一条真实用户结果。先建立身份，再等待适配器清理，最后持久封账。
        try { await getTaskActivityOwner().beginTask(adapter.view); }
        catch (error) { AppLogger.warn(TAG, '排队取消活动开账失败，取消仍继续', error, LOG_DOMAIN_DOWNLOAD); }
        await adapter.cancel(cleanupFiles);
      })
        .catch((e: Error): void => { adapter.view.errorMessage = e.message; })
        .finally(async (): Promise<void> => {
          adapter.view.state = UnifiedTaskState.ABORTED;
          await getTaskActivityOwner().finishTask(adapter.view);
          this.cancellations_.delete(id);
          this.enableRecovery_(adapter);
          this.notify();
        });
      this.cancellations_.set(id, completion);
      if (pending) pending.reject(new Error('已取消'));
      this.updateQueuePositions_();
      this.notify();
      this.drainQueue_();
      return completion;
    }
    if (a.view.state === UnifiedTaskState.PAUSED) {
      // 等待确认的任务可能早已交还运行槽。先登记，再允许适配器同步通知页面。
      const adapter: UnifiedDownloadAdapter = a;
      const activityId = adapter.view.startedAtMs;
      const completion = Promise.resolve().then(async (): Promise<void> => {
        if (onStarted) onStarted(adapter);
        try {
          await adapter.cancel(cleanupFiles);
        } finally {
          // 取消失败不能伪造 ABORTED。仅接管本次活动的真实终态，写盘失败沿用原补写队列。
          if (this.adapters_.get(id) === adapter && adapter.view.startedAtMs === activityId &&
            isTerminalState(adapter.view.state)) {
            await getTaskActivityOwner().finishTask(adapter.view);
          }
        }
      }).finally((): void => {
        this.cancellations_.delete(id);
        this.notify();
      });
      this.cancellations_.set(id, completion);
      return completion;
    }
    // 运行中也先登记唯一收尾操作，再进入可能同步回调的适配器。重复点击返回原 Promise。
    const adapter = a;
    const activity = adapter.view.startedAtMs;
    const completion = Promise.resolve().then(async (): Promise<void> => {
      if (this.adapters_.get(id) !== adapter || adapter.view.startedAtMs !== activity ||
          isTerminalState(adapter.view.state)) return;
      if (onStarted) onStarted(adapter);
      await adapter.cancel(cleanupFiles);
    }).finally((): void => {
      if (this.cancellations_.get(id) === completion) this.cancellations_.delete(id);
      if (this.adapters_.get(id) === adapter && adapter.view.startedAtMs === activity) {
        adapter.view.cancelling = false;
        this.notify();
      }
    });
    this.cancellations_.set(id, completion);
    adapter.view.cancelling = true;
    this.notify();
    return completion;
  }

  pause(id: string): Promise<void> {
    let a = this.adapters_.get(id);
    if (!a || this.isCancelling(id) || !a.view.canPause || a.view.state === UnifiedTaskState.WAITING) return Promise.resolve();
    return a.pause().then(() => this.notify());
  }

  resume(id: string, onStarted?: (owner: UnifiedDownloadAdapter) => void): Promise<void> {
    let a = this.adapters_.get(id);
    if (!a || !a.view.canResume) return Promise.resolve();
    let adapter: UnifiedDownloadAdapter = a;
    return this.scheduleAction_(id, UnifiedTaskState.PREPARING,
      (): Promise<void> => {
        // 出队、正式活动建立后才报告属于本次请求的执行者；等待槽位不冒充已经运行。
        if (onStarted) onStarted(adapter);
        return adapter.resume();
      });
  }

  retry(id: string, onStarted?: (owner: UnifiedDownloadAdapter) => void): Promise<void> {
    const ownerId = this.attachedOwners_.get(id);
    if (ownerId !== undefined) return this.retry(ownerId,onStarted);
    let a = this.adapters_.get(id);
    // 诊断（2026-07-29）：重试点了没反应且**零日志**，说明被这里的静默 return 吞掉了。
    // 把每次 retry 入口的关键状态打出来，定位到底是 adapter 丢了还是 canRetry 为 false。
    AppLogger.info(TAG,
      `retry() entry: id=${id} found=${a !== undefined} `
      + (a !== undefined
          ? `state=${a.view.state} canRetry=${a.view.canRetry} `
            + `pending=${this.pendingStarts_.has(id)} running=${this.runningIds_.indexOf(id) >= 0}`
          : ''),
      LOG_DOMAIN_DOWNLOAD);
    if (!a) {
      AppLogger.warn(TAG, `retry ignored: adapter not found id=${id}`, null, LOG_DOMAIN_DOWNLOAD);
      return Promise.resolve();
    }
    if ((a.retryStrategy ?? TaskRetryStrategy.INTERNAL) !== TaskRetryStrategy.INTERNAL) {
      // 应用更新和导出都必须重走完整业务流程，保留既有自更新恢复契约中的明确提示。
      return Promise.reject(new Error('此任务需要通过原业务入口重新检查，完成完整流程后恢复'));
    }
    if (!a.view.canRetry) {
      AppLogger.warn(TAG,
        `retry ignored: canRetry=false id=${id} state=${a.view.state}`, null, LOG_DOMAIN_DOWNLOAD);
      return Promise.resolve();
    }
    let adapter: UnifiedDownloadAdapter = a;
    const feedback: number = ++this.nextRetryFeedback_;
    this.retryFeedback_.set(id, feedback);
    const previousState: string = adapter.view.state;
    const previousActivity: number = adapter.view.startedAtMs;
    let invoked: boolean = false;
    return this.scheduleAction_(id, UnifiedTaskState.PREPARING,
      (): Promise<void> => {
        invoked = true;
        if (onStarted) onStarted(adapter);
        return adapter.retry();
      }, true).catch((e: Error) => {
      AppLogger.warn(TAG, `retry id=${id} threw`, e, LOG_DOMAIN_DOWNLOAD);
      // Sheet 不等待 retry Promise。尚未入队/执行的准入拒绝必须投影到原卡片，而不能
      // 只写日志；保留原 state/canRetry，不把“游戏正在运行”伪装成新下载尝试失败。
      // 四重身份约束排除新 adapter、新请求代次、新活动和已调度后继；旧 catch 即使
      // 晚到，也不能覆盖另一次正在运行或已经完成的尝试所发布的错误与进度。
      if (!invoked && this.adapters_.get(id) === adapter && this.retryFeedback_.get(id) === feedback &&
          adapter.view.state === previousState && adapter.view.startedAtMs === previousActivity &&
          !this.pendingStarts_.has(id) && this.runningIds_.indexOf(id) < 0 && this.waitingIds_.indexOf(id) < 0) {
        adapter.view.errorMessage = e.message;
      }
      this.notify();
    }).finally((): void => {
      if (this.retryFeedback_.get(id) === feedback) this.retryFeedback_.delete(id);
    });
  }

  private scheduleAction_(id: string, startState: string, action: () => Promise<void>, newAttempt: boolean = false): Promise<void> {
    // resume/retry 不一定经过 enqueue；在任何状态改写和 action 调度前同样同步预约。
    let release: (() => void) | undefined = undefined;
    try {
      release = ProcessActivityCoordinator.instance().acquireFileTask('下载或安装任务');
      return this.scheduleReservedAction_(id, startState, action, newAttempt).finally(release);
    } catch (error) {
      if (release !== undefined) release();
      return Promise.reject(error as Error);
    }
  }

  /** 原 FIFO 调度；调用方保留持续预约直到实际 action 的 finally 结束。 */
  private scheduleReservedAction_(id: string, startState: string, action: () => Promise<void>, newAttempt: boolean = false): Promise<void> {
    if (this.replacementHeld_) return Promise.reject(new Error('应用正在更新，暂不可恢复文件任务'));
    if (this.cancellations_.has(id)) return Promise.reject(new Error('任务仍在取消收尾，请稍后重试'));
    let a = this.adapters_.get(id);
    if (!a) return Promise.reject(new Error('任务不存在: ' + id));
    if (this.pendingStarts_.has(id) || this.runningIds_.indexOf(id) >= 0) {
      return Promise.reject(new Error('任务已在队列或运行中: ' + id));
    }
    // ⚠️ 2026-07-29 根因修复（重试永久卡住）：
    //   守卫过去只查 pendingStarts_ / runningIds_，**没查 waitingIds_**。
    //   一旦 waitingIds_ 里残留了 id 而它的 pending 条目已被清掉（两者失步），
    //   每次重试都会再 push 一个同 id，而 drainQueue_ 取到 pending=undefined 后
    //   静默丢弃 → 队列里永远堆着这个 id、任务永远起不来。
    //   真机日志实锤：`drainQueue_: running=[] limit=3 waiting=[jdk:21]` 反复出现，
    //   且 adapter.retry() 从未被调用。
    //   这里在重新入队前先把陈旧残留摘掉，保证 waitingIds_ 与 pendingStarts_ 严格配对。
    let staleWaiting = this.waitingIds_.indexOf(id);
    if (staleWaiting >= 0) {
      this.waitingIds_.splice(staleWaiting, 1);
      AppLogger.warn(TAG,
        `scheduleAction_: removed stale waiting entry for id=${id} before re-enqueue`,
        null, LOG_DOMAIN_DOWNLOAD);
    }
    // 保留材料的取消与失败后重选都可走 resume；只有仍开着的暂停活动才能复用旧号。
    // 准入失败不改父子关系，排队取消与真正出队沿用同一判定。
    if (a.view.startedAtMs > 0) {
      if (a.view.state === UnifiedTaskState.PAUSED) {
        newAttempt = !getTaskActivityOwner().hasOpenTask(a.view.startedAtMs);
      } else if (isTerminalState(a.view.state)) {
        newAttempt = true;
      }
      if (newAttempt) {
        a.view.parentActivityId = a.view.startedAtMs;
        a.view.activityRelation = 'retry';
      }
    }
    // 调度器受理即收回原来的继续和重试资格。排队、开账都可能跨事件轮，不能等到
    // adapter.start 才隐藏旧操作。准入拒绝在本段之前返回，原卡仍能重试或恢复。
    a.view.canResume = false;
    a.view.canRetry = false;
    a.view.canPause = false;
    if (a.view.category === TaskCategory.MODPACK) {
      a.view.restored = false;
      a.view.canCancel = true;
      a.view.progressPending = true;
      a.view.currentLabel = '等待开始安装';
    }
    a.view.state = UnifiedTaskState.WAITING;
    a.view.queuePosition = 0;
    return new Promise<void>((resolve: () => void, reject: (error: Error) => void) => {
      this.pendingStarts_.set(id, new PendingStart(startState, action, resolve, reject, newAttempt));
      this.waitingIds_.push(id);
      this.updateQueuePositions_();
      this.notify();
      this.drainQueue_();
    });
  }

  private drainQueue_(): void {
    let configured = Math.floor(this.maxConcurrent);
    let limit = Number.isFinite(configured) && configured > 0 ? configured : 1;
    // 诊断（2026-07-29）：retry 通过了 scheduleAction_（已入 waitingIds_）却从未调到
    // adapter.retry()，只可能是这里的并发闸门没放行。把闸门状态打出来。
    if (this.waitingIds_.length > 0) {
      AppLogger.info(TAG,
        `drainQueue_: running=[${this.runningIds_.join(',')}] limit=${limit} `
        + `waiting=[${this.waitingIds_.join(',')}]`,
        LOG_DOMAIN_DOWNLOAD);
    }
    while (this.runningIds_.length < limit && this.waitingIds_.length > 0) {
      let idValue = this.waitingIds_.shift();
      if (idValue === undefined) break;
      let id: string = idValue;
      let pendingValue = this.pendingStarts_.get(id);
      AppLogger.info(TAG,
        `drainQueue_ loop: id=${id} hasPending=${pendingValue !== undefined} `
        + `hasAdapter=${this.adapters_.get(id) !== undefined} pendingKeys=[${Array.from(this.pendingStarts_.keys()).join(',')}]`,
        LOG_DOMAIN_DOWNLOAD);
      if (pendingValue === undefined) {
        // ⚠️ 2026-07-29 修复「取消后点重试永久卡住」：
        //   这里原本静默 continue。真机日志实锤（drainQueue_: running=[] limit=3
        //   waiting=[jdk:21] 反复出现、adapter.retry() 从不被调用、view 永久 preparing）：
        //   waitingIds_ 里有 id，但 pendingStarts_ 里没有对应条目 —— 二者失步。
        //   一旦发生，这个 id 每轮都被 shift 掉又静默丢弃，任务卡在 PREPARING：
        //   isInProgressState 恒真 → remove() 拒绝清理 → 用户怎么点重试都没反应。
        //   现在把它落到 ERROR 终态并说明原因，让用户能重试/清理，而不是无声卡死。
        let orphanAdapter = this.adapters_.get(id);
        if (orphanAdapter !== undefined && !isTerminalState(orphanAdapter.view.state)) {
          orphanAdapter.view.state = UnifiedTaskState.ERROR;
          orphanAdapter.view.errorMessage = '任务调度状态失步，请重试';
          orphanAdapter.view.queuePosition = 0;
          orphanAdapter.view.canCancel = false;
          this.enableRecovery_(orphanAdapter);
        }
        AppLogger.warn(TAG,
          `drainQueue_: waiting/pending desync for id=${id}; forced to ERROR so it stays retryable`,
          null, LOG_DOMAIN_DOWNLOAD);
        this.pendingStarts_.delete(id);
        this.notify();
        continue;
      }
      let adapterValue = this.adapters_.get(id);
      if (adapterValue === undefined) {
        pendingValue.reject(new Error('任务在启动前已移除: ' + id));
        this.pendingStarts_.delete(id);
        continue;
      }
      let pending: PendingStart = pendingValue;
      let adapter: UnifiedDownloadAdapter = adapterValue;
      this.pendingStarts_.delete(id);
      this.runningIds_.push(id);
      adapter.view.queuePosition = 0;
      if (pending.newAttempt || adapter.view.startedAtMs <= 0) {
        adapter.view.startedAtMs = this.reserveActivityId();
      }
      adapter.view.state = pending.startState;
      // 2026-08-04：一个**即将开始跑**的任务不该还挂着"重试"按钮。
      // 原来没人复位它：adapter 在失败终态里把 canRetry 置 true，重试后又没人置回 false，
      // 于是运行中的卡片一直显示可点的重试按钮，点下去只会撞 scheduleAction_ 的重入守卫。
      adapter.view.canRetry = false; adapter.view.canRecoverExternally = false;
      this.updateQueuePositions_();
      this.notify();
      // 执行所有者负责开账与收尾，listener仅投影UI。同步抛出、异步拒绝、暂停和取消
      // 都经过同一finally，页面离开或没有listener也不会丢失活动事实。
      this.executeAttempt_(id, adapter, pending);
    }
    this.updateQueuePositions_();
  }

  /**
   * 运行槽覆盖开账、实际action及终态提交。开账失败不调用producer；开账期间的取消
   * 在action之前消费，避免适配器start重置自己的cancelled字段后意外继续下载。
   */
  private async executeAttempt_(id: string, adapter: UnifiedDownloadAdapter, pending: PendingStart): Promise<void> {
    let fileLease: number = 0;
    let failure: Error | undefined = undefined;
    try {
      this.openingIds_.add(id);
      if (this.acquireFileLease_ !== undefined) {
        fileLease = this.acquireFileLease_();
        if (fileLease <= 0) throw new Error('应用安装尚未核实或游戏文件正在更新，暂不可开始文件任务');
      }
      await getTaskActivityOwner().beginTask(adapter.view);
      this.openingIds_.delete(id);
      if (this.cancelledOpenings_.has(id)) {
        adapter.view.state = UnifiedTaskState.ABORTED;
        adapter.view.errorMessage = '开始前已取消';
        throw new Error('已取消');
      }
      await pending.action();
    } catch (error) {
      failure = error as Error;
      // 适配器已经给出的ABORTED/ERROR保持原结局；仅为未收口的异常兜底ERROR。
      if (!isTerminalState(adapter.view.state)) {
        adapter.view.state = this.cancelledOpenings_.has(id) ? UnifiedTaskState.ABORTED : UnifiedTaskState.ERROR;
        if (adapter.view.errorMessage.length === 0) adapter.view.errorMessage = failure.message;
      }
      adapter.view.queuePosition = 0;
      adapter.view.canCancel = false; adapter.view.canPause = false; adapter.view.canResume = false;
      this.enableRecovery_(adapter);
      AppLogger.warn(TAG, '任务执行结束：' + id, failure, LOG_DOMAIN_DOWNLOAD);
    } finally {
      this.openingIds_.delete(id); this.cancelledOpenings_.delete(id);
      try { await getTaskActivityOwner().finishTask(adapter.view); }
      catch (error) { AppLogger.warn(TAG, '活动终态仍待保存：' + id, error, LOG_DOMAIN_DOWNLOAD); }
      if (fileLease > 0) this.releaseFileLease_?.(fileLease);
      const runningIndex = this.runningIds_.indexOf(id);
      if (runningIndex >= 0) this.runningIds_.splice(runningIndex, 1);
      this.notify(); this.drainQueue_();
      // action的真实业务结果只在执行资源与记录义务交接完成后交给调用方。
      if (failure !== undefined) pending.reject(failure); else pending.resolve();
    }
  }

  private updateQueuePositions_(): void {
    for (let i = 0; i < this.waitingIds_.length; i++) {
      let a = this.adapters_.get(this.waitingIds_[i]);
      if (a) a.view.queuePosition = i + 1;
    }
  }

  /** 主动把已 finalize 的任务从清单移除（用户点"清理"） */
  remove(id: string): void {
    if (this.replacementHeld_) return;
    if (this.cancellations_.has(id) || this.admissions_.has(id) || this.runningIds_.indexOf(id) >= 0) return;
    let a = this.adapters_.get(id);
    if (!a) return;
    if (!isTerminalState(a.view.state)) {
      AppLogger.warn(TAG, `remove rejected: id=${id} not in terminal state`, null, LOG_DOMAIN_DOWNLOAD);
      return;
    }
    if (!this.tryPurgeNativeOwner_(id, a)) return;
    this.removeInternal_(id);
    this.notify();
  }

  /** 一键清理所有终态任务；逐项确认 native owner 已 purge 后再 dispose adapter。 */
  purgeFinished(): number {
    if (this.replacementHeld_) return 0;
    let removed = 0;
    let terminalIds: string[] = [];
    for (let id of this.orderedIds_) {
      let a = this.adapters_.get(id);
      // 可恢复的安装需用户单独明确放弃。批量清理仅移除无需后续处理的历史。
      if (a && isTerminalState(a.view.state) && !a.view.resumableInstall) terminalIds.push(id);
    }
    for (let id of terminalIds) {
      let a = this.adapters_.get(id);
      if (!a || !isTerminalState(a.view.state) || this.cancellations_.has(id) ||
        this.admissions_.has(id) || this.runningIds_.indexOf(id) >= 0 || !this.tryPurgeNativeOwner_(id, a)) continue;
      this.removeInternal_(id);
      removed++;
    }
    if (removed > 0) this.notify();
    return removed;
  }

  private tryPurgeNativeOwner_(id: string, adapter: UnifiedDownloadAdapter): boolean {
    if (adapter.purgeNativeOwner === undefined) return true;
    try {
      // 直接经 adapter 调用，保留类方法的 this receiver；提取成局部函数会让依赖
      // this.taskId_/installer_ 的实现失去上下文。
      if (adapter.purgeNativeOwner()) return true;
      AppLogger.warn(TAG, `native purge rejected; retaining adapter id=${id}`, null, LOG_DOMAIN_DOWNLOAD);
    } catch (e) {
      AppLogger.warn(TAG, `native purge threw; retaining adapter id=${id}`, e as Object, LOG_DOMAIN_DOWNLOAD);
    }
    return false;
  }

  private removeInternal_(id: string): void {
    // 清理整组 owner 时同步注销它的成员，避免留下无法操作、持有旧适配器的卡片。
    this.clearAttachedTasks(id);
    this.attachedOwners_.delete(id);
    let waitingIndex = this.waitingIds_.indexOf(id);
    if (waitingIndex >= 0) this.waitingIds_.splice(waitingIndex, 1);
    let pending = this.pendingStarts_.get(id);
    if (pending) pending.reject(new Error('任务已清理: ' + id));
    this.pendingStarts_.delete(id);
    let runningIndex = this.runningIds_.indexOf(id);
    if (runningIndex >= 0) this.runningIds_.splice(runningIndex, 1);

    let a = this.adapters_.get(id);
    if (a) {
      try { a.dispose(); } catch (e) {
        AppLogger.warn(TAG, `adapter dispose threw: id=${id}`, e as Object, LOG_DOMAIN_DOWNLOAD);
      }
    }
    this.adapters_.delete(id);
    let idx = this.orderedIds_.indexOf(id);
    if (idx >= 0) this.orderedIds_.splice(idx, 1);
    this.updateQueuePositions_();
    this.drainQueue_();
  }

  // ============================================================
  //  查询
  // ============================================================

  /** 拿全部 view 快照（按 enqueue 顺序）。返回新数组，调用方可放心 ForEach */
  listAll(): UnifiedTaskView[] {
    let arr: UnifiedTaskView[] = [];
    for (let id of this.orderedIds_) {
      let a = this.adapters_.get(id);
      if (a) arr.push(a.view);
    }
    return arr;
  }

  /** 按分类筛 */
  listByCategory(category: TaskCategory): UnifiedTaskView[] {
    let arr: UnifiedTaskView[] = [];
    for (let id of this.orderedIds_) {
      let a = this.adapters_.get(id);
      if (a && a.view.category === category) arr.push(a.view);
    }
    return arr;
  }

  /** 单个 view 查询（用于 detail 子视图） */
  get(id: string): UnifiedTaskView | null {
    let a = this.adapters_.get(id);
    return a ? a.view : null;
  }

  /** 单个 adapter 查询（用于在 sheet 内调原始 task 的扩展操作，如 MC 任务的 retryFailedOnly） */
  getAdapter(id: string): UnifiedDownloadAdapter | null {
    let a = this.adapters_.get(id);
    return a ? a : null;
  }

  /** 活跃任务数（PREPARING/DOWNLOADING/EXTRACTING/VERIFYING/PAUSED） */
  activeCount(): number {
    let n = 0;
    for (let id of this.orderedIds_) {
      let a = this.adapters_.get(id);
      if (a && !a.view.restored && isInProgressState(a.view.state)) n++;
    }
    return n;
  }

  /** 等待任务数（FIFO 队列中尚未获得并发槽位的任务） */
  waitingCount(): number {
    let n = 0;
    for (let id of this.orderedIds_) {
      let a = this.adapters_.get(id);
      if (a && a.view.state === UnifiedTaskState.WAITING) n++;
    }
    return n;
  }

  /** 终态任务数（DONE/ERROR/ABORTED） */
  finishedCount(): number {
    let n = 0;
    for (let id of this.orderedIds_) {
      let a = this.adapters_.get(id);
      if (a && isTerminalState(a.view.state)) n++;
    }
    return n;
  }

  totalCount(): number {
    return this.orderedIds_.length;
  }

  /** FAB 用：聚合进度（活跃任务的字节加权平均） */
  aggregateProgress(): number {
    return aggregateProgress(this.listAll());
  }

  /** FAB 用：是否应当显示 */
  shouldShowFab(): boolean {
    if (this.totalCount() === 0) return false;
    // 至少有一个非终态 / 或刚进入终态的任务（终态保留几秒让用户看到结果）
    for (let id of this.orderedIds_) {
      let a = this.adapters_.get(id);
      if (a) return true;
    }
    return false;
  }

  // ============================================================
  //  Listener
  // ============================================================

  addListener(l: RegistryListener): void {
    this.listeners_.push(l);
  }

  removeListener(l: RegistryListener): void {
    let idx = this.listeners_.indexOf(l);
    if (idx >= 0) this.listeners_.splice(idx, 1);
  }

  // ============================================================
  //  通知节流（v6.5.1 2026-05-22 性能修复）
  // ============================================================
  //
  //  原始问题：libcurl 进度回调 5~30 Hz，每 tick 同步触发 listener →
  //  Index 整页 build()、Sheet 整页 build()，主线程过载导致界面卡死/闪退。
  //
  //  策略：
  //   - notifyChange()         → 节流（默认 120ms 一次）。给 progress tick 用。
  //   - notifyChangeImmediate() → 立刻同步触发。给 add/remove/state-transition 用。
  //
  //  细粒度字段（progress / bytesDone / speed）由 @Observed UnifiedTaskView +
  //  @ObjectLink TaskCard 处理，**不**经过 listener 通道。listener 只负责
  //  数组级变化（增删）和粗粒度刷新（FAB / stats bar）。

  /** 节流间隔，毫秒。120ms ≈ 8Hz，远超人眼感知阈值且能彻底避免渲染洪水 */
  private static readonly NOTIFY_THROTTLE_MS = 120;
  /** 待派发的节流 timer id；0 = 当前没有 pending */
  private notifyTimer_: number = 0;

  /**
   * 节流版 notify：高频回调（progress tick）应当用这个。同一 throttle 窗口
   * 内的多次调用合并为一次 listener 触发。
   *
   * adapter 调用方：所有 adapter 在 progress / 阶段变化回调里调本方法。
   */
  notifyChange(progressOnly: boolean = false): void {
    // 同一节流窗口只要混入结构变更，就必须做完整刷新，不能让迟到的进度把它降级。
    this.progressOnly_ = this.progressOnly_ && progressOnly;
    if (this.notifyTimer_ !== 0) return;  // 已有 pending notify
    this.notifyTimer_ = setTimeout(() => {
      this.notifyTimer_ = 0;
      const only = this.progressOnly_;
      this.progressOnly_ = true;
      this.fireListeners_(only);
    }, DownloadTaskRegistry.NOTIFY_THROTTLE_MS);
  }

  /**
   * 立刻派发：用于 add/remove/state-transition 等"必须立刻可见"的事件。
   * 会把 pending 的节流 notify 一并合并掉。
   */
  notifyChangeImmediate(): void {
    if (this.notifyTimer_ !== 0) {
      clearTimeout(this.notifyTimer_);
      this.notifyTimer_ = 0;
    }
    this.progressOnly_ = true;
    this.fireListeners_(false);
  }

  private fireListeners_(progressOnly: boolean): void {
    for (let l of this.listeners_) {
      try { l(progressOnly); } catch (e) {
        let err = e as Error;
        AppLogger.error(TAG, 'listener threw', err, LOG_DOMAIN_DOWNLOAD);
      }
    }
  }

  /** 内部使用：immediate 触发（保留旧名兼容 enqueue/cancel/remove 等已有调用） */
  private notify(): void {
    this.notifyChangeImmediate();
  }
}

/** 便捷访问器 */
export function getDownloadTaskRegistry(): DownloadTaskRegistry {
  return DownloadTaskRegistry.instance();
}
