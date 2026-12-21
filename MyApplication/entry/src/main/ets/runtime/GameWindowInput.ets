import { window } from '@kit.ArkUI'
import deviceInfo from '@ohos.deviceInfo'

/**
 * 一次游戏窗口绑定的输入资源。系统窗口焦点和 ArkUI 组件焦点分别维护，
 * 关闭时先撤销回调资格，再交还本次启用的鼠标事件直通和监听器。
 */
export class GameWindowInput {
  // 跨页面按真实 Window 保留尚未归还的直通。弱引用不延长窗口寿命，旧对象不能碰后继绑定。
  private static readonly owners: WeakMap<window.Window, GameWindowInput> = new WeakMap<window.Window, GameWindowInput>()
  private static readonly pendingRelease: WeakSet<window.Window> = new WeakSet<window.Window>()
  private releaseTicks: number = 0
  private readonly target: window.Window
  private readonly changed: (focused: boolean) => void
  private readonly fault: (step: string, error: Error) => void
  private closed: boolean = false
  private listening: boolean = false
  private focus: boolean | undefined = undefined
  private directMouse: boolean = false
  private mouseWanted: boolean = false
  private applyingMouse: boolean = false
  private syncTicks: number = 0
  private failedAttempts: number = 0

  constructor(target: window.Window, changed: (focused: boolean) => void,
    fault: (step: string, error: Error) => void) {
    this.target = target
    GameWindowInput.owners.set(target, this)
    this.directMouse = GameWindowInput.pendingRelease.has(target)
    this.changed = changed
    this.fault = fault
  }

  private readonly onEvent = (event: window.WindowEventType): void => {
    if (this.closed) return
    if (event === window.WindowEventType.WINDOW_INACTIVE ||
        event === window.WindowEventType.WINDOW_HIDDEN) this.publish(false)
    else if (event === window.WindowEventType.WINDOW_ACTIVE) this.publish(true)
    else if (event === window.WindowEventType.WINDOW_SHOWN) this.readFocus()
  }

  /** 先订阅再取初值。读取失败时保留已知状态，未知时沿用原页面和 Ability 的准入。 */
  start(): void {
    if (this.closed || this.listening) return
    try {
      this.target.on('windowEvent', this.onEvent)
      this.listening = true
    } catch (error) { this.fault('window-listener', error as Error) }
    this.readFocus()
  }

  allowsInput(): boolean { return !this.closed && this.focus !== false }

  /** 复用原会话时钟补漏，窗口查询不进入鼠标的逐样本回调。 */
  maintain(): void {
    if (this.closed || ++this.syncTicks < 4) return
    this.syncTicks = 0
    this.readFocus()
  }

  private readFocus(): void {
    try { this.publish(this.target.isWindowShowing() && this.target.isFocused()) }
    catch (error) { this.fault('window-focus-read', error as Error) }
  }

  private publish(focused: boolean): void {
    if (this.closed || this.focus === focused) return
    this.focus = focused
    this.changed(focused)
  }

  /**
   * API 26 的鼠标直通绕过逐帧重采样，仍由原 onMouse 唯一投递。
   * 菜单、未接鼠标、后台及旧系统均保留普通分发，不能对触摸或按键开直通。
   */
  syncMouse(wanted: boolean): void {
    if (deviceInfo.sdkApiVersion < 26 || GameWindowInput.owners.get(this.target) !== this) return
    this.mouseWanted = wanted && this.allowsInput()
    if (this.applyingMouse) return
    if (this.directMouse === this.mouseWanted) { this.failedAttempts = 0; return }
    // 开启失败仍限制三次。关闭是归还义务，暂时故障时由已有维护时钟低频重试。
    if (this.failedAttempts >= 3) {
      if (this.mouseWanted || ++this.releaseTicks < 4) return
      this.releaseTicks = 0
    }
    this.applyingMouse = true
    try {
      const ui = this.target.getUIContext()
      // 调用期间的焦点、菜单或退出回调只改最新意图，不递归进入系统。正常最多
      // 补写一次，连续反转交原心跳收敛。窗口关闭后只可能再执行最后一次关闭。
      for (let step: number = 0; step < 2 || (step === 2 && this.closed); step++) {
        const enable: boolean = this.mouseWanted && this.allowsInput()
        if (this.directMouse === enable) break
        ui.enableEventPassthrough(enable, RawInputEventType.MOUSE)
        this.directMouse = enable
        if (GameWindowInput.owners.get(this.target) !== this) {
          // 平台同步回调替换了前端。交给最新 owner 收敛，绝不再以旧窗口意图操作。
          const next = GameWindowInput.owners.get(this.target)
          if (next) next.directMouse = enable
          if (enable) GameWindowInput.pendingRelease.add(this.target)
          else GameWindowInput.pendingRelease.delete(this.target)
          return
        }
        if (enable) GameWindowInput.pendingRelease.add(this.target)
        else GameWindowInput.pendingRelease.delete(this.target)
        this.failedAttempts = 0
      }
    } catch (error) {
      this.failedAttempts++
      this.fault('mouse-passthrough', error as Error)
    } finally {
      this.applyingMouse = false
    }
  }

  close(): void {
    if (this.closed) return
    this.closed = true
    this.failedAttempts = 0
    this.syncMouse(false)
    // 关闭时不再有心跳。容忍一次瞬时故障，持续失败时由下一次同窗绑定接管。
    if (!this.applyingMouse && this.directMouse) this.syncMouse(false)
    if (!this.listening) return
    this.listening = false
    try { this.target.off('windowEvent', this.onEvent) }
    catch (error) { this.fault('window-listener-close', error as Error) }
  }
}
