/**
 * 呈现颜色遵循父层主题快照：操作文字与焦点独立于按钮填充，状态小字独立于进度填充。
 * 本域不读取主题偏好，不改变原事件、任务或账户生命周期；资源类别与第三方品牌保持独立。
 */
/**
 * TaskDetailView.ets — 单个下载任务详情（从 DownloadTasksSheet 抽出，2026-06-07）
 *
 * 为什么要独立成 @Component：
 *   原来详情屏全部写在 DownloadTasksSheet 的 @Builder 里，靠一个 detailRev 计数器
 *   在 registry 通知时 ++ 来"强制刷新"。但 ArkUI V1 的 `if` 组件只在**分支选择变化**
 *   时才重建子树——currentStep 一直是 detail 时分支没变 → @Builder 不会被重新执行，
 *   于是详情里的进度/状态永远停在进入瞬间的快照，必须退出再进才刷新一次。
 *
 * 正确做法（分两层）：
 *   1. 详情屏作为独立 @Component，用 `@ObjectLink view` 订阅 `@Observed UnifiedTaskView`
 *      的字段级变化（和列表里的 TaskCard 同一机制）→ build() 随任务字段变化自动重跑。
 *   2. 阶段行 / 文件行也各自做成独立 @Component，用 @ObjectLink 订阅自己的 @Observed
 *      数据源（PhaseDetailModel / UnifiedTaskView）。这样进度条的 value 是**原地更新**，
 *      而不是靠 ForEach 改 key 销毁重建——后者会让 Progress 每帧从 0 重播进场动画，
 *      看起来像抽搐。@ObjectLink 原地改 value 则平滑过渡。
 *
 * 注意 JDK 三阶段不用 ForEach（直接调 @Builder），组件树位置稳定，build() 重跑时
 * ArkUI 原地更新 Progress.value，本身就平滑，无需独立组件。
 */

import { AppRoundIconButton } from './AppRoundIconButton';
import { ImmersiveTitleScaffold } from './ImmersiveTitleScaffold';
import {
  DownloadTaskRegistry, getDownloadTaskRegistry,
} from 'feature_core';
import {
  ActivityCategory, UnifiedTaskView, UnifiedTaskState, TaskCategory, stateLabel, isActiveState, isModpackPublishing,
} from 'feature_core';
import { McVersionTask } from 'feature_core';
import { ResourceFileProvider, ResourceFileEntry } from 'mods';
import { ModpackInstallTask, ModpackFile, ModpackPackageCandidate, modpackFileKey } from 'mods';
import { DownloadPhase, PhaseDetailModel } from 'feature_core';
import { ThemeColors } from 'commons';
import { AppIconName } from 'commons';
import { AppIcon } from './AppIcon';
import { formatBytes, formatEta, formatSpeed } from 'commons';

// ============================================================
//  阶段状态 → 颜色 / 图标 / 文案（PhaseRowComp 与 JDK @Builder 共用）
// ============================================================

function phaseColor(theme: ThemeColors, status: string): ResourceColor {
  if (status === 'done' || status === 'reused') return theme.successText
  if (status === 'waiting' || status === 'partial') return theme.warningText
  if (status === 'error')   return theme.errorText
  if (status === 'running') return theme.actionText
  return theme.textHint
}

function phaseLabelColor(theme: ThemeColors, status: string): ResourceColor {
  if (status === 'pending') return theme.textHint
  if (status === 'done')    return theme.textSecondary
  return theme.textPrimary
}

function phaseIcon(status: string): AppIconName {
  if (status === 'done' || status === 'reused') return AppIconName.CheckCircle
  if (status === 'paused') return AppIconName.Pause
  if (status === 'error')   return AppIconName.Error
  if (status === 'running') return AppIconName.ArrowDown
  return AppIconName.Time
}

function phaseRightText(p: PhaseDetailModel): string {
  if (p.status === 'done')    return '100%'
  if (p.status === 'pending') return '待执行'
  if (p.status === 'error')   return '失败'
  if (p.status === 'reused') return '已复用'
  if (p.status === 'waiting') return '待选择'
  if (p.status === 'paused') return '已暂停'
  if (p.status === 'stopped') return '已停止'
  if (p.status === 'skipped') return '已跳过'
  if (p.status === 'partial') return '待补齐'
  if (p.total > 0) return Math.min(99, Math.floor(100 * Math.max(0,
    p.fraction > 0 ? p.fraction : p.current / p.total))) + '%'
  return '进行中'
}

// ============================================================
//  普通版本和整合包共享阶段行 —— @ObjectLink PhaseDetailModel，进度原地更新（不重建 → 不抽搐）
// ============================================================

@Component
struct InstallPhaseRow {
  @ObjectLink phase: PhaseDetailModel
  @Prop theme: ThemeColors

  /** MC 阶段标签随 current/total 实时变化，在组件内算（@ObjectLink 触发重渲染时刷新）。 */
  private label_(): string {
    let p = this.phase
    switch (p.phase) {
      case DownloadPhase.PREPARE:   return '准备版本元数据'
      case DownloadPhase.CLIENT:    return '主程序 jar' + (p.total > 0 ? ' (' + formatBytes(p.total) + ')' : '')
      case DownloadPhase.LIBRARIES: return '依赖库' + (p.total > 0 ? ' (' + p.current + ' / ' + p.total + ')' : '')
      case DownloadPhase.ASSETS:    return '游戏资源 (assets)' + (p.total > 0 ? ' (' + p.current + ' / ' + p.total + ')' : '')
      // 阶段模型已经绑定到真正执行的加载器。
      case DownloadPhase.MODLOADER: return p.label || '安装 ModLoader'
      case DownloadPhase.MERGE:     return '合并版本'
      default:
        if (p.unit === 'bytes' && p.total > 0) return p.label + ' · ' + formatBytes(p.total)
        if (p.unit === 'files' && p.total > 0) return p.label + ' · ' + p.current + ' / ' + p.total
        return p.label || p.phase
    }
  }

