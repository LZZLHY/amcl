import { window } from '@kit.ArkUI'

/**
 * 每次装载把一个标量编号放在该 Stage 的 LocalStorage。组件读到的上下文可能已经是
 * 响应式代理，不能用它与 UIAbility 持有的对象做 Map 身份相等判断。
 * 每个 Stage 的凭据独立。页面仅传编号，等待、主窗和撤销处理由原装载方持有。
 */
export class GameContentWindow {
  private static readonly owners: Map<number, GameContentWindow> = new Map()
  private static nextId: number = 0
  private static readonly key: string = 'amclGameContentWindow'
  private readonly id: number
  private settle: ((target: window.Window | undefined) => void) | undefined = undefined
  private readonly loaded: Promise<window.Window | undefined>
  private target: window.Window | undefined = undefined
  private readonly listeners: Set<() => void> = new Set()

  constructor(storage: LocalStorage) {
    this.id = ++GameContentWindow.nextId
    if (!Number.isSafeInteger(this.id) || !storage.setOrCreate<number>(GameContentWindow.key, this.id)) {
      throw new Error('Game content window identity could not be registered')
    }
    this.loaded = new Promise<window.Window | undefined>((resolve: (value: window.Window | undefined) => void): void => {
      this.settle = resolve
    })
    GameContentWindow.owners.set(this.id, this)
  }

  /** 仅在页面首次挂接时读取。异步恢复、同号新窗口与重放旧回调都不能改签本次来源。 */
  static source(storage: LocalStorage | undefined): number {
    const id = storage?.get<number>(GameContentWindow.key)
    return id !== undefined && Number.isSafeInteger(id) && id > 0 ? id : 0
  }

  static borrow(id: number): GameContentWindow {
    const owner = GameContentWindow.owners.get(id)
    if (owner === undefined) throw new Error('Game content window is unavailable')
    return owner
  }

  current(): boolean { return GameContentWindow.owners.get(this.id) === this }

  publish(target: window.Window): void {
    if (!this.current() || this.settle === undefined || target === undefined) {
      throw new Error('Invalid game content window publication')
    }
    this.target = target
    this.settle(target)
    this.settle = undefined
  }

  async acquire(): Promise<window.Window> {
    const target = await this.loaded
    if (target === undefined || !this.owns(target)) throw new Error('Game content window retired')
    return target
  }

  owns(target: window.Window): boolean {
    return this.current() && this.target === target
  }

  bind(listener: () => void): void {
    if (!this.current()) throw new Error('Game content window replaced')
    this.listeners.add(listener)
  }

  unbind(listener: () => void): void { this.listeners.delete(listener) }

  /** 先撤权再唤醒。迟到的销毁或加载失败不会清掉替代 Stage 的所有权。 */
  retire(): void {
    if (this.current()) GameContentWindow.owners.delete(this.id)
    this.target = undefined
    this.settle?.(undefined)
    this.settle = undefined
    const callbacks: Array<() => void> = Array.from(this.listeners)
    this.listeners.clear()
    for (const callback of callbacks) {
      try { callback() } catch (_) { /* 每个订阅独立退场，窗口消失不能阻断其余回收。 */ }
    }
  }
}
