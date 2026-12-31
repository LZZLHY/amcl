/**
 * 呈现颜色遵循父层主题快照：操作文字与焦点独立于按钮填充，状态小字独立于进度填充。
 * 本域不读取主题偏好，不改变原事件、任务或账户生命周期；资源类别与第三方品牌保持独立。
 */
/**
 * DownloadTasksSheet.ets — 统一下载任务面板（v6.5 2026-05-22）
 *
 * 这是 FAB 点开后弹出的 sheet，取代了原来的 `DownloadSheet`（MC 专用）+
 * `ModDownloadSheet`（模组专用）的二元结构。
 *
 * 两个子屏：
 *   - 'list'   → 任务总览（默认）
 *   - 'detail' → 单个任务详情，委托给独立的 `TaskDetailView` 组件渲染
 *
 * 设计稿：docs/design/download-page-redesign/10_download_tasks_sheet.png
 *
 * 数据源：`DownloadTaskRegistry.instance()`。aboutToAppear 时注册 listener，
 *         任务增删 → 重新 listAll() 并赋给 `@State snapshot`（数组级变化）。
 *         单卡片 / 详情的字段级变化由 `@Observed UnifiedTaskView` + `@ObjectLink`
 *         自动处理（列表用 TaskCard，详情用 TaskDetailView）。
 *
 * 2026-06-07 重构：详情屏从本组件的一堆 @Builder 抽成独立 `TaskDetailView`。
 *   原实现靠 detailRev 计数器在 registry 通知时 ++ 来"强制刷新"详情，但 ArkUI 的
 *   `if` 只在分支选择变化时才重建子树——currentStep 一直 detail 时分支不变，@Builder
 *   不重跑 → 进度/状态停在进入瞬间，必须退出再进才刷新一次。改用 @ObjectLink 后字段
 *   级变化直接驱动 TaskDetailView 重渲染，彻底修掉「详情状态不动」。
 */

import {
  DownloadTaskRegistry, RegistryListener, getDownloadTaskRegistry,
} from 'feature_core';
import { UnifiedTaskView, TaskCategory, aggregateProgress } from 'feature_core';
import { DistributionPolicy, ThemeColors } from 'commons';
import { getGameExportCoordinator } from '../export/GameExportCoordinator';
import { AppIconName } from 'commons';
import { AppIcon } from './AppIcon';
import { ImmersiveTitleScaffold } from './ImmersiveTitleScaffold';
import { TaskCard } from './TaskCard';
import { LauncherSkillBus } from '../launcherskill/LauncherSkillBus';
import { isQueuedRetry } from '../launcherskill/LibraryResult';
import { ModpackQueue } from '../runtime/ModpackQueue';
import { DownloadTaskControls } from '../runtime/DownloadTaskControls';
import { TaskPanelSkill } from '../launcherskill/TaskPanelSkill';
import { TaskDetailView } from './TaskDetailView';
import { DownloadTaskSnapshot, makeDownloadTaskSnapshot } from './DownloadTaskSnapshot';

/** 筛选 chips */
const FILTER_ALL = 'all'
const FILTER_ACTIVE = 'active'
const FILTER_DONE = 'done'
const FILTER_ERROR = 'error'

/** 子屏 step */
const STEP_LIST = 'list'
const STEP_DETAIL = 'detail'

@Component
export struct DownloadTasksSheet {
  /** 新建整合包直接进入同一任务详情，清单准备完成后在此确认而不依赖原浏览页。 */
  @Prop @Watch('openInitialTask_') initialTaskId: string = ''
  @Prop filesDir: string = ''
  @Prop modSource: string = 'auto'
  @Prop cacheRemoteMeta: boolean = true
  @State private restoreFailed_: boolean = false
  @State private restoring_: boolean = false
  @Prop theme: ThemeColors = {} as ThemeColors
  @Prop bottomSafeHeight: number = 0
  @Prop topSafeHeight: number = 0

  /** 当前快照（registry listener 触发时 reassign） */
  @State private snapshot: DownloadTaskSnapshot = makeDownloadTaskSnapshot([])
  @State private currentStep: string = STEP_LIST
  @State private selectedTaskId: string = ''
  @State private filter: string = FILTER_ALL
  /** @State 只交给详情订阅。命令持有打开时的注册对象，不能把 ArkUI 的观察代理作为执行身份。 */
  @State private selectedView: UnifiedTaskView | null = null
  private selectedSource_: UnifiedTaskView | null = null

  /** 关闭 sheet（用户点击 ✕ 或所有任务已 purge） */
  onClose: () => void = () => {}

