/**
 * 通用阶段默认顺序执行。版本安装显式声明依赖，先运行就绪的分支，最后等齐各分支的真实结果。
 * 权重只在这里计算；同一分支的迟到事件、其他任务的阶段名都不能改变本次安装进度。
 */

import { AppLogger, CancelledError } from 'commons';
import { PhaseDetailModel } from './UnifiedDownloadTask';

const TAG = 'PhaseRunner';

// ============================================================
//  接口与类型
// ============================================================

/** 阶段执行上下文（DownloadTask 传入的固定参数） */
export interface PhaseContext {
  taskId: string;
  versionName: string;
  gameVersion: string;
  loaderType: string;
  mcDir: string;
  filesDir: string;
}

/** 阶段进度事件 */
export interface PhaseProgress {
  /** 由调度器在交付给版本任务时标明分支状态及未加权的阶段进度。 */
  status?: string;
  phaseProgress?: number;
  progressEstimated?: boolean;
  /** 分支独立计数，业务按最新值合并。阶段消息没有新计数时保留前一帧。 */
  verifiedBytes?: number;
  verifiedFiles?: number;
  receivedBytes?: number;
  cachedBytes?: number;
  phase: string;       // 阶段名（'client' / 'libraries' / ...）
  progress: number;    // 阶段上报阶段内比例，调度器回调为整体比例 0~1
  speedBps: number;    // 当前速度
  message: string;     // 用户可读说明
  // v6 (Phase 6.3): 可选字节级进度字段，供 UI 字节级展示与权重重算使用。
  // download 类 phase（ClientPhase/LibrariesPhase/AssetsPhase）会填，其他可不填。
  current?: number;        // 阶段内当前已完成单位（字节 / 文件数）
  total?: number;          // 阶段内单位总数
  /** 组合安装可把内层版本阶段投影到同一面板，子阶段不再单独计权。 */
  children?: PhaseDetailModel[];
  fileName?: string;       // 当前正在处理的文件名（UI "正在下载" 行）
  bytesDone?: number;      // NAPI 引擎报的累计字节
  bytesTotal?: number;     // NAPI 引擎报的总字节
  etaSeconds?: number;     // 剩余秒数；-1 未知
}

/** 单个阶段的契约 */
export interface IDownloadPhase {
  /** 阶段名（也是 DownloadPhase 枚举值，用于 PHASE_WEIGHTS_MC 字典） */
  readonly name: string;
  /** 字节级权重；runner 内部按总和归一化 */
  readonly weight: number;
  /** 跑这个阶段。onProgress 回调阶段内进度（0~1）。 */
  run(ctx: PhaseContext, onProgress: (p: PhaseProgress) => void): Promise<void>;
  /** 暂停（可选） */
  pause?(): Promise<void>;
  /** 恢复（可选） */
  resume?(): Promise<void>;
  /** 取消（可选）；cleanup=true 时同时清理磁盘残留 */
  cancel?(cleanup: boolean): Promise<void>;
}

/**
 * 组合安装的叶阶段。闭包在调度线程保留业务所有权，耗时文件工作由各阶段通过受限文件队列提交。
 * 同一执行的首错、前置依赖和取消等待全部由 PhaseRunner 处理。
 */
export class InstallPhase implements IDownloadPhase {
  readonly name: string;
  readonly weight: number;
  private action_: (report: (event: PhaseProgress) => void) => Promise<void>;
  private stop_: () => void;

  constructor(name: string, weight: number, action: (report: (event: PhaseProgress) => void) => Promise<void>,
    stop: () => void) {
    this.name = name;
    this.weight = weight;
    this.action_ = action;
    this.stop_ = stop;
  }

  async run(_ctx: PhaseContext, report: (event: PhaseProgress) => void): Promise<void> {
    await this.action_(report);
  }

  async cancel(_cleanup: boolean): Promise<void> { this.stop_(); }
}

/** Runner 状态机 */
export enum RunnerState {
  Idle = 'Idle',
  Running = 'Running',
  Paused = 'Paused',
  Done = 'Done',
  Failed = 'Failed',
  Cancelled = 'Cancelled',
}

