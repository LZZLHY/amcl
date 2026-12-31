import { common } from '@kit.AbilityKit'
import { AppLogger, LOG_DOMAIN_LAUNCH } from 'commons'
import testNapi from 'libentry.so'
import { GameRunAdmission } from './GameRunAdmission'
import { GraphicsHistoryStore } from './GraphicsHistoryStore'
import { GraphicsRecoveryStore } from './GraphicsRecoveryStore'
import { GraphicsRecoveryTicket, GraphicsRecoveryDispatch, graphicsRecoveryPermitted } from './GraphicsRecoveryPolicy'

/** 只持有本次用户授权与游戏尝试的身份。首页可重建，旧页面无权跨过新的受理或继续启动。 */
class PendingGraphicsRecovery {
  id: string
  admission: string
  polling: Promise<void> | undefined = undefined
  ticketSnapshot: string = ''
  failureSnapshot: string = ''
  outcomeSnapshot: string = ''

  constructor(id: string, admission: string) {
    this.id = id
    this.admission = admission
  }
}

export interface GraphicsRecoveryFrontend {
  current: () => boolean
  launchStamp: (ticket: GraphicsRecoveryTicket) => string
  rejected: () => void
  dispatch: (ticket: GraphicsRecoveryTicket, retry: GraphicsRecoveryDispatch, admission: string) => Promise<void>
}

export class GraphicsRecoveryOwner {
  private pending: PendingGraphicsRecovery | undefined = undefined

  replace(id: string, admission: string): void {
    this.pending = id ? new PendingGraphicsRecovery(id, admission) : undefined
  }

  /** 多个唤醒只等待同一调用。旧任务退出后，如有效前端已变更，由新前端重做全部核验。 */
  async wake(context: common.UIAbilityContext, view: GraphicsRecoveryFrontend): Promise<void> {
    const attempt = this.pending
    if (attempt === undefined || !view.current()) return
    const job = attempt.polling
    if (job !== undefined) {
      await job
      if (this.pending !== attempt || !view.current() || attempt.polling !== undefined) return
    }
    if (!GameRunAdmission.isAllowed()) return
    const checking = Promise.resolve().then((): Promise<void> => this.inspect(context, attempt, view))
    attempt.polling = checking
    try { await checking }
    finally { if (attempt.polling === checking) attempt.polling = undefined }
  }