  private registry_: DownloadTaskRegistry = getDownloadTaskRegistry()
  // 高频进度只刷新顶部汇总。分组和对象引用未变时，卡片与详情依靠已有的 @ObjectLink 独立更新。
  @State private liveProgress_: number = 0
  private listener_: RegistryListener = (progressOnly?: boolean): void => {
    if (progressOnly) this.liveProgress_ = aggregateProgress(this.snapshot.inProgress)
    else this.refresh()
  }

  private packQueue_: ModpackQueue = new ModpackQueue(this.registry_)
  private controls_: DownloadTaskControls = new DownloadTaskControls(this.registry_)
  private skillAlive_: boolean = false

  /** 进入统一面板后才扫描一次，直接打开运行中任务时不阻塞详情首帧。 */
  private restorePacks_(): void {
    if (!this.filesDir) return
    this.restoreFailed_ = false
    this.restoring_ = true
    this.packQueue_.open(this.filesDir, this.modSource, this.cacheRemoteMeta).catch((): void => {
      if (this.skillAlive_) this.restoreFailed_ = true
    }).finally((): void => {
      if (this.skillAlive_) this.restoring_ = false
    })
  }

  private async confirmRecord_(label: string): Promise<boolean> {
    const answer = await this.getUIContext().getPromptAction().showDialog({ title: label,
      buttons: [{ text: '取消', color: this.theme.textSecondary as string },
        { text: '确认', color: this.theme.errorText as string }] }).catch((): undefined => undefined)
    return this.skillAlive_ && answer?.index === 1
  }

  private removeRecord_(view: UnifiedTaskView): void {
    if (!this.skillAlive_ || this.registry_.get(view.id) !== view) return
    if (!view.resumableInstall) { this.registry_.remove(view.id); return }
    this.packQueue_.dismiss(view, (label: string): Promise<boolean> => this.confirmRecord_(label)).then((state: string): void => {
      if (!this.skillAlive_ || state === 'ready' || state === 'cancelled') return
      this.getUIContext().getPromptAction().showToast({ message: state === 'cleanupPending' ?
        '已移除任务，部分临时文件已保留' : '安装任务已变化，请重新检查' })
    }).catch((): void => {
      if (this.skillAlive_) this.getUIContext().getPromptAction().showToast({ message: '安装记录未移除，请稍后重试' })
    })
  }

  aboutToAppear(): void {
    this.skillAlive_=true
    this.controls_.bind((message: string): void => { this.getUIContext().getPromptAction().showToast({ message: message }) })
    const active=():boolean=>this.skillAlive_ && AppStorage.get<boolean>('appInForeground')===true
    this.restorePacks_()
    const skill=new TaskPanelSkill(this.registry_,{active:active,packQueue:this.packQueue_,detail:(id:string):void=>this.openDetail_(id),recover:(view:UnifiedTaskView):Promise<Record<string,Object>>=>this.recoverTask_(view),
      confirm:async(label:string):Promise<boolean>=>{
        const decision=await this.getUIContext().getPromptAction().showDialog({title:label,buttons:[
          {text:'取消',color:this.theme.textSecondary as string},{text:'确认',color:this.theme.actionText as string}]}).catch(():undefined=>undefined)
        return decision?.index===1 && active()
      }})
    LauncherSkillBus.bind('taskPanel',this,(method:string,args:Record<string,Object>):Promise<Record<string,Object>>=>skill.run(method,args),active)
    this.registry_.addListener(this.listener_)
    this.refresh()
    this.openInitialTask_()
  }

  private openInitialTask_(): void {
    if (this.initialTaskId.length > 0) this.openDetail_(this.initialTaskId)
  }

  aboutToDisappear(): void {
    this.skillAlive_=false
    this.controls_.bind()
    this.packQueue_.close()
    LauncherSkillBus.unbind('taskPanel',this)
    this.registry_.removeListener(this.listener_)
  }

  // ============================================================
  //  内部辅助
  // ============================================================

  private refresh(): void {
    this.snapshot = makeDownloadTaskSnapshot(this.registry_.listAll())
    this.liveProgress_ = this.snapshot.progress
    // 即使任务 ID 被复用，上一张详情也不能继续控制新的注册对象。
    if (this.currentStep !== STEP_LIST && this.registry_.get(this.selectedTaskId) !== this.selectedSource_) this.backToList_()
  }

  private filteredSnapshot(): UnifiedTaskView[] {
    if (this.filter === FILTER_ACTIVE) return this.snapshot.inProgress
    if (this.filter === FILTER_DONE) return this.snapshot.done
    if (this.filter === FILTER_ERROR) return this.snapshot.failed
    return this.snapshot.all
  }

