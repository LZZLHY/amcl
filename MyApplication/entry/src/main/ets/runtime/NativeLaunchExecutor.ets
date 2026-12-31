/**
 * 每个 GameSessionHost 只拥有一个执行入口。创建线程之前由 Native 认领槽位，正常返回和丢失返回
 * 都按原读租约查询同次回执。这里不持有页面、账户对象、窗口或启动参数的长期引用。
 */
import testNapi from 'libentry.so'
import { AppLogger, LOG_DOMAIN_LAUNCH } from 'commons'
import { LaunchProfile, verifyLwjglRuntimeSlot, verifyGraphicsInstallation } from 'launch'
import { SharedProcessGameLease } from 'feature_core'
import { GraphicsLaunchFailure, parseGraphicsLaunchFailure } from './GraphicsLaunchFailure'

export enum LaunchDisposition {
  Unknown = 0, Preparing, Dispatching, Accepted, Rejected, RuntimeSpent
}

export class NativeLaunchResult {
  state: LaunchDisposition = LaunchDisposition.Unknown
  code: number = -1
  runtime: number = 0
  graphics: GraphicsLaunchFailure | undefined = undefined
}

/** 只接受当前版本、枚举、返回码与一次性 JVM 状态相互吻合的完整回执。缺失永远不等于未启动。 */
export function decodeLaunchReceipt(value: string): NativeLaunchResult {
  const result = new NativeLaunchResult()
  if (typeof value !== 'string' || !/^1:[0-5]:-?[0-9]{1,10}:[0-4]$/.test(value)) return result
  const fields = value.split(':')
  const disposition = Number(fields[1]) as LaunchDisposition
  const code = Number(fields[2])
  const runtime = Number(fields[3])
  if (!Number.isInteger(code) || code < -2147483648 || code > 2147483647) return result
  if ((disposition === LaunchDisposition.Accepted && code === 0) ||
      (disposition === LaunchDisposition.Rejected && code !== 0 && runtime === 0) ||
      (disposition === LaunchDisposition.RuntimeSpent && code !== 0 && runtime !== 0) ||
      ((disposition === LaunchDisposition.Preparing || disposition === LaunchDisposition.Dispatching)
        && code === -1 && runtime === 0)) {
    result.state = disposition
    result.code = code
    result.runtime = runtime
  }
  return result
}

export class NativeLaunchExecutor {
  private handle: string = ''
  private crossed: boolean = false
  private releasing: boolean = false
  private releasePending: boolean = false
  private result_: NativeLaunchResult = new NativeLaunchResult()

  /** 已派发但回执暂不可读时保持保护。不得从页面销毁或运行状态轮询推断可释放。 */
  uncertain(): boolean {
    return this.crossed && (this.result_.state === LaunchDisposition.Unknown ||
      this.result_.state === LaunchDisposition.Dispatching)
  }

  accepted(): boolean { return this.crossed && this.result_.state === LaunchDisposition.Accepted }

  private read(): NativeLaunchResult {
    try { return decodeLaunchReceipt(testNapi.mcReadLaunchReceipt(this.handle)) }
    catch (_) { return new NativeLaunchResult() }
  }

  /** 只释放自己尚未移交的读租约。收到否定回执后仍保留句柄，后续核验不会误释放其它实例。 */
  private releasePrepared(): boolean {
    if (this.handle.length === 0) return true
    if (this.releasing || this.uncertain() || this.accepted() ||
      this.result_.state === LaunchDisposition.RuntimeSpent) return false
    this.releasing = true
    this.releasePending = true
    try {
      if (!testNapi.runtimeSlotRelease(this.handle)) return false
      this.handle = ''
      this.releasePending = false
      return true
    } catch (_) { return false }
    finally { this.releasing = false }
  }

