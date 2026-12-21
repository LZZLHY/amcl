/** 面板只在可见时接收操作错误。等待下载结束的 Promise 不持有组件、窗口或旧详情回调。 */
import { DownloadTaskRegistry, UnifiedTaskState, UnifiedTaskView, isActiveState } from 'feature_core';
import { ModpackInstallTask } from 'mods';

export class DownloadTaskControls {
  private registry_: DownloadTaskRegistry;
  private report_: ((message: string) => void) | undefined = undefined;
  private generation_: number = 0;

  constructor(registry: DownloadTaskRegistry) { this.registry_ = registry; }

  bind(report?: (message: string) => void): void {
    this.generation_++;
    this.report_ = report;
  }

  /** 列表和详情都核对活对象，避免同 ID 替换、连点或结束中的控制请求误操作另一轮任务。 */
  async run(view: UnifiedTaskView, command: string): Promise<void> {
    const owner = this.registry_.getAdapter(view.id);
    if (!this.report_ || !owner || owner.view !== view || view.cancelling || this.registry_.isCancelling(view.id)) return;
    const generation = this.generation_;
    const activity = view.startedAtMs;
    const current = (): boolean => this.generation_ === generation && this.registry_.getAdapter(view.id) === owner &&
      view.startedAtMs === activity;
    try {
      if (command === 'pause' && view.canPause && isActiveState(view.state)) await this.registry_.pause(view.id);
      else if (command === 'cancel' && view.canCancel) await this.registry_.cancel(view.id, false);
      else if (command === 'confirm' && owner instanceof ModpackInstallTask && view.requiresConfirmation) {
        await owner.confirmAndResume(this.registry_);
      } else if (command === 'resume' && view.canResume && !view.requiresConfirmation) await this.registry_.resume(view.id);
      else if (command === 'retry' && view.canRetry && !view.canRecoverExternally) {
        await this.registry_.retry(view.id);
        // 调度器把尚未受理的重试原因保存在原卡上。已经开账的错误由新活动呈现。
        if (current() && view.canRetry && view.errorMessage) this.report_?.(view.errorMessage);
      }
    } catch (error) {
      if (!current() || view.state === UnifiedTaskState.ABORTED ||
          (view.state === UnifiedTaskState.ERROR && view.errorMessage && command !== 'confirm')) return;
      this.report_?.((error as Error).message || '任务状态已变化，请重新检查');
    }
  }
}