/** 元数据是唯一共同前置。Forge 系列需要原版 JAR，其他加载器在独占沙箱内可直接准备。 */
export function versionPhaseDependencies(loader: string): Record<string, string[]> {
  const deps: Record<string, string[]> = {
    'prepare': [], 'client': ['prepare'], 'libraries': ['prepare'], 'assets': ['prepare'],
    'merge': ['client', 'libraries', 'assets'],
  };
  if (loader !== 'vanilla') {
    deps['modloader'] = loader === 'fabric' || loader === 'quilt' ? ['prepare'] : ['client'];
    deps['merge'].push('modloader');
  }
  return deps;
}

export class PhaseRunner {
  private phases_: IDownloadPhase[];
  private ctx_: PhaseContext;
  private dependencies_: Record<string, string[]> | undefined;
  private state_: RunnerState = RunnerState.Idle;
  private active_: Set<IDownloadPhase> = new Set<IDownloadPhase>();
  private cancelRequested_: boolean = false;
  private stopped_: boolean = false;
  private failure_: Error | undefined;
  private stops_: Promise<void>[] = [];
  private failedPhase_: string = '';
  private fractions_: number[] = [];
  private totalWeight_: number = 0;

  constructor(phases: IDownloadPhase[], ctx: PhaseContext, dependencies?: Record<string, string[]>) {
    this.phases_ = phases;
    this.ctx_ = ctx;
    this.dependencies_ = dependencies;
  }

  getState(): string { return this.state_; }
  getFailedPhase(): string { return this.failedPhase_; }

  /** 依赖必须指向已声明的前序节点。先完整检查再派发，错误计划不会遗留单独运行的分支。 */
  private plan_(): number[][] {
    const indices: number[][] = [];
    const known = new Map<string, number>();
    for (let i = 0; i < this.phases_.length; i++) {
      const phase = this.phases_[i];
      const deps: number[] = [];
      if (this.dependencies_ !== undefined) {
        const names = this.dependencies_[phase.name];
        if (known.has(phase.name) || names === undefined) throw new Error('下载阶段定义不完整或重复：' + phase.name);
        for (const name of names) {
          const index = known.get(name);
          if (index === undefined) throw new Error('下载阶段依赖缺失或循环：' + name);
          deps.push(index);
        }
      } else if (i > 0) deps.push(i - 1);
      indices.push(deps);
      known.set(phase.name, i);
      this.totalWeight_ += phase.weight;
      this.fractions_.push(0);
    }
    return indices;
  }

  /** 进度只包含本次执行中已完成的阶段和正在推进的分支，最终提交前不向玩家发布 100%。 */
  private publish_(index: number, sample: PhaseProgress, done: boolean, observer: (p: PhaseProgress) => void): void {
    const phase = this.phases_[index];
    if (this.stopped_ || !this.active_.has(phase) || sample.phase !== phase.name) return;
    const fraction = done ? 1 : Math.max(0, Math.min(1, Number.isFinite(sample.progress) ? sample.progress : 0));
    this.fractions_[index] = fraction;
    let weighted = 0;
    for (let i = 0; i < this.phases_.length; i++) {
      weighted += this.fractions_[i] * (this.totalWeight_ > 0 ? this.phases_[i].weight : 1);
    }
    observer({ phase: phase.name, status: done ? 'done' : 'running', phaseProgress: fraction,
      progress: Math.min(1, weighted / (this.totalWeight_ > 0 ? this.totalWeight_ : this.phases_.length)),
      speedBps: done ? 0 : sample.speedBps, message: sample.message,
      current: sample.current, total: sample.total, children: sample.children, fileName: sample.fileName, bytesDone: sample.bytesDone,
      bytesTotal: sample.bytesTotal, etaSeconds: sample.etaSeconds, progressEstimated: sample.progressEstimated,
      verifiedBytes: sample.verifiedBytes, verifiedFiles: sample.verifiedFiles,
      receivedBytes: sample.receivedBytes, cachedBytes: sample.cachedBytes });
  }