  /** 无 await 的同步边界。只有准备校验先行失败时才允许原前端安全收尾。 */
  private invoke(profile: LaunchProfile, processLaunch: SharedProcessGameLease | undefined,
    returnToLauncher: boolean): NativeLaunchResult {
    if (processLaunch !== undefined) processLaunch.commitNativeDispatch()
    this.crossed = true
    // 业务回执与调用桥异常分别保存。先同步读取失败现场，再做诊断，避免其它 NAPI 调用污染现场。
    let lostReturn = false
    let missingDetail = false
    let returned: number | undefined = undefined
    try {
      returned = testNapi.mcLaunchWithProfileV2(
        profile.filesDir, profile.gameDir, profile.jdkVersion, profile.xmxMb,
        profile.mainClass, profile.classpath, profile.mcArgs, profile.extraJvmArgs, returnToLauncher, this.handle)
    } catch (_) { lostReturn = true }
    const current = this.read()
    const rc = current.code
    if (current.state === LaunchDisposition.Rejected || current.state === LaunchDisposition.RuntimeSpent) {
      try { current.graphics = parseGraphicsLaunchFailure(testNapi.mcGetGraphicsLaunchFailure(), rc) }
      catch (_) { missingDetail = true }
    }
    const resolved = current.state === LaunchDisposition.Preparing && returned === 0 ? new NativeLaunchResult() : current
    if (lostReturn || missingDetail) {
      // 只记本次交接的状态。异常对象可能携带参数和私有路径，不传给日志，也不因日志失败重放启动。
      try {
        AppLogger.warn('GameSession', '原生派发需要核查 returnLost=' + lostReturn +
          ' detailUnavailable=' + missingDetail + ' receipt=' + current.state, undefined, LOG_DOMAIN_LAUNCH)
      } catch (_) { return resolved }
    }
    // 只有回执明确显示未进入 Native 时允许释放。数字返回缺失也不能覆盖可靠的原始记录。
    return resolved
  }

  async execute(profile: LaunchProfile, processLaunch: SharedProcessGameLease | undefined,
    isolated: boolean, restartPhone: boolean, beforeDispatch: () => boolean): Promise<NativeLaunchResult | undefined> {
    if (this.crossed) throw new Error('本局已进入启动执行，不能重复派发')
    if (!isolated && processLaunch === undefined) throw new Error('共享游戏进程缺少启动预约，请从启动器重新发起')
    if (isolated && processLaunch !== undefined) throw new Error('隔离游戏进程不能借用共享预约')
    if (this.releasePending) this.releasePrepared()
    if (this.handle.length > 0) throw new Error('运行库租约尚未归还')
    this.handle = testNapi.runtimeSlotAcquire(profile.lwjglJarDir)
    if (!this.handle) throw new Error('无法取得本次运行库租约')
    try {
      const leasedSlot = await verifyLwjglRuntimeSlot(profile.lwjglJarDir, Number(profile.jdkVersion))
      if (!leasedSlot.ok) throw new Error(leasedSlot.detail)
      // 槽位校验可能让出执行权。最后一次可撤回边界内复核安装，不能把新实例交给旧证据。
      if (profile.graphicsInstallationRevision !== undefined || profile.graphicsInstallationRoot !== undefined) {
        verifyGraphicsInstallation(profile.graphicsInstallationRoot ?? '', profile.version,
          profile.graphicsInstallationRevision ?? '')
      }
      if (!beforeDispatch()) return undefined
      this.result_ = this.invoke(profile, processLaunch, !isolated && restartPhone)
      return this.result_
    } finally {
      if (!this.crossed || this.result_.state === LaunchDisposition.Rejected ||
        this.result_.state === LaunchDisposition.Preparing) {
        if (!this.releasePrepared()) throw new Error('运行库读租约归还未确认，已保留原句柄')
      }
    }
  }

  /** 只由宿主维护时钟调用，查询不产生第二次启动；未知变为终态后只交还一次结果。 */
  reconcile(): NativeLaunchResult | undefined {
    if (!this.uncertain()) {
      if (this.releasePending) this.releasePrepared()
      return undefined
    }
    const observed = this.read()
    if (observed.state !== LaunchDisposition.Accepted && observed.state !== LaunchDisposition.Rejected &&
      observed.state !== LaunchDisposition.RuntimeSpent) return undefined
    this.result_ = observed
    if (observed.state === LaunchDisposition.Rejected) this.releasePrepared()
    return observed
  }
}