  build() {
    Column({ space: 6 }) {
      Row({ space: 10 }) {
        AppIcon({ name: phaseIcon(this.phase.status), iconSize: 18, color: phaseColor(this.theme, this.phase.status) })
        Text(this.label_())
          .fontSize(14)
          .fontWeight(this.phase.status === 'running' ? 600 : 500)
          .fontColor(phaseLabelColor(this.theme, this.phase.status))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        Text(phaseRightText(this.phase))
          .fontSize(13)
          .fontWeight(600)
          .fontColor(phaseColor(this.theme, this.phase.status))
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.phase.status === 'running' && this.phase.total > 0) {
        Progress({
          value: Math.max(0, Math.min(1, this.phase.fraction > 0 ? this.phase.fraction : this.phase.current / this.phase.total)),
          total: 1,
          type: ProgressType.Linear,
        })
          .width('100%')
          .height(4)
          .color(this.theme.actionPrimary)
          .backgroundColor(this.theme.divider)
      }
      if (this.phase.status === 'running' && this.phase.message && this.phase.message.length > 0) {
        Row({ space: 6 }) {
          AppIcon({ name: AppIconName.ArrowDown, iconSize: 11, color: this.theme.actionText })
          Text(this.phase.message)
            .fontSize(11)
            .fontColor(this.theme.textSecondary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          if (this.phase.speedBps > 0) {
            Text(formatSpeed(this.phase.speedBps)).fontSize(11).fontColor(this.theme.actionText)
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
    }
    .id('install-phase-' + this.phase.phase)
    .width('100%')
    .padding(14)
    .backgroundColor(this.theme.bgCard)
    .borderRadius(12)
    .border(this.phase.status === 'running'
      ? { width: 1.5, color: this.theme.actionText, style: BorderStyle.Solid }
      : (this.phase.status === 'error'
        ? { width: 1.5, color: this.theme.errorText, style: BorderStyle.Solid }
        : { width: 0 }))
  }
}

// ============================================================
//  资源（模组等）文件行 —— @ObjectLink UnifiedTaskView，进度原地更新
// ============================================================

@Component
struct ModFileRowComp {
  @ObjectLink view: UnifiedTaskView
  @Prop entry: ResourceFileEntry
  @Prop idx: number
  @Prop theme: ThemeColors

  private registry_: DownloadTaskRegistry = getDownloadTaskRegistry()

  /** 是否为「资源安装任务」(ResourceInstallTask 适配器) —— 仅这些可调 getFileEntries/getCurrentDmView。 */
  private isResourceTask_(): boolean {
    let c = this.view.category
    return c === TaskCategory.MOD || c === TaskCategory.SHADER
        || c === TaskCategory.RESOURCE_PACK || c === TaskCategory.DATAPACK
  }

  /** 当前 worker 在跑的文件名集合（从 ResourceInstallTask 现取）。 */
  private activeFiles_(): string[] {
    if (!this.isResourceTask_()) return []
    let a = this.registry_.getAdapter(this.view.id)
    if (!a) return []
    let t = a as object as ResourceFileProvider
    let dmv = t.getCurrentDmView()
    if (!dmv) return []
    return dmv.currentFiles ? dmv.currentFiles : []
  }

  private rowStatus_(): string {
    if (this.view.state === UnifiedTaskState.DONE) return 'done'
    for (let f of this.activeFiles_()) {
      if (f === this.entry.filename) return 'running'
    }
    if (this.idx < this.view.filesDone) return 'done'
    return 'pending'
  }

  private rowColor_(s: string): ResourceColor {
    if (s === 'done')    return this.theme.successText
    if (s === 'running') return this.theme.actionText
    return this.theme.textHint
  }

  private rowIcon_(s: string): AppIconName {
    if (s === 'done')    return AppIconName.CheckCircle
    if (s === 'running') return AppIconName.ArrowDown
    return AppIconName.Time
  }

  private rightText_(s: string): string {
    if (s === 'done')    return this.entry.sizeBytes > 0 ? formatBytes(this.entry.sizeBytes) : '完成'
    if (s === 'pending') return '等待中'
    if (this.view.bytesTotal > 0) {
      return formatBytes(this.view.bytesDone) + ' / ' + formatBytes(this.view.bytesTotal)
    }
    return this.entry.sizeBytes > 0 ? formatBytes(this.entry.sizeBytes) : ''
  }

  build() {
    Column({ space: 6 }) {
      Row({ space: 10 }) {
        AppIcon({ name: this.rowIcon_(this.rowStatus_()), iconSize: 18, color: this.rowColor_(this.rowStatus_()) })
        Text(this.entry.filename)
          .fontSize(13)
          .fontWeight(this.rowStatus_() === 'running' ? 600 : 500)
          .fontColor(this.rowStatus_() === 'pending' ? this.theme.textHint : this.theme.textPrimary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        Text(this.rightText_(this.rowStatus_()))
          .fontSize(12)
          .fontWeight(this.rowStatus_() === 'running' ? 600 : 500)
          .fontColor(this.rowColor_(this.rowStatus_()))
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.rowStatus_() === 'running' && this.view.bytesTotal > 0) {
        Progress({
          value: Math.max(0, Math.min(this.view.bytesDone, this.view.bytesTotal)),
          total: this.view.bytesTotal,
          type: ProgressType.Linear,
        })
          .width('100%')
          .height(4)
          .color(this.theme.actionPrimary)
          .backgroundColor(this.theme.divider)
      }
    }
    .width('100%')
    .padding(14)
    .backgroundColor(this.theme.bgCard)
    .borderRadius(12)
    .border(this.rowStatus_() === 'running'
      ? { width: 1.5, color: this.theme.actionText, style: BorderStyle.Solid }
      : { width: 0 })
  }
}

@Component
export struct TaskDetailView {
  /** 实时任务视图（@Observed），字段级变化自动驱动本组件刷新 —— 这是修复的核心。 */
  @ObjectLink view: UnifiedTaskView
  @Prop theme: ThemeColors
  @Prop bottomSafeHeight: number = 0
  @State private packSelectionRevision_: number = 0
  // 展开偏好属于本次详情。未手动操作的组完成后自动折叠，错误和待选择始终可见。
  @State private openedGroups_: string[] = []
  @State private closedGroups_: string[] = []
  /** 与列表共享操作和失败处理，组件只决定显示哪个按钮。 */
  onControl: (view: UnifiedTaskView, command: string) => void = () => {}
  onRemove: (view: UnifiedTaskView) => void = () => {}

  /** 返回任务列表。 */
  onBack: () => void = () => {}
  /** 关闭整个 sheet。 */
  onClose: () => void = () => {}
  /** APP_UPDATE的恢复交回完整更新入口，不能从下载详情单独重启签名/安装。 */
  onExternalRecovery: () => void = () => {}

  private registry_: DownloadTaskRegistry = getDownloadTaskRegistry()

  // ---- 适配器现取（不缓存，build() 重跑时拿最新字段）----
  private mcAdapter_(): McVersionTask | null {
    let a = this.registry_.getAdapter(this.view.id)
    // 展示分类不能证明执行能力；修复任务也使用 MC 配色，但没有普通安装阶段模型。
    return a instanceof McVersionTask ? a : null
  }

  /** 是否为「资源安装任务」(ResourceInstallTask 适配器) —— 仅这些可调 getFileEntries。 */
  private isResourceTask_(): boolean {
    let c = this.view.category
    return c === TaskCategory.MOD || c === TaskCategory.SHADER
        || c === TaskCategory.RESOURCE_PACK || c === TaskCategory.DATAPACK
  }

  /** 从 Registry 取稳定安装对象；UI 的临时字段只负责编辑，不拥有安装服务。 */
  private modpackAdapter_(): ModpackInstallTask | undefined {
    if (this.view.category !== TaskCategory.MODPACK) return undefined
    let adapter = this.registry_.getAdapter(this.view.id)
    return adapter ? adapter as ModpackInstallTask : undefined
  }

  private packSummary_(): string {
    let session = this.modpackAdapter_()?.getSession()
    if (this.view.restored) return this.view.currentLabel
    if (session === undefined) return '正在下载并解析清单；有可选内容时会提示选择。'
    if (session.packageReady === false) return '已发现归档中的客户端或实例，请选择本次安装内容。'
    return 'Minecraft ' + session.plan.gameVersion + ' · ' + session.plan.loaderType + ' ' + session.plan.loaderVersion
      + ' · 清单共 ' + session.plan.files.length + ' 项'
  }

  private packOptionCount_(): number {
    // revision 是外部任务对象选择改变后触发 ArkUI 重绘的显式依赖。
    let revision = this.packSelectionRevision_
    return revision >= 0 ? (this.modpackAdapter_()?.getSession()?.selectedOptional.length ?? 0) : 0
  }

  private packIssues_(): string[] {
    let session = this.modpackAdapter_()?.getSession()
    if (session === undefined) return []
    let lines: string[] = []
    for (let item of session.missing) {
      lines.push(item.name + '：' + item.reason + (item.path ? '\n目标：' + item.path : '')
        + (item.url ? '\n' + item.url : ''))
    }
    for (let warning of session.warnings) lines.push('提示：' + warning)
    return lines
  }

  /** 电脑依赖闭包会动态发现；只显示真实已校验项，未知总量不能显示成3/0。 */
  private exportPreparedCount_(): string { return '已校验 ' + this.view.filesDone + ' 项' }

  build() {
    Column() {
      // 标题保留任务识别；运行、暂停和结束状态由下方实时进度卡表达，页头不再重复“任务详情”。
      ImmersiveTitleScaffold({ title: this.view.title, theme: this.theme, modal: false, showClose: true, surfaceColor: this.theme.bgPrimary, backLabel: '返回任务列表', closeLabel: '关闭下载管理', backId: 'task-detail-back', closeId: 'task-detail-close', onBack: (): void => { this.onBack(); }, onClose: (): void => { this.onClose(); },
        content: (): void => { this.ImmersiveTitleContent1_(); }
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.theme.bgPrimary)
  }

  // ============================================================
  //  共用工具
  // ============================================================

  private formatDurationLong_(ms: number): string {
    if (ms <= 0) return '—'
    let s = Math.round(ms / 1000)
    if (s < 60) return s + 's'
    let m = Math.floor(s / 60)
    let rem = s % 60
    return m + 'm ' + rem + 's'
  }

  // ============================================================
  //  MC 阶段进度面板
  // ============================================================

  private mcPhaseList_(): PhaseDetailModel[] {
    let a = this.mcAdapter_()
    if (!a) return []
    return a.view.stages
  }

  private mcPhaseDoneCount_(): number {
    let n = 0
    for (let p of this.mcPhaseList_()) {
      if (p.status === 'done') n++
    }
    return n
  }

  @Builder
  McPhaseListPanel_() {
    Column({ space: 8 }) {
      Row() {
        Text('·  阶段进度 (' + this.mcPhaseDoneCount_() + ' / ' + this.mcPhaseList_().length + ')')
          .fontSize(13)
          .fontWeight(600)
          .fontColor(this.view.state === UnifiedTaskState.ERROR || this.view.state === UnifiedTaskState.ABORTED
            ? this.theme.errorText : this.theme.textPrimary)
          .layoutWeight(1)
        Text(this.view.durationMs > 0 ? '耗时 ' + this.formatDurationLong_(this.view.durationMs) : '')
          .fontSize(11)
          .fontColor(this.theme.textHint)
      }
      .width('100%')
      .padding({ left: 4, right: 4, bottom: 2 })
      .alignItems(VerticalAlign.Center)

      // 稳定 key（仅 phase 枚举），进度原地更新交给 InstallPhaseRow 的 @ObjectLink。
      ForEach(this.mcPhaseList_(), (p: PhaseDetailModel) => {
        InstallPhaseRow({ phase: p, theme: this.theme })
      }, (p: PhaseDetailModel) => p.phase)
    }
    .width('100%')
  }

  // ============================================================
  //  JDK 三阶段面板（直接 @Builder，组件树位置稳定 → 原地更新已平滑）
  // ============================================================

  private jdkPhaseOrder_(s: string): number {
    if (s === UnifiedTaskState.PREPARING)   return 0
    if (s === UnifiedTaskState.DOWNLOADING) return 1
    if (s === UnifiedTaskState.VERIFYING)   return 2
    if (s === UnifiedTaskState.EXTRACTING)  return 3
    if (s === UnifiedTaskState.DONE)        return 4
    return 0
  }

  private jdkPhaseAsDetail_(label: string, phaseState: string, v: UnifiedTaskView): PhaseDetailModel {
    let cur = this.jdkPhaseOrder_(v.state)
    let target = this.jdkPhaseOrder_(phaseState)
    let status: string = 'pending'
    let current: number = 0
    let total: number = 0
    let message: string = ''
    if (v.state === UnifiedTaskState.ERROR || v.state === UnifiedTaskState.ABORTED) {
      status = (target < cur) ? 'done' : (target === cur ? 'error' : 'pending')
    } else if (cur > target) {
      status = 'done'
      current = 1
      total = 1
    } else if (cur === target) {
      status = 'running'
      current = Math.round(v.progress)
      total = 100
      message = v.currentLabel
    } else {
      status = 'pending'
    }
    return new PhaseDetailModel(label, label, status, current, total, message)
  }

  @Builder
  JdkPhaseListPanel_() {
    Column({ space: 8 }) {
      Row() {
        Text('·  安装阶段 (3)')
          .fontSize(13)
          .fontWeight(600)
          .fontColor(this.view.state === UnifiedTaskState.ERROR || this.view.state === UnifiedTaskState.ABORTED
            ? this.theme.errorText : this.theme.textPrimary)
          .layoutWeight(1)
        Text(this.view.durationMs > 0 ? '耗时 ' + this.formatDurationLong_(this.view.durationMs) : '')
          .fontSize(11)
          .fontColor(this.theme.textHint)
      }
      .width('100%')
      .padding({ left: 4, right: 4, bottom: 2 })

      this.JdkPhaseRow_(this.jdkPhaseAsDetail_('JDK 下载',  UnifiedTaskState.DOWNLOADING, this.view))
      this.JdkPhaseRow_(this.jdkPhaseAsDetail_('SHA-256 校验', UnifiedTaskState.VERIFYING, this.view))
      this.JdkPhaseRow_(this.jdkPhaseAsDetail_('解压安装',    UnifiedTaskState.EXTRACTING, this.view))
    }
    .width('100%')
  }

  @Builder
  JdkPhaseRow_(p: PhaseDetailModel) {
    Column({ space: 6 }) {
      Row({ space: 10 }) {
        AppIcon({ name: phaseIcon(p.status), iconSize: 18, color: phaseColor(this.theme, p.status) })
        Text(p.phase)  // JDK label 存在 phase 字段
          .fontSize(14)
          .fontWeight(p.status === 'running' ? 600 : 500)
          .fontColor(phaseLabelColor(this.theme, p.status))
          .layoutWeight(1)
        Text(phaseRightText(p))
          .fontSize(13)
          .fontWeight(600)
          .fontColor(phaseColor(this.theme, p.status))
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (p.status === 'running' && p.total > 0) {
        Progress({
          value: Math.max(0, Math.min(p.current, p.total)),
          total: p.total,
          type: ProgressType.Linear,
        })
          .width('100%')
          .height(4)
          .color(this.theme.actionPrimary)
          .backgroundColor(this.theme.divider)
      }
      if (p.status === 'running' && p.message && p.message.length > 0) {
        Text(p.message)
          .fontSize(11)
          .fontColor(this.theme.textSecondary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
    }
    .width('100%')
    .padding(14)
    .backgroundColor(this.theme.bgCard)
    .borderRadius(12)
    .border(p.status === 'running'
      ? { width: 1.5, color: this.theme.actionText, style: BorderStyle.Solid }
      : (p.status === 'error'
        ? { width: 1.5, color: this.theme.errorText, style: BorderStyle.Solid }
        : { width: 0 }))
  }

  // ============================================================
  //  资源（模组等）文件列表面板
  // ============================================================

  private modFileEntries_(): ResourceFileEntry[] {
    if (!this.isResourceTask_()) return []
    let a = this.registry_.getAdapter(this.view.id)
    if (!a) return []
    let t = a as object as ResourceFileProvider
    return t.getFileEntries()
  }

  // ============================================================
  //  整合包信息面板（无文件级明细，展示阶段/状态/缺失提示）
  // ============================================================

  /** 父分组仅聚合阶段状态，百分比和业务计数由执行器负责。失败分支不能自动折叠。 */
  private groupRows_(group: string): PhaseDetailModel[] {
    return this.view.stages.filter((row: PhaseDetailModel): boolean => row.group === group)
  }

  private groupDone_(group: string): number {
    return this.groupRows_(group).filter((row: PhaseDetailModel): boolean =>
      row.status === 'done' || row.status === 'reused' || row.status === 'skipped').length
  }

  private expanded_(group: string): boolean {
    const rows = this.groupRows_(group)
    if (rows.some((r: PhaseDetailModel): boolean => r.status === 'error' || r.status === 'waiting' || r.status === 'partial')) return true
    if (this.openedGroups_.includes(group)) return true
    if (this.closedGroups_.includes(group)) return false
    return this.groupDone_(group) !== rows.length
  }

  private toggleGroup_(group: string): void {
    const collapse = this.expanded_(group)
    this.openedGroups_ = this.openedGroups_.filter((g: string): boolean => g !== group)
    this.closedGroups_ = this.closedGroups_.filter((g: string): boolean => g !== group)
    if (collapse) this.closedGroups_ = this.closedGroups_.concat([group])
    else this.openedGroups_ = this.openedGroups_.concat([group])
  }

  @Builder
  private StageGroup_(group: string) {
    if (this.groupRows_(group).length > 0) {
      Column({ space: 7 }) {
        Row({ space: 8 }) {
          Text(group).fontSize(14).fontWeight(600).fontColor(this.theme.textPrimary).layoutWeight(1)
          Text(this.groupDone_(group) + ' / ' + this.groupRows_(group).length)
            .fontSize(12).fontColor(this.theme.textSecondary)
          AppIcon({ name: this.expanded_(group) ? AppIconName.ChevronUp : AppIconName.ChevronDown,
            iconSize: 15, color: this.theme.textSecondary })
        }
        .height(44).width('100%').padding({ left: 4, right: 4 })
        .accessibilityText(group + (this.expanded_(group) ? '，收起步骤' : '，展开步骤'))
        .onClick((): void => { this.toggleGroup_(group) })
        if (this.expanded_(group)) {
          ForEach(this.groupRows_(group), (row: PhaseDetailModel) => {
            InstallPhaseRow({ phase: row, theme: this.theme })
          }, (row: PhaseDetailModel): string => this.view.stageGeneration + ':' + row.phase)
        }
      }.width('100%')
    }
  }

  @Builder
  ModpackInfoPanel_() {
    Column({ space: 8 }) {
      Text(this.packSummary_()).fontSize(13).fontColor(this.theme.textSecondary).width('100%')
      // 名称在开始安装前的下载详情编辑，执行期只展示持久意图/实际目录，恢复不会改名。
      Text('版本名称：' + (this.modpackAdapter_()?.getInstallName() ?? this.view.title))
        .fontSize(13).fontColor(this.theme.textPrimary).width('100%')
      if (this.modpackAdapter_()?.canChooseOtherPackage()) {
        Button('重新选择归档中的客户端或实例').fontSize(12).width('100%')
          .onClick((): void => {
            try { this.modpackAdapter_()?.chooseOtherPackage(); this.packSelectionRevision_++ }
            catch (error) { this.getUIContext().getPromptAction().showToast({ message: (error as Error).message }) }
          })
      }
      if (this.view.requiresConfirmation) {
        Text('安装位置：' + (this.modpackAdapter_()?.getInstallRoot() ?? ''))
          .fontSize(12).fontColor(this.theme.textSecondary).width('100%')
        if (this.modpackAdapter_()?.requiresPackageSelection()) {
          Text('选择客户端或实例').fontSize(13).fontWeight(600).fontColor(this.theme.textPrimary)
          ForEach(this.modpackAdapter_()?.packageCandidates() ?? [], (candidate: ModpackPackageCandidate) => {
            Row({ space: 8 }) {
              Radio({ value: candidate.id, group: 'modpack-payload:' + this.view.id })
                .checked(this.modpackAdapter_()?.packageSelected(candidate.id) ?? false)
                .onChange((selected: boolean): void => {
                  if (selected) {
                    try {
                      this.modpackAdapter_()?.selectPackage(candidate.id)
                      this.packSelectionRevision_++
                    } catch (error) {
                      this.getUIContext().getPromptAction().showToast({ message: (error as Error).message })
                    }
                  }
                })
              Column({ space: 3 }) {
                Text(candidate.title).fontSize(13).fontColor(this.theme.textPrimary).width('100%')
                Text(candidate.root + (candidate.gameDir ? ' · ' + candidate.gameDir : ''))
                  .fontSize(11).fontColor(this.theme.textSecondary).width('100%')
              }.layoutWeight(1)
            }.width('100%').constraintSize({ minHeight: 48 })
          }, (candidate: ModpackPackageCandidate): string => candidate.id)
        } else {
        Text('可选内容 · 已选 ' + this.packOptionCount_() + ' 项')
          .fontSize(13).fontWeight(600).fontColor(this.theme.textPrimary)
        ForEach(this.modpackAdapter_()?.optionalFiles() ?? [], (file: ModpackFile) => {
          Row({ space: 8 }) {
            Checkbox({ name: modpackFileKey(file) })
              .select(this.modpackAdapter_()?.optionalSelected(file) ?? false)
              .onChange((selected: boolean): void => {
                this.modpackAdapter_()?.setOptionalSelected(file, selected); this.packSelectionRevision_++
              })
            Text(file.fileNameHint ?? file.path).fontSize(13).layoutWeight(1).fontColor(this.theme.textPrimary)
            Text(formatBytes(file.size)).fontSize(11).fontColor(this.theme.textSecondary)
          }.width('100%').constraintSize({ minHeight: 44 })
        }, (file: ModpackFile): string => modpackFileKey(file))
        Text('未选择的可选文件不会下载；必需内容不可用时会保留缺失清单。')
          .fontSize(12).fontColor(this.theme.textSecondary)
        }
      }
      if (this.view.missingCount > 0) {
        Text('已有实例 · ' + this.view.missingCount + ' 项待补齐').fontSize(13).fontColor(this.theme.warningText).width('100%')
      }
      this.StageGroup_('整合包准备')
      this.StageGroup_('基础游戏')
      this.StageGroup_('整合包内容')
      this.StageGroup_('安装与交付')
      if (this.view.stages.length === 0 && !this.view.restored) {
        Text(this.view.currentLabel || stateLabel(this.view.state)).fontSize(13).fontColor(this.theme.textSecondary).width('100%')
      }
      if (this.view.state === UnifiedTaskState.ERROR && this.view.errorMessage.length > 0) {
        Text(this.view.errorMessage)
          .fontSize(12)
          .fontColor(this.theme.errorText)
          .width('100%')
          .margin({ top: 4 })
      }
      ForEach(this.packIssues_(), (line: string) => {
        Text(line).fontSize(12).fontColor(this.theme.warningText).width('100%')
      })
      Text('整合包使用独立实例。暂停后可在下载管理恢复，补齐会保留配置和存档。')
        .fontSize(11)
        .fontColor(this.theme.textHint)
        .width('100%')
        .margin({ top: 6 })
    }
    .width('100%')
    .padding(14)
    .backgroundColor(this.theme.bgCard)
    .borderRadius(this.theme.cardRadius)
  }

  @Builder
  ResourceFilesPanel_() {
    Column({ space: 8 }) {
      Row() {
        Text('·  文件进度 (' + this.view.filesDone + ' / ' + this.view.filesTotal + ')')
          .fontSize(13)
          .fontWeight(600)
          .fontColor(this.view.state === UnifiedTaskState.ERROR || this.view.state === UnifiedTaskState.ABORTED
            ? this.theme.errorText : this.theme.textPrimary)
          .layoutWeight(1)
        Text(this.view.durationMs > 0 ? '耗时 ' + this.formatDurationLong_(this.view.durationMs) : '')
          .fontSize(11)
          .fontColor(this.theme.textHint)
      }
      .width('100%')
      .padding({ left: 4, right: 4, bottom: 2 })

      // 稳定 key（文件名+序号），进度原地更新交给 ModFileRowComp 的 @ObjectLink。
      ForEach(this.modFileEntries_(), (entry: ResourceFileEntry, idx: number) => {
        ModFileRowComp({ view: this.view, entry: entry, idx: idx, theme: this.theme })
      }, (entry: ResourceFileEntry, idx: number) => entry.filename + ':' + idx)
    }
    .width('100%')
  }

  // ============================================================
  //  Hero Card
  // ============================================================

  @Builder
  DetailHeroCard_() {
    Column({ space: 12 }) {
      Stack() {
        Progress({
          value: Math.max(0, Math.min(this.view.progress, 100)),
          total: 100,
          type: ProgressType.Ring,
        })
          .width(140).height(140)
          .style({ strokeWidth: 12, scaleCount: 0, scaleWidth: 0 })
          .color(this.heroRingColor_(this.view))
          .backgroundColor(this.heroRingBg_(this.view))

        if (this.isHeroError_(this.view)) {
          Column({ space: 4 }) {
            AppIcon({ name: AppIconName.Close, iconSize: 36, color: this.theme.errorText })
            // 取消沿用终态卡布局和重试入口，但必须与业务ABORTED事实使用一致文案。
            Text(this.view.state === UnifiedTaskState.ABORTED ? stateLabel(this.view.state) :
              (this.isModFileSave_(this.view) ? '保存失败' : '下载失败'))
              .fontSize(12)
              .fontWeight(600)
              .fontColor(this.theme.errorText)
          }
          .alignItems(HorizontalAlign.Center)
        } else {
          Column({ space: 4 }) {
            Text(this.view.requiresConfirmation ? '待选择' : this.view.restored ? (this.view.canResume ? '待恢复' : '待补齐')
              : this.view.progressPending ? (this.view.state === UnifiedTaskState.PAUSED ? '已暂停' : '准备中') : Math.round(this.view.progress) + '%')
              .fontSize(this.view.progressPending || this.view.restored ? 21 : 34)
              .fontWeight(700)
              .fontColor(this.heroRingColor_(this.view, true))
            Text(stateLabel(this.view.state))
              .fontSize(11)
              .fontWeight(500)
              .fontColor(this.theme.textSecondary)
          }
          .alignItems(HorizontalAlign.Center)
        }
      }
      .width(140).height(140)

      Text(this.heroTitleText_(this.view))
        .fontSize(16)
        .fontWeight(600)
        .fontColor(this.isHeroError_(this.view) ? this.theme.errorText : this.theme.textPrimary)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Center)

      // 进度较慢时无需滚动到底部找运行行。准备、最后几个文件、覆盖及提交都使用原任务实时说明。
      Text(this.view.category === TaskCategory.MODPACK && isActiveState(this.view.state) && this.view.currentLabel
        ? this.view.currentLabel : this.view.subtitle)
        .id('task-detail-current-status')
        .fontSize(12)
        .fontColor(this.theme.textHint)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Center)
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 24, bottom: 22 })
    .backgroundColor(this.heroCardBg_(this.view))
    .borderRadius(20)
    .alignItems(HorizontalAlign.Center)
  }

  private heroTitleText_(v: UnifiedTaskView): string {
    // 保留任务名并明确用户取消；不能把沿用的终态操作分组误解为ERROR。
    if (v.state === UnifiedTaskState.ABORTED) return stateLabel(v.state) + ' ' + v.title
    if (this.isHeroError_(v)) return v.title
    // 另存保留资源配色与文件进度，实际阶段及成功结论由另存适配器提供。
    if (this.isModFileSave_(v)) return v.currentLabel || stateLabel(v.state)
    // 此卡只承担电脑依赖准备，不能套用安装器“安装完成”或宣称整包已保存。
    if (v.category === TaskCategory.GAME_EXPORT) {
      return (v.state === UnifiedTaskState.DONE ? '电脑文件准备完成' : stateLabel(v.state)) + ' · ' + v.title
    }
    // 更新适配器只承担下载/校验，不能沿用其他安装器的“安装完成”措辞。
    // 系统覆盖安装的成功以独立更新活动的新进程确认结论为准。
    if (v.category === TaskCategory.APP_UPDATE) {
      return (v.state === UnifiedTaskState.DONE ? '下载并校验完成' : stateLabel(v.state)) + ' · ' + v.title
    }
    if (v.requiresConfirmation) return '等待选择 · ' + v.title
    if (v.state === UnifiedTaskState.DONE && v.missingCount > 0) return '已安装，仍有缺件 · ' + v.title
    if (v.state === UnifiedTaskState.DONE) return '安装完成 ' + v.title
    if (v.state === UnifiedTaskState.PAUSED) return '已暂停 ' + v.title
    if (v.state === UnifiedTaskState.WAITING) return '排队中 ' + v.title
    return '正在安装 ' + v.title
  }

  /** 单文件保存沿用真实资源展示分类，通过资源管理活动区分于实例安装。 */
  private isModFileSave_(v: UnifiedTaskView): boolean {
    return v.activityCategory === ActivityCategory.RESOURCE_MANAGE && (v.category === TaskCategory.MOD
      || v.category === TaskCategory.SHADER || v.category === TaskCategory.RESOURCE_PACK)
  }

  private isHeroError_(v: UnifiedTaskView): boolean {
    // 仅作为终态布局/动作分组，重试、移除仍沿原条件；取消的显示与真正错误分开。
    return v.state === UnifiedTaskState.ERROR || v.state === UnifiedTaskState.ABORTED
  }

  private heroCardBg_(v: UnifiedTaskView): ResourceColor {
    if (this.isHeroError_(v)) return this.theme.errorBg
    return this.theme.bgCard
  }

  /** 环形进度保留状态/类别填充；其内部数字另请求可读前景，避免深色下借用填充色。 */
  private heroRingColor_(v: UnifiedTaskView, foreground: boolean = false): ResourceColor {
    if (v.state === UnifiedTaskState.DONE)   return foreground ? this.theme.successText : this.theme.success
    if (this.isHeroError_(v))                return foreground ? this.theme.errorText : this.theme.error
    if (v.state === UnifiedTaskState.PAUSED || v.state === UnifiedTaskState.WAITING) return foreground ? this.theme.warningText : this.theme.warning
    if (v.category === TaskCategory.MC_VERSION)    return this.theme.taskMcBlue
    if (v.category === TaskCategory.MOD)           return this.theme.taskModPurple
    if (v.category === TaskCategory.SHADER)        return this.theme.taskShaderIndigo
    if (v.category === TaskCategory.RESOURCE_PACK) return this.theme.taskRpackPink
    if (v.category === TaskCategory.DATAPACK)      return this.theme.taskDatapackTeal
    if (v.category === TaskCategory.MODPACK)       return this.theme.taskModpackOrange
    if (v.category === TaskCategory.JDK)           return this.theme.taskJdkRedOrange
    return foreground ? this.theme.actionText : this.theme.actionPrimary
  }

  private heroRingBg_(v: UnifiedTaskView): ResourceColor {
    if (this.isHeroError_(v)) return this.theme.errorBg
    return this.theme.divider
  }

  // ============================================================
  //  Stats Row
  // ============================================================

  //
  // ⚠️ 内联渲染（2026-07-03 修复「详情页速度/已下载/剩余卡死」）：
  //   三个 stat cell 必须直接在本 @Builder 里读 this.view.* 后渲染 Text，
  //   不能再抽成 DetailStatCell_(value: string, ...) 那样把**已算好的字符串**当
  //   【值类型基本参数】传给子 @Builder —— ArkUI V1 对 @Builder 的值类型基本参数
  //   不建立依赖追踪，this.view.speedBps/bytesDone/etaSeconds 变化时子 @Builder 的
  //   Text 不会刷新，于是"进度条（直接读 this.view.progress / 各自 @ObjectLink 的
  //   阶段行）照常推进，但速度/已下载/剩余卡死"。直接读 this.view.* 的 Text 才是
  //   响应式的。同一坑在 HomeTab/DownloadTab 也靠内联规避（见其注释）。
  //
  @Builder
  DetailStatsRow_() {
    Row() {
      // ---- 已下载 ----
      Column({ space: 4 }) {
        // 本地安装仍会产生新文件。传输量此时已经到顶，用实际校验结果与上方阶段计数相互补充。
        Text(isModpackPublishing(this.view) ? formatBytes(this.view.verifiedBytes)
          : this.view.phaseWeighted && this.view.plannedBytes > 0
          ? formatBytes(this.view.processedBytes) + ' / ' + formatBytes(this.view.plannedBytes)
          : (this.view.bytesTotal > 0 ? formatBytes(this.view.bytesDone) + ' / ' + formatBytes(this.view.bytesTotal)
            : (this.view.bytesDone > 0 ? formatBytes(this.view.bytesDone) : '—')))
          .fontSize(15)
          .fontWeight(700)
          .fontColor(this.theme.textPrimary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        // 版本工作量含本地校验。接收量只在原生传输回执中累计，两者不能混作同一指标。
        Text(isModpackPublishing(this.view) ? '已校验大小'
          : this.view.phaseWeighted ? (this.view.progressEstimated ? '已处理（估算）' : '已处理') : '已下载')
          .fontSize(11)
          .fontColor(this.theme.textHint)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Center)

      // ---- 速度 / 错误 ----
      Column({ space: 4 }) {
        // 内联读取仍保持ArkUI对view的依赖；ABORTED显示状态，不借用旧错误分类。
        Text(this.view.state === UnifiedTaskState.ABORTED ? stateLabel(this.view.state) : this.isHeroError_(this.view)
          ? (this.view.errorKind.length > 0 ? this.view.errorKind : '失败')
          : isModpackPublishing(this.view) ? this.view.verifiedFiles.toString()
          : (this.view.speedBps > 0 ? formatSpeed(this.view.speedBps) : '—'))
          .fontSize(15)
          .fontWeight(700)
          .fontColor(this.isHeroError_(this.view) ? this.theme.errorText : this.theme.actionText)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.view.state === UnifiedTaskState.ABORTED ? '状态' : this.isHeroError_(this.view) ? '错误'
          : isModpackPublishing(this.view) ? '已校验文件' : '速度')
          .fontSize(11)
          .fontColor(this.theme.textHint)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Center)

      // ---- 耗时 / 剩余 ----
      Column({ space: 4 }) {
        // 多阶段安装没有可信的整包 ETA 时显示实际耗时，避免在慢文件和刷盘阶段一直显示空白。
        Text((this.isHeroError_(this.view) || this.view.state === UnifiedTaskState.DONE ||
          (this.view.category === TaskCategory.MODPACK && this.view.etaSeconds < 0))
          ? (this.view.durationMs > 0 ? this.formatDurationLong_(this.view.durationMs) : '—')
          : (this.view.etaSeconds >= 0 ? '~ ' + formatEta(this.view.etaSeconds) : '—'))
          .fontSize(15)
          .fontWeight(700)
          .fontColor((this.isHeroError_(this.view) || this.view.state === UnifiedTaskState.DONE)
            ? this.theme.textPrimary : this.theme.successText)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text((this.isHeroError_(this.view) || this.view.state === UnifiedTaskState.DONE ||
          (this.view.category === TaskCategory.MODPACK && this.view.etaSeconds < 0)) ? '耗时' : '剩余')
          .fontSize(11)
          .fontColor(this.theme.textHint)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Center)
    }
    .width('100%')
    .padding({ left: 4, right: 4 })
  }

  // ============================================================
  //  Action Bar
  // ============================================================

  @Builder
  DetailActionBar_() {
    Row({ space: 12 }) {
      if (this.view.cancelling) {
        // 收尾期间仍能离开详情，不能再次发起暂停、重试或取消。
        Text('正在取消，等待写入结束').fontSize(14).fontColor(this.theme.textSecondary)
      } else if (this.view.requiresConfirmation) {
        this.PrimaryActionBtn_(AppIconName.ArrowDown, '安装所选内容',
          this.theme.textOnPrimary, this.theme.actionPrimary, () => { this.onControl(this.view, 'confirm') })
        if (this.view.canCancel) {
          this.SecondaryCircleBtn_(AppIconName.Close, this.theme.errorText,
            this.theme.errorBg, () => { this.onControl(this.view, 'cancel') })
        } else if (this.isHeroError_(this.view)) {
          this.SecondaryCircleBtn_(AppIconName.Trash, this.theme.textHint, this.theme.bgCard, () => { this.onRemove(this.view) })
        }
      } else if (this.view.state === UnifiedTaskState.DONE && this.view.missingCount > 0 && this.view.canRetry) {
        this.PrimaryActionBtn_(AppIconName.Refresh, '仅补齐原实例缺失内容', this.theme.textOnPrimary, this.theme.actionPrimary,
          () => { this.onControl(this.view, 'retry') })
        this.SecondaryCircleBtn_(AppIconName.Trash, this.theme.textHint, this.theme.bgCard, () => { this.onRemove(this.view) })
      } else if (this.view.state === UnifiedTaskState.DONE) {
        this.PrimaryActionBtn_(AppIconName.Check, '完成',
          this.theme.textOnPrimary, this.theme.actionPrimary,
          () => this.onBack())
      } else if (this.isHeroError_(this.view)) {
        if (this.view.canRecoverExternally) {
          this.PrimaryActionBtn_(AppIconName.Refresh, this.view.category === TaskCategory.GAME_EXPORT ? '重新检查导出' : '重新检查应用更新',
            this.theme.textOnPrimary, this.theme.actionPrimary, () => { this.onExternalRecovery() })
        } else if (this.view.canRetry) {
          this.PrimaryActionBtn_(AppIconName.Refresh, '重试',
            this.theme.textOnPrimary, this.theme.actionPrimary,
            () => { this.onControl(this.view, 'retry') })
        } else {
          this.PrimaryActionBtn_(AppIconName.Back, '返回列表',
            this.theme.textSecondary, this.theme.bgCard, () => this.onBack())
        }
        this.SecondaryCircleBtn_(AppIconName.Trash, this.theme.textHint,
          this.theme.bgCard, () => { this.onRemove(this.view) })
      } else if (this.view.canResume) {
        this.PrimaryActionBtn_(AppIconName.Play, '继续下载',
          this.theme.textOnPrimary, this.theme.actionPrimary,
          () => { this.onControl(this.view, 'resume') })
        if (this.view.restored) {
          this.SecondaryCircleBtn_(AppIconName.Trash, this.theme.textHint, this.theme.bgCard, () => { this.onRemove(this.view) })
        } else {
          this.SecondaryCircleBtn_(AppIconName.Close, this.theme.errorText,
            this.theme.errorBg, () => { this.onControl(this.view, 'cancel') })
        }
      } else if (this.view.canPause && isActiveState(this.view.state)) {
        this.PrimaryActionBtn_(AppIconName.Close, '取消下载',
          this.theme.errorText, this.theme.errorBg,
          () => { this.onControl(this.view, 'cancel') })
        this.SecondaryCircleBtn_(AppIconName.Pause, this.theme.textSecondary,
          this.theme.bgCard, () => { this.onControl(this.view, 'pause') })
      } else if (this.view.canCancel) {
        this.PrimaryActionBtn_(AppIconName.Close, this.isModFileSave_(this.view) ? '取消保存' : '取消下载',
          this.theme.errorText, this.theme.errorBg,
          () => { this.onControl(this.view, 'cancel') })
      } else {
        this.PrimaryActionBtn_(AppIconName.Back, '返回列表',
          this.theme.textSecondary, this.theme.bgCard, () => this.onBack())
      }
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 12, bottom: Math.max(16, this.bottomSafeHeight) })
    .backgroundColor(this.theme.bgPrimary)
  }

  @Builder
  PrimaryActionBtn_(icon: AppIconName, label: string, fgColor: ResourceColor,
                    bgColor: ResourceColor, handler: () => void) {
    Row({ space: 8 }) {
      AppIcon({ name: icon, iconSize: 16, color: fgColor })
      Text(label)
        .fontSize(15)
        .fontWeight(600)
        .fontColor(fgColor)
    }
    .layoutWeight(1)
    .height(46)
    .borderRadius(23)
    .backgroundColor(bgColor)
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    // 主操作与圆形副操作都提供独立的业务控件 ID，读屏和自动化可直接定位整个点击区。
    .id('task-detail-primary-' + icon)
    .accessibilityText(label)
    .onClick((): void => { handler() })
  }

  @Builder
  SecondaryCircleBtn_(icon: AppIconName, fgColor: ResourceColor,
                      bgColor: ResourceColor, handler: () => void) {
    // 页脚取消/暂停/移除保留原handler与危险色，只统一普通按钮和明确的读屏语义。
    AppRoundIconButton({ name: icon, theme: this.theme, color: fgColor, containerBg: bgColor,
      visualDiameter: 46, accessibilityLabel: icon === AppIconName.Close ? '取消任务' :
        icon === AppIconName.Pause ? '暂停任务' : '移除任务记录',
      actionEnabled: icon === AppIconName.Close ? (this.view.requiresConfirmation || this.view.canResume || this.view.canCancel) :
        icon === AppIconName.Pause ? (this.view.canPause && isActiveState(this.view.state)) : (this.isHeroError_(this.view) || this.view.resumableInstall),
      controlId: 'task-detail-action-' + icon, onAction: handler })
  }

  /** 保留原正文的父组件状态与业务回调；具名content只转调此真正@Builder，避免this漂移。 */
  @Builder
  private ImmersiveTitleContent1_() {

      Scroll() {
        Column({ space: 14 }) {
          this.DetailHeroCard_()
          this.DetailStatsRow_()
          if (this.view.category === TaskCategory.MC_VERSION) {
            this.McPhaseListPanel_()
          } else if (this.view.category === TaskCategory.JDK) {
            this.JdkPhaseListPanel_()
          } else if (this.view.category === TaskCategory.MODPACK) {
            this.ModpackInfoPanel_()
          } else if (this.view.category === TaskCategory.GAME_EXPORT) {
            // 没有普通资源安装器的文件模型；显示真实当前文件/阶段和无分母的校验计数。
            Text(this.view.currentLabel || '等待准备电脑文件').fontSize(14).fontColor(this.theme.textPrimary)
              .width('100%').maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(this.exportPreparedCount_()).fontSize(13).fontColor(this.theme.textSecondary).width('100%')
          } else if (this.view.category === TaskCategory.APP_UPDATE) {
            // 更新下载没有 ResourceFileProvider，不能强转普通模组适配器。
            Text(this.view.currentLabel || '等待安装包下载').fontSize(14).fontColor(this.theme.textPrimary).width('100%')
            Text('此任务仅负责下载和校验安装包。授权、签名与安装结果保存在关联的应用更新活动中；失败后可从检查更新重新开始。')
              .fontSize(13).lineHeight(21).fontColor(this.theme.textSecondary).width('100%')
          } else {
            this.ResourceFilesPanel_()
            // 保存阶段错误可能发生在正文下载之后，保留目标核对或重新选址的原因。
            if (this.isModFileSave_(this.view) && this.view.state === UnifiedTaskState.ERROR && this.view.errorMessage.length > 0) {
              Text(this.view.errorMessage).fontSize(13).lineHeight(21).fontColor(this.theme.errorText).width('100%')
            }
          }
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 16 })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
      this.DetailActionBar_()

      }
}
