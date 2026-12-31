/**
 * 游戏宿主拥有的图形维护。所有回写都锚定同一活动、进程和启动尝试，不能捕获页面或借用下一局的身份。
 * 详细采样与故障、历史、实际交付分开。运行维护复用 Host 时钟，提交线程不触发 ArkTS。
 */
import testNapi from 'libentry.so'
import { AppLogger, ActivityLogger, LOG_DOMAIN_LAUNCH } from 'commons'
import { saveGraphicsRuntimeFailure } from 'launch'
import { GraphicsHistoryStore, GraphicsHistoryOutcome } from './GraphicsHistoryStore'
import { GraphicsRecoveryStore } from './GraphicsRecoveryStore'
import { GraphicsRecoveryTicket, GraphicsRuntimeState, GraphicsRecoveryFailure, parseGraphicsRuntimeState,
  graphicsFailureRetryable } from './GraphicsRecoveryPolicy'

const TAG: string = 'GameGraphics'

export interface GraphicsAttempt {
  activityId: number
  filesDir: string
  profile: string
  automatic: boolean
  next: string
  historyScope: string
  isolated: boolean
  ticket?: GraphicsRecoveryTicket
}

export class GameGraphicsSession {
  private readonly launch: GraphicsAttempt
  private readonly pid: number
  private readonly logger: ActivityLogger
  private started: boolean = false
  private stopping: boolean = false
  private failed: boolean = false
  private pending: Promise<void> | undefined = undefined
  private metricsAt: number = 0
  private samples: boolean | undefined = undefined
  private firstPresentAt: number = 0
  private historySent: boolean = false
  private handoffSent: boolean = false
  private progress: number = 0
  private message_: string = ''
  private readonly onFailure: (message: string) => void
  private readonly isLive: () => boolean
  private readonly onHandoff: () => void

  constructor(launch: GraphicsAttempt, live: () => boolean, failure: (message: string) => void, handoff: () => void) {
    // 不保留调用者的可变对象。票据只包含标量，不含 UI 引用或凭据。
    const ticket = launch.ticket
    this.launch = { activityId: launch.activityId, filesDir: launch.filesDir, profile: launch.profile,
      automatic: launch.automatic, next: launch.next, historyScope: launch.historyScope, isolated: launch.isolated,
      ticket: ticket === undefined ? undefined : { id: ticket.id, parentPid: ticket.parentPid,
        activityId: ticket.activityId, rootActivityId: ticket.rootActivityId, attempt: ticket.attempt,
        createdAt: ticket.createdAt, version: ticket.version, mcDir: ticket.mcDir, gameDir: ticket.gameDir,
        jdk: ticket.jdk, xmx: ticket.xmx, preferenceStamp: ticket.preferenceStamp, retryProfile: ticket.retryProfile,
        diagnosticInjected: ticket.diagnosticInjected } }
    this.pid = testNapi.desktopProcessId()
    this.logger = new ActivityLogger(launch.activityId)
    this.isLive = live
    this.onFailure = failure
    this.onHandoff = handoff
  }

  start(): void { this.started = true }
  message(): string { return this.message_ }
  private warn(detail: string, error: Error): void {
    try { this.logger.warn(TAG, detail, error, LOG_DOMAIN_LAUNCH) } catch (_) { /* 记录失败不重放任何动作。 */ }
  }

  /** 一旦本局有进展，后续缺失或较小的快照不能将它改回零。 */
  private observe(wire: string): GraphicsRuntimeState | undefined {
    const state = parseGraphicsRuntimeState(wire)
    if (state === undefined || state.pid !== this.pid || state.profile !== this.launch.profile ||
      this.pid !== testNapi.desktopProcessId()) return undefined
    this.progress = Math.max(this.progress, state.presentCount, state.failurePresentCount)
    return state
  }

  private report(status: string, stage: string, code: string, frames: number, diagnostic: boolean): void {
    const ticket = this.launch.ticket
    if (this.historySent || ticket === undefined || ticket.activityId !== this.launch.activityId ||
      !this.launch.automatic || !this.launch.historyScope || diagnostic || ticket.diagnosticInjected === true ||
      (status === 'startup-failed' && !graphicsFailureRetryable(stage, code, frames))) return
    const outcome: GraphicsHistoryOutcome = { id: ticket.id, parentPid: ticket.parentPid,
      childPid: this.pid, activityId: ticket.activityId, createdAt: Date.now(),
      scopeHash: this.launch.historyScope, profile: this.launch.profile, status: status, stage: stage,
      code: code, presentCount: frames, automatic: true, diagnosticInjected: false }
    try {
      GraphicsHistoryStore.report(this.launch.filesDir, outcome)
      this.historySent = true
      this.logger.info(TAG, 'graphics_history_outcome ' + JSON.stringify(outcome), LOG_DOMAIN_LAUNCH)
    } catch (error) { this.warn('图形历史未提交', error as Error) }
  }

  /** 只有未进入运行期的那次启动准入失败才可通过本入口，避免页面重新解释运行期错误。 */
  transferAdmission(profile: string, stage: string, code: string, diagnostic: boolean): boolean {
    return !this.started && profile === this.launch.profile && stage === 'admission' &&
      this.transfer(stage, code, diagnostic)
  }

