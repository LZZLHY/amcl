/**
 * 整合包任务的展示状态。事件只更新自己的行，基础游戏的子阶段不二次计权。
 * 队列、详情和活动记录共同读取父视图，未交付的暂存字节绝不充当成功文件。
 */
import { PhaseDetailModel, PhaseProgress, UnifiedTaskState, UnifiedTaskView } from 'feature_core';
import { formatBytes } from 'commons';

export interface ModpackProgress {
  phase: string;
  message: string;
  current: number;
  total: number;
  bytesDone: number;
  bytesTotal: number;
  speedBps: number;
  etaSeconds: number;
  innerProgress: number;
  received?: number;
  cached?: number;
  sample?: PhaseProgress;
  plan?: string[];
  reusedBase?: boolean;
  failed?: boolean;
  skipped?: boolean;
  /** 提交前按实际路径去重的本次交付量，不是本轮暂存文件传输量。 */
  contentFiles?: number;
  contentBytes?: number;
}

/** 分组是界面元数据，阶段依赖由安装器显式声明，不根据行顺序推断完成状态。 */
function stage(phase: string): PhaseDetailModel {
  const labels: Record<string, string> = {
    'pack': '获取整合包归档', 'extracting': '校验、解压与识别', 'manifest': '读取安装清单',
    'resolving': '解析 CurseForge 文件', 'choice': '选择安装内容', 'planning': '统计安装文件', 'base': '准备基础游戏',
    'icon': '准备整合包图标', 'files': '下载整合包内容', 'activate': '校验并安装内容', 'overrides': '应用覆盖配置',
    'commit': '保存实例信息'
  };
  const row = new PhaseDetailModel(phase, labels[phase] ?? phase);
  row.group = phase === 'base' ? '基础游戏' : phase === 'files' || phase === 'activate' ? '整合包内容'
    : phase === 'overrides' || phase === 'commit' ? '安装与交付' : '整合包准备';
  row.unit = phase === 'pack' ? 'bytes' : ['resolving', 'activate', 'files', 'overrides'].includes(phase) ? 'files' : '';
  return row;
}

export class ModpackStages {
  private rows_: Map<string, PhaseDetailModel> = new Map<string, PhaseDetailModel>();
  private children_: PhaseDetailModel[] = [];
  private view_: UnifiedTaskView;
  private started_: number = 0;
  private preparing_: PhaseDetailModel | undefined = undefined;
  private planned_: boolean = false;
  private transferChangedAt_: number = 0;
  /** 同一次暂停后重建执行计划时，保留已完成基础游戏的归集值；新尝试不继承旧活动流量。 */
  private priorBase_: PhaseDetailModel | undefined = undefined;

  constructor(view: UnifiedTaskView) {
    this.view_ = view;
    view.phaseWeighted = true;
  }

  /** 只在内容或子流程构成改变时重建列表。子项保持游戏任务原对象，不复制几千个文件。 */
  private publishRows_(): void {
    const rows: PhaseDetailModel[] = [];
    this.rows_.forEach((item: PhaseDetailModel): void => {
      if (item.phase === 'base' && this.children_.length > 0) {
        for (const child of this.children_) {
          child.group = '基础游戏';
          rows.push(child);
        }
      } else rows.push(item);
    });
    this.view_.stages = rows;
  }

  begin(resume: boolean): void {
    const v = this.view_;
    const previousBase = this.rows_.get('base');
    // 基础游戏可能已经提交，外层的完成通知却被暂停截断。只有下一份安装计划证明可复用时才取回计数。
    this.priorBase_ = resume ? (previousBase ?? this.priorBase_) : undefined;
    if (!resume) {
      this.rows_.clear();
      this.children_ = [];
      this.preparing_ = undefined;
      this.started_ = Date.now();
      v.progress = 0;
      v.missingCount = 0;
    } else {
      // 暂停恢复保留准备和用户选择结果，运行分支必须按本次实际计划重建。
      this.rows_.forEach((row: PhaseDetailModel, key: string): void => {
        if (row.group !== '整合包准备' || row.status !== 'done') this.rows_.delete(key);
      });
      this.children_ = [];
      this.preparing_ = undefined;
    }
    this.planned_ = false;
    this.transferChangedAt_ = 0;
    v.progressPending = true;
    v.stageGeneration++;
    v.currentLabel = '正在准备整合包';
    v.bytesDone = v.bytesTotal = v.filesDone = v.filesTotal = 0;
    v.verifiedBytes = v.verifiedFiles = v.receivedBytes = v.cachedBytes = 0;
    v.processedBytes = v.plannedBytes = v.speedBps = 0;
    v.durationMs = this.started_ > 0 ? Math.max(0, Date.now() - this.started_) : 0;
    v.etaSeconds = -1;
    this.publishRows_();
  }

  private finishPreparation_(): void {
    if (this.preparing_) {
      this.preparing_.status = 'done';
      this.preparing_.fraction = 1;
      this.preparing_.speedBps = 0;
      this.preparing_ = undefined;
    }
  }

