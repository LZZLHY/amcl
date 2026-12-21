import { window } from '@kit.ArkUI'
import { hilog } from '@kit.PerformanceAnalysisKit'

/**
 * 首页、方案列表和编辑器共用沉浸式主窗口。编辑器只临时接管方向和系统栏，
 * 不切换全屏布局。快速重开时沿用第一次进入前的状态，等旧写入落定再接管。
 */
export class LayoutEditorWindow {
  private static readonly active: Map<number, LayoutEditorWindow> = new Map<number, LayoutEditorWindow>()
  private readonly win: window.Window
  private readonly id: number
  private readonly orientation: window.Orientation
  private readonly barsHidden: boolean
  private closing: boolean = false
  private pending: Promise<void>

  constructor(win: window.Window) {
    const properties = win.getWindowProperties()
    this.win = win
    this.id = properties.id
    const previous = LayoutEditorWindow.active.get(this.id)
    this.orientation = previous?.orientation ?? win.getPreferredOrientation()
    // 启动器成对显示或隐藏系统栏。isFullScreen 表示沉浸布局下状态栏是否隐藏。
    this.barsHidden = previous?.barsHidden ?? properties.isFullScreen
    LayoutEditorWindow.active.set(this.id, this)
    this.pending = this.apply_(previous?.pending, true)
  }

  ready(): Promise<void> { return this.pending }

  /** 正常返回和组件销毁共用一次恢复。始终操作原主窗口，不再查找此刻的顶层窗口。 */
  restore(): Promise<void> {
    if (!this.closing) {
      this.closing = true
      this.pending = this.apply_(this.pending, false)
    }
    return this.pending
  }

  private owns_(editing: boolean): boolean {
    return LayoutEditorWindow.active.get(this.id) === this && this.closing !== editing
  }

  /** 每个系统调用都可能异步失败。方向和系统栏分别收口，失败不妨碍另一项恢复。 */
  private async apply_(previous: Promise<void> | undefined, editing: boolean): Promise<void> {
    if (previous !== undefined) await previous
    if (!this.owns_(editing)) return
    try {
      await this.win.setPreferredOrientation(editing ? window.Orientation.LANDSCAPE : this.orientation)
    } catch (error) {
      hilog.warn(0x0000, 'LayoutEditorPage', '调整窗口方向失败：%{public}s', (error as Error).message)
    }
    if (!this.owns_(editing)) return
    try {
      await this.win.setWindowSystemBarEnable(editing || this.barsHidden ? [] : ['status', 'navigation'])
    } catch (error) {
      hilog.warn(0x0000, 'LayoutEditorPage', '调整系统栏失败：%{public}s', (error as Error).message)
    }
    if (!editing && this.owns_(false)) LayoutEditorWindow.active.delete(this.id)
  }
}
