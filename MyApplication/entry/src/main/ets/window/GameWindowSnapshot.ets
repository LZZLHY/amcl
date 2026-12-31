import { window } from '@kit.ArkUI'

export class GameWindowSnapshot {
  windowId: number = 0
  displayId: number = -1
  left: number = 0
  top: number = 0
  width: number = 0
  height: number = 0
  density: number = 0
  transform: number = -1
  refreshRateHz: number = 0
  contextGeneration: number = 0

  /** MouseEvent 的 vp 属于加载游戏内容的 UI 实例。只在这个实例尚不可用时，
   * 沿用该窗口所在显示器的密度，不能向其他主屏或浮窗借用。 */
  readContentDensity(win: window.Window): void {
    try {
      const current: number = win.getUIContext().vp2px(1)
      if (Number.isFinite(current) && current > 0) this.density = current
    } catch (_) {
      // 初次加载或 Stage 退休过程中，窗口可能还没有可用的 UIContext。
    }
  }
}
