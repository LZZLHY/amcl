import { window } from '@kit.ArkUI'
import { ProductInputProfile } from 'entry/ProductInputProfile'
import { MobileGameWindowCoordinator } from './ets/window/MobileGameWindowCoordinator'
import { DesktopGameWindowCoordinator } from './ets/window/DesktopGameWindowCoordinator'
import { GameWindowSnapshot } from './ets/window/GameWindowSnapshot'
export { GameWindowSnapshot as ProductGameWindowSnapshot } from './ets/window/GameWindowSnapshot'

export class ProductGameWindowCoordinator {
  private coordinator: MobileGameWindowCoordinator | DesktopGameWindowCoordinator =
    ProductInputProfile.selection().desktopWindow
      ? new DesktopGameWindowCoordinator() : new MobileGameWindowCoordinator()
  /** 窗口生命周期与 Host 同步撤销，迟到的旧订阅无权替代当前实例。 */
  enter(contentId: number, retired?: () => void): Promise<GameWindowSnapshot> {
    return this.coordinator.enter(contentId, retired)
  }
  restore(): Promise<void> { return this.coordinator.restore() }
  snapshot(): GameWindowSnapshot { return this.coordinator.snapshot() }
  /** 返回窗口协调器当前实际持有的对象，输入不再次异步查找窗口。 */
  inputWindow(): window.Window | undefined { return this.coordinator.inputWindow() }
}