  /** 同步准入拒绝和首次主窗闭锁共用此接缝。调用方须先保存原始原因。 */
  private transfer(stage: string, code: string, diagnostic: boolean = false): boolean {
    const ticket = this.launch.ticket
    if (this.stopping || this.handoffSent || !this.isLive() || this.pid !== testNapi.desktopProcessId() ||
      !this.launch.isolated || ticket === undefined || ticket.activityId !== this.launch.activityId ||
      ticket.attempt !== 0 || !this.launch.automatic || !graphicsFailureRetryable(stage, code, this.progress)) return false
    // 同一活动已有成功记录时不允许覆盖或触发第二次启动。学习失败不影响主动退出。
    const known = GraphicsHistoryStore.outcome(this.launch.filesDir, ticket.id)
    if (known !== undefined && (known.status === 'presented' || known.presentCount > 0 ||
      known.profile !== this.launch.profile || known.childPid !== this.pid)) return false
    this.report('startup-failed', stage, code, this.progress, diagnostic)
    if (!this.launch.next || !this.isLive() || this.stopping) return false
    const failure: GraphicsRecoveryFailure = { id: ticket.id, parentPid: ticket.parentPid, activityId: ticket.activityId,
      childPid: this.pid, createdAt: Date.now(), profile: this.launch.profile, nextProfile: this.launch.next,
      stage: stage, code: code, presentCount: this.progress, automatic: true,
      diagnosticInjected: diagnostic || ticket.diagnosticInjected === true }
    try {
      GraphicsRecoveryStore.report(this.launch.filesDir, failure)
      this.handoffSent = true
    } catch (error) {
      this.warn('图形恢复交接未完成，保留原故障', error as Error)
      return false
    }
    try {
      this.logger.warn(TAG, 'graphics_recovery_handoff ' + JSON.stringify(failure), undefined, LOG_DOMAIN_LAUNCH)
      AppLogger.flush()
    } catch (_) { /* 已写成的票据不能因日志故障二次派发。 */ }
    return true
  }

  private async persist(state: GraphicsRuntimeState): Promise<void> {
    try {
      const saved = await saveGraphicsRuntimeFailure(this.launch.filesDir, this.launch.activityId, this.pid,
        state.profile, state.failureStage, state.failureCode, state.failureSequence, this.progress)
      if (!saved) return
      this.failed = true
      if (this.stopping || !this.isLive() || this.progress ||
        !graphicsFailureRetryable('render', state.failureStage, this.progress)) return
      // 只能使用首次主窗口尚未建立且已封闭后续创建的报告。迟到的进展、另一故障、读取失败均否决。
      const finalState = this.observe(testNapi.mcGetGraphicsRuntimeFailure())
      if (finalState === undefined || this.progress || finalState.failureSequence !== state.failureSequence ||
        finalState.failureCode !== state.failureCode || finalState.failureStage !== state.failureStage ||
        finalState.provider !== state.provider || finalState.surfaceGeneration !== state.surfaceGeneration) return
      if (this.transfer('render', state.failureStage) && !this.stopping && this.isLive()) this.onHandoff()
    } catch (error) { this.warn('本局图形故障记录或核验失败', error as Error) }
  }

  private poll(): void {
    if (!this.started || this.failed || this.pending !== undefined) return
    try {
      const state = this.observe(testNapi.mcGetGraphicsRuntimeFailure())
      if (state === undefined || !state.failureSequence) return
      const text = '图形后端发生错误（' + state.failureStage + '，' + state.failureCode + '）'
      if (this.message_ !== text) {
        this.message_ = text
        try { this.onFailure(text) } catch (error) { this.warn('图形故障显示失败', error as Error) }
      }
      const task = this.persist(state)
      this.pending = task
      task.then((): void => { if (this.pending === task) this.pending = undefined })
    } catch (error) { this.warn('图形故障状态暂不可用', error as Error) }
  }

  private collect(force: boolean): void {
    if (!this.started || this.failed && !this.samples) return
    const history = !this.historySent && this.launch.ticket !== undefined && this.launch.automatic &&
      this.launch.historyScope.length > 0
    if (this.samples === false && !history) return
    const now = Date.now()
    if (!force && now >= this.metricsAt && now - this.metricsAt < 5000) return
    this.metricsAt = now
    try {
      const wire = testNapi.mcGetGraphicsRuntimeState()
      const state = this.observe(wire)
      if (state === undefined) return
      this.samples = state.samplesEnabled === true
      const frames = state.qualifiedPresentCount ?? state.presentCount
      if (frames > 0 && (!this.firstPresentAt || now < this.firstPresentAt)) this.firstPresentAt = now
      if (!state.failureSequence && !this.message_ && frames >= 300 && this.firstPresentAt > 0 &&
        now - this.firstPresentAt >= 10000) this.report('presented', '', '', frames, false)
      if (!this.samples) return
      this.logger.info(TAG, 'graphics_frame_stats ' + wire, LOG_DOMAIN_LAUNCH)
      this.logger.info(TAG, 'graphics_present pid=' + state.pid + ' selected_profile=' + state.profile +
        ' api_family=' + state.apiFamily + ' window_provider=' + state.provider +
        ' surface_generation=' + state.surfaceGeneration + ' present_count=' + state.presentCount, LOG_DOMAIN_LAUNCH)
    } catch (error) { this.warn('图形采样失败', error as Error) }
  }

  maintain(): void {
    if (!this.started || this.stopping || !this.isLive()) return
    this.poll()
    this.collect(false)
  }

  /** 退出只收尾，不生成新的重试许可。末次读取与主动退出使用相同的单次任务。 */
  close(): Promise<void> {
    if (!this.stopping) {
      this.stopping = true
      this.poll()
      this.collect(true)
    }
    return this.pending ?? Promise.resolve()
  }
}