  /** 每个分支内部截获错误。先保留原始业务失败，再停其他分支，取消回调不能改写首错。 */
  private async runOne_(index: number, prerequisites: Promise<void>[], observer: (p: PhaseProgress) => void): Promise<void> {
    if (prerequisites.length > 0) await Promise.all(prerequisites);
    if (this.stopped_) return;
    const phase = this.phases_[index];
    this.active_.add(phase);
    let last: PhaseProgress = { phase: phase.name, progress: 0, speedBps: 0, message: '' };
    try {
      if (this.dependencies_ !== undefined) this.publish_(index, last, false, observer);
      if (this.stopped_) return;
      await phase.run(this.ctx_, (sample: PhaseProgress): void => {
        if (sample.phase !== phase.name || !this.active_.has(phase) || this.stopped_) return;
        last = sample;
        this.publish_(index, sample, false, observer);
      });
      // 单纯的最后一个进度回调不能证明阶段成功，必须等真实 Promise 返回。
      if (this.dependencies_ !== undefined) this.publish_(index, last, true, observer);
      this.fractions_[index] = 1;
    } catch (e) {
      if (this.failure_ === undefined) {
        this.failure_ = e === undefined || e === null ? new Error('下载阶段异常退出') : e as Error;
        this.failedPhase_ = phase.name;
        this.active_.delete(phase);
        this.stopActive_(false);
      }
    } finally { this.active_.delete(phase); }
  }

  async run(onProgress: (p: PhaseProgress) => void): Promise<void> {
    if (this.state_ !== RunnerState.Idle) throw new Error('PhaseRunner.run can only be called once (state=' + this.state_ + ')');
    this.state_ = RunnerState.Running;
    try {
      const dependencies = this.plan_();
      const jobs: Promise<void>[] = [];
      for (let i = 0; i < this.phases_.length; i++) {
        const prior = dependencies[i].map((n: number): Promise<void> => jobs[n]);
        jobs.push(this.runOne_(i, prior, onProgress));
      }
      // 不使用遇错立即返回的并行等待。各分支先收口，随后再交还版本目录与安装沙箱。
      await Promise.all(jobs);
      await Promise.all(this.stops_);
      if (this.failure_ !== undefined) throw this.failure_;
      if (this.cancelRequested_) throw new CancelledError();
      this.state_ = RunnerState.Done;
    } catch (error) {
      this.state_ = this.cancelRequested_ ? RunnerState.Cancelled : RunnerState.Failed;
      if (!this.cancelRequested_) AppLogger.error(TAG, 'phase ' + this.failedPhase_ + ' failed: ' + (error as Error).message);
      throw error as Error;
    }
  }

  async pause(): Promise<void> {
    if (this.state_ !== RunnerState.Running) return;
    for (const phase of Array.from(this.active_)) { if (phase.pause) await phase.pause(); }
    if (this.state_ === RunnerState.Running) this.state_ = RunnerState.Paused;
  }

  async resume(): Promise<void> {
    if (this.state_ !== RunnerState.Paused) return;
    for (const phase of Array.from(this.active_)) { if (phase.resume) await phase.resume(); }
    if (this.state_ === RunnerState.Paused) this.state_ = RunnerState.Running;
  }

  private stopActive_(cleanup: boolean): void {
    if (this.stopped_) return;
    this.stopped_ = true;
    for (const phase of Array.from(this.active_)) {
      if (!phase.cancel) continue;
      try {
        this.stops_.push(phase.cancel(cleanup).catch((error: Error): void => {
          AppLogger.warn(TAG, 'phase ' + phase.name + ' cancel threw: ' + error.message);
        }));
      } catch (e) { AppLogger.warn(TAG, 'phase ' + phase.name + ' cancel threw: ' + (e as Error).message); }
    }
  }

  cancel(cleanup: boolean): void {
    if (this.state_ === RunnerState.Done || this.state_ === RunnerState.Failed || this.state_ === RunnerState.Cancelled) return;
    this.cancelRequested_ = true;
    this.stopActive_(cleanup);
  }
}