  // 注：ArkTS @Component 下某些名字会与内部 binder 冲突（如 activeCount），
  // 这里为全部 stats getter 加 get 前缀 + _ 后缀。

  private getAggregateProgress_(): number { return this.liveProgress_ }
  private getActiveCount_(): number   { return this.snapshot.activeCount }
  private getWaitingCount_(): number  { return this.snapshot.waitingCount }
  private getFinishedCount_(): number { return this.snapshot.done.length }
  private hasAnyFinished_(): boolean {
    return this.snapshot.done.concat(this.snapshot.failed).some((v: UnifiedTaskView): boolean => !v.resumableInstall)
  }

  private openDetail_(id: string): void {
    let v = this.registry_.get(id)
    // 卡片和外部深链都经过同一能力门，禁止将无详情模型的修复任务强转为普通下载。
    if (!v || !v.canViewDetail) return
    this.selectedTaskId = id
    this.selectedSource_ = v
    this.selectedView = v
    this.currentStep = STEP_DETAIL
  }

  private backToList_(): void {
    this.currentStep = STEP_LIST
    this.selectedTaskId = ''
    this.selectedSource_ = null
    this.selectedView = null
  }

  /** 跨 @ObjectLink 的回调只校验展示中的任务与活动号。实际操作始终回到打开详情时
   * 保存的原对象，并与 Registry 再次对照，不能仅凭相同名称、ID 或旧按钮认领新任务。 */
  private detailAction_(shown: UnifiedTaskView, command: string): void {
    const source = this.selectedSource_
    if (!this.skillAlive_ || this.currentStep !== STEP_DETAIL || !source || this.selectedTaskId !== shown.id ||
      source.id !== shown.id || source.startedAtMs !== shown.startedAtMs || this.registry_.get(source.id) !== source) return
    if (command === 'remove') this.removeRecord_(source)
    else if (command === 'external') this.recoverTask_(source)
    else this.controls_.run(source, command)
  }

  // ============================================================
  //  build
  // ============================================================

