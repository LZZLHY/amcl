import { RemoteProject } from 'mods';

/**
 * 搜索结果仍由 ModSearchController 管理。列表和网格只按视口创建卡片，
 * 让离开预载范围的 RemoteImage 能归还缩略图租约，后面的项目才能使用缓存。
 */
export class ResourceBrowserRows implements IDataSource {
  private projects_: RemoteProject[] = [];
  private generation_: number = 0;
  private listeners_: Set<DataChangeListener> = new Set<DataChangeListener>();

  totalCount(): number { return this.projects_.length; }
  getData(index: number): RemoteProject { return this.projects_[index]; }
  registerDataChangeListener(listener: DataChangeListener): void { this.listeners_.add(listener); }
  unregisterDataChangeListener(listener: DataChangeListener): void { this.listeners_.delete(listener); }

  /** 同源项目在一次搜索内唯一。重新搜索时即使 ID 相同，图标、译名和详情对象也可能已更新。 */
  key(project: RemoteProject): string {
    return this.generation_.toString() + ':' + project.kind + ':' + project.source + ':' + project.id;
  }

  /**
   * 控制器快照只复制数组，续页保留既有项目对象。加载状态和重复页不重建可见行；
   * 只有完整前缀不变才按新增长度通知。列表首占位和尾提示不在数据源索引内。
   */
  replace(next: RemoteProject[]): void {
    const previous = this.projects_;
    const append = previous.length <= next.length &&
      previous.every((item: RemoteProject, i: number): boolean => item === next[i]);
    if (append && previous.length === next.length) return;
    this.projects_ = next.slice();
    if (!append) this.generation_++;
    for (const listener of this.listeners_) {
      if (append && previous.length > 0) {
        listener.onDatasetChange([{ type: DataOperationType.ADD, index: previous.length,
          count: next.length - previous.length }]);
      } else {
        listener.onDatasetChange([{ type: DataOperationType.RELOAD }]);
      }
    }
  }
}
