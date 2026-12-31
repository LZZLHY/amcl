/**
 * 下载管理是未完成整合包的唯一任务入口。面板出现时后台读取摘要，原计划只在用户实际执行时载入。
 * 扫描不能替换运行中的对象、领取下载槽或写入实例。过期面板的结果也不能把已移除任务重新带回。
 */
import { util } from '@kit.ArkTS';
import { DownloadTaskRegistry, getRelayClient, UnifiedTaskView, UnifiedTaskState, isTerminalState } from 'feature_core';
import { ModpackInstallTask, ModpackRecoveryItem, readModpackRecoveryKind, abandonModpackRecovery,
  LocalModScanControl, scanModpackRecovery, createModpackFileResolver, CurseForgeFileSourceMode,
  resolveCurseForgeFileSourcePreference } from 'mods';
import { ResourceOperation } from '../launcherskill/ResourceOperation';

type Data = Record<string, Object>;
type Confirm = (message: string) => Promise<boolean>;

export class ModpackQueue {
  private registry_: DownloadTaskRegistry;
  private scan_: LocalModScanControl | undefined = undefined;
  private files_: string = '';
  private visible_: boolean = false;
  private loading_: boolean = false;
  private failed_: boolean = false;
  private removing_: Set<string> = new Set<string>();
  private items_: ModpackRecoveryItem[] = [];
  private generation_: number = 0;

  constructor(registry: DownloadTaskRegistry) { this.registry_ = registry; }

  close(): void {
    this.visible_ = false;
    this.generation_++;
    this.scan_?.cancel();
    this.scan_ = undefined;
    this.items_ = [];
  }

  async open(files: string, source: string, cache: boolean): Promise<void> {
    this.close();
    this.files_ = files;
    this.visible_ = true;
    const scan = new LocalModScanControl();
    this.scan_ = scan;
    this.loading_ = true;
    this.failed_ = false;
    try {
      const items = await scanModpackRecovery(files, scan);
      if (this.scan_ !== scan || scan.isCancelled()) return;
      const tasks: ModpackInstallTask[] = [];
      const mode = resolveCurseForgeFileSourcePreference(source, getRelayClient().isEnabled());
      const official = mode === CurseForgeFileSourceMode.OFFICIAL_ONLY;
      for (const item of items) {
        if (this.registry_.getAdapter('modpack:' + item.id) !== null) continue;
        const task = new ModpackInstallTask({ sessionId: item.id, title: item.versionName || item.requestedName || item.title,
          mcDir: item.mcDir, filesDir: files, versionName: item.requestedName || item.versionName || undefined,
          existingVersions: [], requireConfirmation: true,
          officialFilesOnly: official, resolveCfFile: createModpackFileResolver(cache, official, mode === CurseForgeFileSourceMode.OFFICIAL_FIRST) });
        const v = task.view;
        v.restored = true;
        v.resumableInstall = true;
        v.missingCount = item.missingCount;
        v.state = item.repair ? UnifiedTaskState.DONE : UnifiedTaskState.PAUSED;
        v.canRetry = item.repair === true;
        v.canResume = !item.repair;
        // 冷恢复没有在途写入可取消，移除时直接走单项放弃确认，不能先伪造一次取消活动。
        v.canCancel = false;
        v.currentLabel = item.repair ? '已安装，' + item.missingCount + ' 项待补齐' : '上次安装未完成，可继续下载';
        v.subtitle = '整合包 · ' + (item.repair ? '待补齐' : '已保留安装进度');
        v.progress = item.repair ? 100 : 0;
        tasks.push(task);
      }
      this.items_ = items;
      this.registry_.restoreInactive(tasks);
    } catch (error) {
      if (this.scan_ === scan && !scan.isCancelled()) { this.failed_ = true; throw error as Error; }
    } finally {
      if (this.scan_ === scan) { this.scan_ = undefined; this.loading_ = false; }
    }
  }