  waiting(message: string): void {
    this.finishPreparation_();
    const choice = stage('choice');
    choice.status = 'waiting';
    choice.message = message;
    this.preparing_ = choice;
    this.rows_.set('choice', choice);
    this.publishRows_();
    this.view_.currentLabel = message;
    this.view_.speedBps = 0;
    this.view_.etaSeconds = -1;
  }

  confirmed(): void { this.finishPreparation_(); }

  update(p: ModpackProgress): void {
    const v = this.view_;
    if (p.plan) {
      this.finishPreparation_();
      this.transferChangedAt_ = 0;
      v.progressPending = false;
      if (p.reusedBase) {
        const base = this.priorBase_ ?? stage('base');
        base.label = '沿用已安装的基础游戏';
        base.status = 'reused';
        this.rows_.set('base', base);
      }
      for (const name of p.plan) this.rows_.set(name, stage(name));
      this.planned_ = true;
      this.publishRows_();
      return;
    }
    if (p.phase === 'done') return;
    if (p.phase === 'commit' && !p.failed) {
      // 提交收据和清理仍是会失败的工作，最后 1% 只在实例真正可见时发布。
      v.progress = 99;
      const commit = this.rows_.get('commit');
      if (commit) {
        commit.status = 'running';
        commit.message = p.message;
        commit.verifiedFiles = p.contentFiles ?? 0;
        commit.verifiedBytes = p.contentBytes ?? 0;
      }
      this.aggregate_();
      return;
    }
    let row = this.rows_.get(p.phase);
    if (!row) {
      row = stage(p.phase);
      this.rows_.set(p.phase, row);
      this.publishRows_();
    }
    if (p.failed) {
      row.status = 'error';
      if (p.phase === 'base' && this.children_.length > 0 &&
        !this.children_.some((child: PhaseDetailModel): boolean => child.status === 'error')) {
        this.children_ = [];
        this.publishRows_();
      }
      row.speedBps = 0;
      row.message = p.message;
      return;
    }
    const s = p.sample;
    if (!s && this.preparing_ !== row) {
      this.finishPreparation_();
      this.preparing_ = row;
    }
    if (s?.children && this.children_ !== s.children) {
      this.children_ = s.children;
      this.publishRows_();
    }
    row.status = p.skipped ? 'skipped' : (s?.status ?? 'running');
    if (p.message) row.message = p.message;
    if (row.phase === 'files' || row.phase === 'pack') this.transferHint_(row, p);
    row.current = p.current;
    row.total = p.total;
    row.bytesDone = Math.max(0, p.bytesDone);
    row.bytesTotal = Math.max(0, p.bytesTotal);
    row.fraction = Math.max(0, Math.min(1, p.innerProgress));
    row.speedBps = row.status === 'running' ? p.speedBps : 0;
    row.etaSeconds = row.status === 'running' ? p.etaSeconds : -1;
    if (p.received !== undefined) row.receivedBytes = p.received;
    if (p.cached !== undefined) row.cachedBytes = p.cached;
    if (p.phase === 'pack' && row.bytesTotal > 0) {
      row.current = row.bytesDone;
      row.total = row.bytesTotal;
    }
    if (s) {
      row.verifiedBytes = s.verifiedBytes ?? row.verifiedBytes;
      row.verifiedFiles = s.verifiedFiles ?? row.verifiedFiles;
      row.receivedBytes = s.receivedBytes ?? row.receivedBytes;
      row.cachedBytes = s.cachedBytes ?? row.cachedBytes;
    }
    if (s) v.progress = Math.max(v.progress, Math.min(98, Math.floor(98 * s.progress)));
    this.aggregate_();
  }

  /** 消费现有进度心跳，无需另起轮询。只显示确定的剩余量，最后几项停滞时给出可识别的文件名。 */
  private transferHint_(row: PhaseDetailModel, p: ModpackProgress): void {
    const now = Date.now();
    const archive = row.phase === 'pack';
    if (!this.transferChangedAt_ || now < this.transferChangedAt_ || p.bytesDone !== row.bytesDone ||
        p.bytesTotal !== row.bytesTotal || (!archive && (p.current !== row.current || p.total !== row.total))) {
      this.transferChangedAt_ = now;
    }
    row.currentFile = '';
    row.idleSeconds = 0;
    if (row.status !== 'running') return;
    if (archive && p.bytesTotal <= 0 && p.bytesDone <= 0) return;
    const left = archive ? 1 : p.total - p.current;
    if (left <= 0 || left > 3) return;
    const name = p.sample?.fileName ?? '';
    // 只接受 Native 的基本名。路径、地址、控制符和查询串不能出现在状态提示或任务回包。
    if (!/[\\/?:\x00-\x1f\x7f]/.test(name) && name !== '.' && name !== '..') row.currentFile = name.slice(0, 120);
    row.idleSeconds = Math.floor((now - this.transferChangedAt_) / 1000);
    const parts: string[] = [];
    if (row.idleSeconds >= 5) parts.push('已等待 ' + row.idleSeconds + ' 秒');
    parts.push(archive ? '正在获取整合包' : '剩余 ' + left + ' 个文件');
    if (p.bytesTotal > p.bytesDone && p.bytesDone >= 0) parts.push('还需 ' + formatBytes(p.bytesTotal - p.bytesDone));
    if (row.currentFile) parts.push(row.currentFile);
    row.message = parts.join(' · ');
  }