  private async inspect(context: common.UIAbilityContext, attempt: PendingGraphicsRecovery,
    view: GraphicsRecoveryFrontend): Promise<void> {
    if (this.pending !== attempt || !view.current()) return
    const id = attempt.id
    const dir = context.filesDir
    const original = GraphicsRecoveryStore.ticket(dir, id)
    const initialFailure = GraphicsRecoveryStore.failure(dir, id)
    const initialOutcome = GraphicsHistoryStore.outcome(dir, id)
    if (original === undefined || (initialFailure === undefined && initialOutcome === undefined)) return
    // 一次请求在多次唤醒期间也不能换票。已确认的矛盾是该请求的终局，不能靠再发通知洗掉。
    const beforeTicket = JSON.stringify(original)
    const beforeFailure = initialFailure === undefined ? '' : JSON.stringify(initialFailure)
    const beforeOutcome = initialOutcome === undefined ? '' : JSON.stringify(initialOutcome)
    if (attempt.ticketSnapshot && attempt.ticketSnapshot !== beforeTicket ||
        attempt.failureSnapshot && attempt.failureSnapshot !== beforeFailure ||
        attempt.outcomeSnapshot && attempt.outcomeSnapshot !== beforeOutcome) {
      this.pending = undefined
      return
    }
    attempt.ticketSnapshot = beforeTicket
    attempt.failureSnapshot = beforeFailure
    attempt.outcomeSnapshot = beforeOutcome
    const child = initialFailure?.childPid ?? initialOutcome?.childPid ?? 0
    const parent = testNapi.desktopProcessId()
    if (child <= 0 || child === parent || original.parentPid !== parent) return
    // 仍使用原用户请求的审批身份，等待期间不得重新捕获。次数上界也覆盖墙钟倒退。
    let idle = false
    for (let tries = 0; tries <= 50; tries++) {
      if (this.pending !== attempt || !view.current()) return
      GameRunAdmission.assertToken(context, attempt.admission)
      if (testNapi.desktopGameProcessState(dir, 0) === 0 && testNapi.desktopProcessAlive(child) === 0) {
        idle = true
        break
      }
      if (tries < 50) await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 100) })
    }
    if (!idle || this.pending !== attempt || !view.current()) return
    GameRunAdmission.assertToken(context, attempt.admission)
    // 旧进程仍可能在等待期间完成写入。重新读取已终结的三份记录，不混用旧读取和最新 PID。
    const ticket = GraphicsRecoveryStore.ticket(dir, id)
    const failure = GraphicsRecoveryStore.failure(dir, id)
    const outcome = GraphicsHistoryStore.outcome(dir, id)
    if (ticket === undefined || JSON.stringify(ticket) !== JSON.stringify(original) ||
      (initialFailure !== undefined && JSON.stringify(failure) !== JSON.stringify(initialFailure)) ||
      (initialOutcome !== undefined && JSON.stringify(outcome) !== JSON.stringify(initialOutcome))) {
      this.pending = undefined
      return
    }
    if ((failure !== undefined && (failure.childPid !== child || failure.activityId !== ticket.activityId ||
        failure.id !== id || failure.parentPid !== parent)) ||
      (outcome !== undefined && (outcome.childPid !== child || outcome.activityId !== ticket.activityId ||
        outcome.id !== id || outcome.parentPid !== parent))) return
    if (failure !== undefined && outcome !== undefined &&
      (outcome.status !== 'startup-failed' || outcome.presentCount !== 0 || outcome.profile !== failure.profile ||
        outcome.stage !== failure.stage || outcome.code !== failure.code)) {
      this.pending = undefined
      return
    }
    if (outcome !== undefined && failure?.diagnosticInjected !== true) {
      try { GraphicsHistoryStore.learn(dir, ticket, outcome, parent, id, Date.now()) }
      catch (error) { AppLogger.warn('GraphicsRecovery', '本局图形历史暂未保存', error, LOG_DOMAIN_LAUNCH) }
    }
    if (failure === undefined || this.pending !== attempt || !view.current()) return
    const stamp = view.launchStamp(ticket)
    if (!stamp || stamp !== ticket.preferenceStamp) {
      this.pending = undefined
      view.rejected()
      return
    }
    // 在实际领取之前最后一次复核。此处到 claim 之间没有异步边界，重复信号不能重新消费。
    GameRunAdmission.assertToken(context, attempt.admission)
    if (this.pending !== attempt || !view.current() ||
      !graphicsRecoveryPermitted(ticket, failure, id, parent, testNapi.desktopGameProcessState(dir, 0),
        testNapi.desktopProcessAlive(child), ticket.version, ticket.mcDir, stamp, Date.now())) return
    if (!GraphicsRecoveryStore.claim(dir, id)) return
    this.pending = undefined
    const retry: GraphicsRecoveryDispatch = { rootActivityId: ticket.rootActivityId, attempt: 1,
      profile: failure.nextProfile, launchStamp: stamp }
    if (failure.diagnosticInjected === true || ticket.diagnosticInjected === true) retry.diagnosticInjected = true
    await view.dispatch(ticket, retry, attempt.admission)
  }
}

// 仅由启动器应用进程的派发入口登记。私有游戏进程没有待消费请求。
const graphicsRecoveryOwner: GraphicsRecoveryOwner = new GraphicsRecoveryOwner()
export function getGraphicsRecoveryOwner(): GraphicsRecoveryOwner { return graphicsRecoveryOwner }