  build() {
    Column() {
      if (this.currentStep === STEP_LIST || this.selectedView === null) {
        this.ListView()
      } else {
        // 详情屏：@ObjectLink 订阅 selectedView 字段级变化 → 实时刷新
        TaskDetailView({
          view: this.selectedView,
          onControl: (view: UnifiedTaskView, command: string): void => { this.detailAction_(view, command) },
          onRemove: (view: UnifiedTaskView): void => { this.detailAction_(view, 'remove') },
          theme: this.theme,
          bottomSafeHeight: this.bottomSafeHeight,
          onBack: () => { this.backToList_() },
          onClose: () => { this.onClose() },
          onExternalRecovery: () => { if (this.selectedView !== null) this.detailAction_(this.selectedView, 'external') },
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.theme.bgPrimary)
  }

  // ============================================================
  //  Step 1 —— 任务总览
  // ============================================================

  @Builder
  ListView() {
    Column() {
    // 仅任务总览使用 MODAL 原生关闭标题；详情分支和 @ObjectLink 进度订阅完全保留。
    ImmersiveTitleScaffold({ title: '下载管理', theme: this.theme, modal: true,
      closeLabel: '关闭下载管理', surfaceColor: this.theme.bgPrimary,
      onClose: (): void => { this.onClose(); },
      content: (): void => { this.ImmersiveTitleContent1_(); }
    })
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  StatsBar() {
    Column({ space: 12 }) {
      // 标题与关闭已由外层原生标题栏负责，这里只更新统计，避免进度刷新重新创建标题宿主。
      // 三宫格 stats
      Row({ space: 10 }) {
        this.StatCell((): string => this.getActiveCount_().toString(), '进行中', (): ResourceColor => this.theme.actionText)
        this.StatCell((): string => this.getWaitingCount_().toString(), '等待中', (): ResourceColor => this.theme.warningText)
        this.StatCell((): string => this.getFinishedCount_().toString(), '已完成', (): ResourceColor => this.theme.successText)
      }
      .width('100%')

      // 全局进度条
      if (this.getActiveCount_() > 0) {
        Row({ space: 10 }) {
          Progress({
            value: Math.max(0, Math.min(this.getAggregateProgress_(), 100)),
            total: 100,
            type: ProgressType.Linear,
          })
            .layoutWeight(1)
            .height(6)
            .color(this.theme.actionPrimary)
            .backgroundColor(this.theme.divider)
          Text(Math.round(this.getAggregateProgress_()) + '%')
            .fontSize(12)
            .fontWeight(700)
            .fontColor(this.theme.textPrimary)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 12 })
  }

  @Builder
  // Builder 的多参数按值传递会固定首次值；动态字段通过回调在 Text 的依赖收集阶段读取。
  StatCell(value: () => string, label: string, valueColor: () => ResourceColor) {
    Column({ space: 2 }) {
      Text(value())
        .fontSize(20)
        .fontWeight(700)
        .fontColor(valueColor())
      Text(label)
        .fontSize(10)
        .fontColor(this.theme.textSecondary)
    }
    .layoutWeight(1)
    .padding({ top: 10, bottom: 10 })
    .backgroundColor(this.theme.bgCard)
    .borderRadius(12)
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  FilterChips() {
    Scroll() {
      Row({ space: 8 }) {
        this.FilterChip(FILTER_ALL,    (): string => '全部 (' + this.snapshot.all.length + ')')
        // 暂停和冷恢复项都属于未完成，不能把这些卡片算在实际占用的下载槽里。
        this.FilterChip(FILTER_ACTIVE, (): string => '未完成 (' + this.snapshot.inProgress.length + ')')
        this.FilterChip(FILTER_DONE,   (): string => '已完成 (' + this.getFinishedCount_() + ')')
        this.FilterChip(FILTER_ERROR,  (): string => '失败 (' + this.getErrorCount_() + ')')
      }
      .padding({ left: 16, right: 16, top: 2, bottom: 8 })
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
    .width('100%')
  }

  private getErrorCount_(): number {
    return this.snapshot.failed.length
  }

  /** 原任务卡交接给完整产品页面；不复用旧文档授权或直接重启安装。只以实际目标和参数签收。 */
  private async recoverTask_(view: UnifiedTaskView): Promise<Record<string,Object>> {
    const id = view.id, activity = view.startedAtMs, parent = view.parentActivityId;
    const owner = this.registry_.getAdapter(id), queuedRetry = isQueuedRetry(view);
    const current = (): boolean => owner !== null && this.registry_.getAdapter(id) === owner &&
      owner.view === view && view.startedAtMs === activity && view.parentActivityId === parent && isQueuedRetry(view) === queuedRetry && view.canRecoverExternally;
    if (!current() || !this.skillAlive_) return { 'state':'failed','reason':'taskChanged' };
    let page: string;
    let params: Record<string,Object>;
    try {
      if (view.category === TaskCategory.GAME_EXPORT) {
        const taskId = view.exportTaskId, root = view.exportMcRoot, version = view.exportVersionId;
        if (!/^[0-9]+-[a-zA-Z0-9-]+$/.test(taskId) || id !== 'export-prepare:' + taskId || !root || !version) {
          return { 'state':'failed','reason':'missingExportIdentity' };
        }
        const exportOwner = getGameExportCoordinator();
        const restored = await exportOwner.restoreTask(taskId);
        const task = exportOwner.getTask();
        if (!restored || !task || task.id !== taskId || task.request.mcRoot !== root || task.request.versionId !== version ||
          !current() || !this.skillAlive_) return { 'state':'failed','reason':'originalExportUnavailable' };
        page = 'pages/GameExportPage';
        params = { 'taskId':taskId, 'mcRoot':root, 'versionId':version, 'versionIsolation':view.exportVersionIsolation };
      // 原自签任务不能在直装版打开更新恢复面，更不能把页面路由成功当成原任务已接手。
      } else if (view.category === TaskCategory.APP_UPDATE && DistributionPolicy.allowSideloadUpdates()) {
        if (!/^app-update:[0-9a-f]{64}$/i.test(id) || !Number.isSafeInteger(parent) || parent <= 0) {
          return { 'state':'failed','reason':'missingUpdateIdentity' };
        }
        page = 'pages/SoftwareUpdatePage';
        params = { 'recoveryTaskId':id, 'recoveryActivityId':activity, 'recoveryParentId':parent };
      } else return { 'state':'failed','reason':'recoveryUnavailable' };

      const nav = this.getUIContext().getRouter();
      this.onClose();
      await nav.pushUrl({ url:page, params:params });
      const target = nav.getState().name;
      const actual = nav.getParams() as Record<string,Object> | undefined;
      if ((target !== page && 'pages/' + target !== page) || !Object.keys(params).every((key:string): boolean => actual?.[key] === params[key]) ||
        !current()) return { 'state':'unknown','reason':'destinationUnconfirmed' };
      return { 'state':'needsUser','reason':'continueInLauncher','destinationReached':true,'destination':page,
        'taskId':id,'activityId':activity,'parentActivityId':parent };
    } catch (_) {
      return { 'state':'unknown','reason':'destinationUnconfirmed','taskId':id,'activityId':activity };
    }
  }

  @Builder
  FilterChip(value: string, label: () => string) {
    Text(label())
      .fontSize(12)
      .fontWeight(this.filter === value ? 600 : 500)
      .fontColor(this.filter === value ? this.theme.textOnPrimary : this.theme.textSecondary)
      .backgroundColor(this.filter === value ? this.theme.actionPrimary : this.theme.bgCard)
      .padding({ left: 12, right: 12, top: 6, bottom: 6 })
      .borderRadius(14)
      .onClick(() => { this.filter = value })
  }

  @Builder
  EmptyState() {
    Column({ space: 12 }) {
      AppIcon({
        name: AppIconName.CloudDownload,
        iconSize: 48,
        color: this.theme.textHint,
      })
      Text(this.filter === FILTER_ALL ? '当前没有下载任务' : '当前筛选下没有任务')
        .fontSize(14)
        .fontColor(this.theme.textSecondary)
      if (this.filter === FILTER_ALL) {
        Text('从「下载」页选择 Minecraft 版本或在「模组」中搜索即可开始')
          .fontSize(12)
          .fontColor(this.theme.textHint)
          .textAlign(TextAlign.Center)
          .padding({ left: 24, right: 24 })
      } else {
        Text('切到「全部」可看其他任务')
          .fontSize(12)
          .fontColor(this.theme.textHint)
      }
    }
    .width('100%')
    .layoutWeight(1)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  BottomBar() {
    Row({ space: 10 }) {
      if (this.hasAnyFinished_()) {
        Button('清理已结束')
          .fontSize(13)
          .fontColor(this.theme.textSecondary)
          .backgroundColor(this.theme.bgCard)
          .borderRadius(20)
          .height(38)
          .layoutWeight(1)
          .onClick(() => {
            this.registry_.purgeFinished()
          })
      }
      Button('关闭')
        .fontSize(13)
        .fontColor(this.theme.textOnPrimary)
        .backgroundColor(this.theme.actionPrimary)
        .borderRadius(20)
        .height(38)
        .layoutWeight(1)
        .onClick(() => { this.onClose() })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 10, bottom: Math.max(16, this.bottomSafeHeight) })
    .backgroundColor(this.theme.bgPrimary)
  }

  /** 保留原正文的父组件状态与业务回调；具名content只转调此真正@Builder，避免this漂移。 */
  @Builder
  private ImmersiveTitleContent1_() {
      // ============ Stats Bar ============
      this.StatsBar()

      // ============ Filter Chips ============
      this.FilterChips()
      if (this.restoreFailed_) {
        Button('未能读取未完成的整合包，点此重试').fontSize(13).fontColor(this.theme.errorText)
          .backgroundColor(this.theme.errorBg).onClick((): void => { this.restorePacks_() })
      }

      // ============ 任务列表 / 空态 ============
      if (this.restoring_ && this.snapshot.all.length === 0) {
        Text('正在读取未完成的任务…').fontSize(14).fontColor(this.theme.textSecondary).layoutWeight(1)
      } else if (this.filteredSnapshot().length === 0) {
        this.EmptyState()
      } else {
        Scroll() {
          Column({ space: 10 }) {
            ForEach(this.filteredSnapshot(), (v: UnifiedTaskView) => {
              TaskCard({
                view: v,
                theme: this.theme,
                onTap: () => { this.openDetail_(v.id) },
                onPause: () => { this.controls_.run(v, 'pause') },
                onResume: () => { this.controls_.run(v, 'resume') },
                onCancel: () => { this.controls_.run(v, 'cancel') },
                onRetry: () => { this.controls_.run(v, 'retry') },
                onExternalRecovery: () => { this.recoverTask_(v) },
                onRemove: () => { this.removeRecord_(v) },
              })
            // ⚠️ key 必须只用 v.id，不能拼 listRev！
            // listRev 进入 key 会导致每次 registry 通知都让所有卡片"key 全变"→
            // ArkUI 销毁全部 TaskCard 重建 → 下载时主线程过载 → 卡死/闪退。
            // 单字段刷新由 @Observed UnifiedTaskView + @ObjectLink TaskCard 处理。
            }, (v: UnifiedTaskView) => v.id)
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 4, bottom: 16 })
        }
        .layoutWeight(1)
        .scrollBar(BarState.Auto)
      }

      // ============ 底部操作栏 ============
      this.BottomBar()
    }
}