  /** 删除按钮和具名放弃操作共用确认及身份检查。确认期间任务重启、页面关闭都拒绝旧操作。 */
  async dismiss(view: UnifiedTaskView, confirm: Confirm): Promise<string> {
    const task = this.registry_.getAdapter(view.id);
    if (!(task instanceof ModpackInstallTask) || task.view !== view || !this.visible_ || !view.resumableInstall ||
        this.removing_.has(view.id) || this.registry_.isCancelling(view.id)) return 'failed';
    const id = view.id.slice('modpack:'.length);
    const generation = this.generation_, activity = view.startedAtMs, state = view.state;
    if (!task.matchesRecovery(this.files_, id) || (!isTerminalState(state) && state !== UnifiedTaskState.PAUSED)) return 'failed';
    const valid = (): boolean => this.visible_ && generation === this.generation_ && this.registry_.getAdapter(view.id) === task &&
      view.startedAtMs === activity && view.state === state && !this.registry_.isCancelling(view.id);
    this.removing_.add(view.id);
    try {
      const kind = await readModpackRecoveryKind(this.files_, id);
      if (!valid()) return 'failed';
      const label = kind === 'repair' ? '不再补齐「' + view.title + '」？已安装的实例、配置和存档会保留。'
        : '放弃「' + view.title + '」的安装并移除暂存文件？原始归档会保留。';
      if (!await confirm(label)) return 'cancelled';
      if (!valid()) return 'failed';
      const cleaned = await abandonModpackRecovery(this.files_, id, kind, valid);
      if (this.registry_.getAdapter(view.id) === task) this.registry_.remove(view.id);
      this.items_ = this.items_.filter((item: ModpackRecoveryItem): boolean => item.id !== id);
      return cleaned ? 'ready' : 'cleanupPending';
    } finally { this.removing_.delete(view.id); }
  }

  /** 保留已有具名调用的兼容性。用户与调用者都使用下载管理里的同一个任务和同一份回执。 */
  async operation(method: string, id: string, confirm: Confirm): Promise<Data> {
    if (!this.visible_) return { 'state': 'unavailable', 'reason': 'queueUnavailable' };
    if (this.loading_) return method === 'listModpackRecovery' ? { 'state': 'initializing' } :
      { 'state': 'needsUser', 'reason': 'recoveryScanPending' };
    if (this.failed_) return { 'state': 'failed', 'reason': 'recoveryScanFailed' };
    if (method === 'listModpackRecovery') {
      const rows: Data[] = [];
      for (const item of this.items_) {
        const view = this.registry_.get('modpack:' + item.id);
        if (view?.resumableInstall) rows.push({ 'id': item.id, 'instance': item.versionName, 'title': item.title, 'missing': view.missingCount });
      }
      return { 'state': 'ready', 'records': rows };
    }
    const task = this.registry_.getAdapter('modpack:' + id);
    if (!(task instanceof ModpackInstallTask) || !task.matchesRecovery(this.files_, id) || !task.view.resumableInstall ||
        !this.items_.some((item: ModpackRecoveryItem): boolean => item.id === id)) return { 'state': 'failed', 'reason': 'recoveryChanged' };
    if (method === 'dismissModpackRecovery') {
      const state = await this.dismiss(task.view, confirm);
      // 放弃已提交与暂存目录已清完是两个事实，调用方不能从 ready 推测文件已删除。
      return { 'state': state === 'cleanupPending' ? 'ready' : state, 'id': id, 'cleanupPending': state === 'cleanupPending' };
    }
    // 入队会同步改变状态。提交前保存原状态，提交后重新从注册中心读取，不能用旧快照判断是否受理。
    const previous = task.view.state;
    if (!task.view.restored || this.removing_.has(task.view.id) || this.registry_.isCancelling(task.view.id) ||
        task.view.startedAtMs > 0 || (previous !== UnifiedTaskState.PAUSED && previous !== UnifiedTaskState.DONE)) {
      return { 'state': 'needsUser', 'reason': 'existingTaskRequiresReview', 'taskId': task.view.id };
    }
    const ref = util.generateRandomUUID();
    ResourceOperation.claim(this.files_, ref);
    const job = task.view.canResume ? this.registry_.resume(task.view.id) : this.registry_.retry(task.view.id);
    const current = this.registry_.get(task.view.id);
    const admitted = current === task.view && this.registry_.getAdapter(task.view.id) === task &&
      (current.state === UnifiedTaskState.WAITING || current.startedAtMs > 0);
    // 未获准入的原卡保持暂停。不能让失败请求的监听器在用户稍后重试时认领真实活动。
    if (admitted) ResourceOperation.watch(this.files_, ref, task, job);
    else job.catch((): void => { /* 该请求只返回未核实，不追踪下一次用户操作。 */ });
    return { 'state': admitted ? 'accepted' : 'unknown', 'reason': admitted ? 'originalTaskAdmitted' : 'admissionUnconfirmed',
      'taskId': task.view.id, 'activityId': task.view.startedAtMs, 'operationRef': ref };
  }
}