  /** 基础游戏、私有内容传输与正式交付分别累计。归档和复制不重复计入成品。 */
  private aggregate_(): void {
    const v = this.view_;
    const labels: string[] = [];
    let running = 0;
    let transferring = false;
    let publishing = false;
    let eta = -1;
    v.speedBps = 0;
    v.durationMs = this.started_ > 0 ? Math.max(0, Date.now() - this.started_) : 0;
    this.rows_.forEach((row: PhaseDetailModel): void => {
      if (row.status !== 'running') return;
      running++;
      v.speedBps += Math.max(0, row.speedBps);
      eta = row.etaSeconds;
      if (row.phase === 'files' || row.phase === 'base' || row.phase === 'pack') transferring = true;
      if (row.phase === 'overrides' || row.phase === 'extracting' || row.phase === 'activate') publishing = true;
      const label = row.message || row.label;
      if (row.phase === 'files' && row.total > row.current && row.total - row.current <= 3) labels.unshift(label);
      else labels.push(label);
    });
    v.currentLabel = labels.join(' · ') || '正在确认安装结果';
    v.state = transferring ? UnifiedTaskState.DOWNLOADING : publishing ? UnifiedTaskState.EXTRACTING : UnifiedTaskState.PREPARING;
    v.etaSeconds = running === 1 && !this.planned_ && v.speedBps > 0 ? eta : -1;
    const base = this.rows_.get('base');
    const files = this.rows_.get('files');
    const archive = this.rows_.get('pack');
    const delivered = this.rows_.get('activate');
    const overrides = this.rows_.get('overrides');
    // 应用覆盖时上报的是去重后的最终内容总量，因此替代激活结果。只读进度没有这个权力。
    const commit = this.rows_.get('commit');
    const content = commit?.status === 'running' ? commit :
      (overrides && (overrides.status === 'done' || overrides.verifiedFiles > 0) ? overrides : delivered);
    v.verifiedBytes = (base?.verifiedBytes ?? 0) + (content?.verifiedBytes ?? 0);
    v.verifiedFiles = (base?.verifiedFiles ?? 0) + (content?.verifiedFiles ?? 0);
    v.receivedBytes = (archive?.receivedBytes ?? 0) + (base?.receivedBytes ?? 0) + (files?.receivedBytes ?? 0);
    v.cachedBytes = (archive?.cachedBytes ?? 0) + (base?.cachedBytes ?? 0) + (files?.cachedBytes ?? 0);
    if (!this.planned_) {
      v.processedBytes = archive?.bytesDone ?? 0;
      v.plannedBytes = archive?.bytesTotal ?? 0;
    } else {
      v.processedBytes = Math.max(base?.verifiedBytes ?? 0, base?.bytesDone ?? 0)
        + Math.max(content?.verifiedBytes ?? 0, files?.bytesDone ?? 0);
      v.plannedBytes = Math.max(base?.verifiedBytes ?? 0, base?.bytesTotal ?? 0)
        + Math.max(content?.verifiedBytes ?? 0, files?.bytesTotal ?? 0);
    }
    v.bytesDone = v.processedBytes;
    v.bytesTotal = v.plannedBytes;
    v.filesDone = v.verifiedFiles;
    v.filesTotal = Math.max(v.filesDone, (base?.total ?? 0) + (delivered?.total || files?.total || 0));
  }

  finish(state: string, missing: number = 0): void {
    const v = this.view_;
    const done = state === UnifiedTaskState.DONE;
    let failed = this.view_.stages.some((row: PhaseDetailModel): boolean => row.status === 'error');
    for (const row of v.stages) {
      if (row.status !== 'running' && row.status !== 'waiting') continue;
      row.status = done ? 'done' : state === UnifiedTaskState.PAUSED ? 'paused'
        : state === UnifiedTaskState.ERROR && !failed ? 'error' : 'stopped';
      failed = failed || row.status === 'error';
      row.speedBps = 0;
      row.currentFile = '';
      row.idleSeconds = 0;
    }
    v.durationMs = this.started_ > 0 ? Math.max(0, Date.now() - this.started_) : 0;
    v.speedBps = 0;
    v.etaSeconds = -1;
    if (!done && state !== UnifiedTaskState.PAUSED) v.progressPending = false;
    if (done) {
      v.progressPending = false;
      v.progress = 100;
      v.missingCount = missing;
      if (missing > 0) {
        const incomplete = this.rows_.get('activate') ?? this.rows_.get('commit');
        if (incomplete) incomplete.status = 'partial';
      }
      v.progressEstimated = false;
      v.bytesDone = v.bytesTotal = v.processedBytes = v.plannedBytes = v.verifiedBytes;
      v.filesDone = v.filesTotal = v.verifiedFiles;
    }
  }
}
