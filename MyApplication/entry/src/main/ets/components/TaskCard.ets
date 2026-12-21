/**
 * 呈现颜色遵循父层主题快照：操作文字与焦点独立于按钮填充，状态小字独立于进度填充。
 * 本域不读取主题偏好，不改变原事件、任务或账户生命周期；资源类别与第三方品牌保持独立。
 */
/**
 * TaskCard.ets — 统一任务列表卡片（v6.5 2026-05-22）
 *
 * 七种任务分类（MC / Mod / Shader / RPack / Datapack / Modpack / JDK）共用
 * 同一份卡片结构，差异仅在徽章色 + 图标 + 进度条颜色。
 *
 * 设计稿：docs/design/download-page-redesign/10_download_tasks_sheet.png
 *
 * 视觉结构：
 *   ┌──────────────────────────────────────┐
 *   │ [44]   Title                  [⏸][✕] │
 *   │        subtitle                       │
 *   │        ●●●○○○○○○○                 68% │  ← progress bar + percent
 *   │        ↓ 4.2 MB/s · ~20s              │  ← meta row
 *   └──────────────────────────────────────┘
 */

import { AppRoundIconButton } from './AppRoundIconButton';
import {
  UnifiedTaskView, UnifiedTaskState, TaskCategory, stateLabel, isModpackPublishing,
} from 'feature_core';
import { ThemeColors } from 'commons';
import { AppIconName } from 'commons';
import { AppIcon } from './AppIcon';
import { VersionBlockIcon } from './VersionBlockIcon';
import { loaderKeyFromRaw, resolveInstalledVersionCategory, versionCategoryForLoader } from './LoaderCatalog';
import { VersionCategory } from 'mods';
import { taskCategoryIcon } from '../components/ResourceIcons';
import { formatBytes, formatEta, formatSpeed } from 'commons';

@Component
export struct TaskCard {
  @ObjectLink view: UnifiedTaskView
  @Prop theme: ThemeColors = {} as ThemeColors
  /** 远程图标加载失败 → 回退到分类图标（避免透明图标露出底下兜底图标） */
  @State private iconErr: boolean = false

  /** 卡片整体点击 → 进 detail subview */
  onTap: () => void = () => {}
  /** 暂停 / 恢复 / 取消 / 重试 / 移除（终态） */
  onPause: () => void = () => {}
  onResume: () => void = () => {}
  onCancel: () => void = () => {}
  onRetry: () => void = () => {}
  /** 外部恢复是完整业务入口，不调用并不存在的adapter内部retry。 */
  onExternalRecovery: () => void = () => {}
  onRemove: () => void = () => {}

  // ============================================================
  //  分类 → 颜色 / 图标
  // ============================================================

  private categoryColor(): ResourceColor {
    switch (this.view.category) {
      case TaskCategory.MC_VERSION:    return this.theme.taskMcBlue
      case TaskCategory.MOD:           return this.theme.taskModPurple
      case TaskCategory.SHADER:        return this.theme.taskShaderIndigo
      case TaskCategory.RESOURCE_PACK: return this.theme.taskRpackPink
      case TaskCategory.DATAPACK:      return this.theme.taskDatapackTeal
      case TaskCategory.MODPACK:       return this.theme.taskModpackOrange
      case TaskCategory.JDK:           return this.theme.taskJdkRedOrange
      default:                          return this.theme.actionText
    }
  }

  private categoryBg(): ResourceColor {
    switch (this.view.category) {
      case TaskCategory.MC_VERSION:    return this.theme.taskMcBg
      case TaskCategory.MOD:           return this.theme.taskModBg
      case TaskCategory.SHADER:        return this.theme.taskShaderBg
      case TaskCategory.RESOURCE_PACK: return this.theme.taskRpackBg
      case TaskCategory.DATAPACK:      return this.theme.taskDatapackBg
      case TaskCategory.MODPACK:       return this.theme.taskModpackBg
      case TaskCategory.JDK:           return this.theme.taskJdkBg
      default:                          return this.theme.primaryLight
    }
  }

  // 2026-05-22：TaskCategory → AppIconName 已迁出到 components/ResourceIcons.taskCategoryIcon。
  // 下面 build() 里遇到 MC_VERSION 会优先用 VersionBlockIcon（PNG 方块），
  // 只有非 MC_VERSION 任务才走 taskCategoryIcon 这条路。

  /** 下载尚未落盘或实例后来已删除时，图标仍对应这条任务自己的游戏与加载器。 */
  private versionIconCategory_(): VersionCategory {
    if (this.view.activityLoaderType.length > 0) {
      return versionCategoryForLoader(loaderKeyFromRaw(this.view.activityLoaderType), this.view.activityGameVersion);
    }
    // 通用修复沿用其已装实例；该任务没有单独指定要安装的加载器。
    return this.view.activityMcDir
      ? resolveInstalledVersionCategory(this.view.activityMcDir, this.view.title)
      : 'release';
  }

  // ============================================================
  //  状态 → 颜色 / 图标
  // ============================================================

  private isWaiting(): boolean { return this.view.state === UnifiedTaskState.WAITING }
  private isActive(): boolean {
    let s = this.view.state
    return s === UnifiedTaskState.PREPARING || s === UnifiedTaskState.DOWNLOADING
        || s === UnifiedTaskState.EXTRACTING || s === UnifiedTaskState.VERIFYING
  }
  private isPaused(): boolean { return this.view.state === UnifiedTaskState.PAUSED }
  private isDone(): boolean { return this.view.state === UnifiedTaskState.DONE }
  private isError(): boolean {
    // 失败/取消继续共用重试、移除等终态操作；这个分组不能直接作为“失败”文案判据。
    return this.view.state === UnifiedTaskState.ERROR || this.view.state === UnifiedTaskState.ABORTED
  }

  /** 进度条主色（活跃时用分类色；暂停 warning；终态对应色） */
  private progressColor(): ResourceColor {
    if (this.isDone()) return this.theme.success
    if (this.isError()) return this.theme.error
    if (this.isPaused() || this.isWaiting()) return this.theme.warning
    return this.categoryColor()
  }

  private progressBgColor(): ResourceColor {
    if (this.isWaiting()) return this.theme.bgInput
    return this.theme.divider
  }

  /** 状态行图标（"↓ 下载中"前面那个） */
  private statusIcon(): AppIconName {
    if (this.isDone())   return AppIconName.CheckCircle
    // 取消是明确的ABORTED事实，不能继续借用异常图标误报下载错误。
    if (this.view.state === UnifiedTaskState.ABORTED) return AppIconName.Close
    if (this.isError())  return AppIconName.Error
    if (this.isPaused()) return AppIconName.Pause
    if (this.isWaiting())return AppIconName.Hourglass
    if (this.view.state === UnifiedTaskState.EXTRACTING) return AppIconName.DataPack
    if (this.view.state === UnifiedTaskState.VERIFYING)  return AppIconName.Check
    return AppIconName.ArrowDown
  }

  private statusIconColor(): ResourceColor {
    if (this.isDone())   return this.theme.successText
    if (this.isError())  return this.theme.errorText
    if (this.isPaused() || this.isWaiting()) return this.theme.warningText
    return this.categoryColor()
  }

  // ============================================================
  //  状态文案
  // ============================================================

  /** 进度条右侧大百分比 / 等待编号 */
  private percentLabel(): string {
    if (this.view.restored) return this.view.canResume ? '待恢复' : '待补齐'
    if (this.isWaiting()) {
      return this.view.queuePosition > 0 ? '队列第 ' + this.view.queuePosition + ' 位' : '等待中'
    }
    if (this.view.requiresConfirmation) return '待选择'
    if (this.view.progressPending) return this.isPaused() ? '已暂停' : '准备中'
    return Math.round(this.view.progress) + '%'
  }

  /** meta 行左侧（"4.2 MB/s · ~20s · 阶段 3/6"） */
  private metaLeft(): string {
    if (this.view.cancelling) return '正在取消，等待写入结束'
    if (this.isWaiting())  return '待启动'
    if (this.view.requiresConfirmation) return '等待选择安装内容'
    if (this.view.missingCount > 0 && this.isDone()) return '已安装 · ' + this.view.missingCount + ' 项待补齐'
    if (this.isDone())     return '完成 · 用时 ' + this.formatDuration_(this.view.durationMs)
    // 持久活动已按aborted封账时，列表必须表达同一结局；不改原有终态动作资格。
    if (this.view.state === UnifiedTaskState.ABORTED) return stateLabel(this.view.state)
    if (this.isError())    return this.view.errorKind ? this.view.errorKind + ' · 失败' : '失败'

    let parts: string[] = []
    if (this.view.speedBps > 0 && this.isActive() && !this.isPaused()) {
      parts.push(formatSpeed(this.view.speedBps))
    }
    if (this.view.etaSeconds >= 0 && this.isActive() && !this.isPaused()) {
      parts.push('~ ' + formatEta(this.view.etaSeconds))
    }
    if (this.view.currentLabel.length > 0) {
      parts.push(this.view.currentLabel)
    }
    if (parts.length === 0) {
      // fallback
      parts.push(stateLabel(this.view.state))
    }
    return parts.join(' · ')
  }

  /** meta 行右侧（"195 / 285 MB"） */
  private metaRight(): string {
    if (this.isWaiting()) {
      return this.view.bytesTotal > 0 ? '~' + formatBytes(this.view.bytesTotal) : ''
    }
    if (this.view.restored) return ''
    // 交付阶段左侧显示本阶段计数，右侧只报已经校验的成果，不显示不断变大的相等分子分母。
    if (isModpackPublishing(this.view)) return '已校验 ' + formatBytes(this.view.verifiedBytes)
    if (this.view.phaseWeighted && this.view.plannedBytes > 0) {
      // 版本任务的累计处理量包含校验命中。活动分支完成时不清掉它的贡献。
      const prefix = this.view.progressEstimated ? '约 ' : ''
      return prefix + formatBytes(this.view.processedBytes) + ' / ' + formatBytes(this.view.plannedBytes)
    }
    if (this.view.bytesTotal > 0) {
      return formatBytes(this.view.bytesDone) + ' / ' + formatBytes(this.view.bytesTotal)
    }
    if (this.view.filesTotal > 0) {
      return this.view.filesDone + ' / ' + this.view.filesTotal + ' 文件'
    }
    return ''
  }

  private formatDuration_(ms: number): string {
    if (ms <= 0) return '—'
    let s = Math.round(ms / 1000)
    if (s < 60) return s + 's'
    let m = Math.floor(s / 60)
    let rem = s % 60
    return m + 'm ' + rem + 's'
  }

  // ============================================================
  //  build
  // ============================================================

  build() {
    Column({ space: 10 }) {
      // ============= top row：badge + title + actions =============
      Row({ space: 12 }) {
        // 分类徽章：
        //   - MC_VERSION 任务有实例名时按实际任务身份选择方块或加载器图标。
        //     与版本列表 / 版本详情 / 主页英雄卡保持同一套视觉
        //   - 其他类别 → AppIcon（SymbolGlyph 照旧）
        //   - MC_VERSION 但 view.title 为空 → 兑底走 AppIcon。
        Stack() {
          // 远程项目图标（模组/资源）优先；为空或加载失败时回退分类图标。
          // 用 if/else 而非叠层，避免半透明 PNG 图标露出底下的兜底图标。
          if (this.view.iconUrl.length > 0 && !this.iconErr) {
            Image(this.view.iconUrl)
              .width(44).height(44)
              .objectFit(ImageFit.Cover)
              .draggable(false)
              .onError(() => { this.iconErr = true })
          } else if (this.view.category === TaskCategory.MC_VERSION && this.view.title.length > 0) {
            VersionBlockIcon({
              versionId: this.view.activityGameVersion,
              category: this.versionIconCategory_(),
              iconIdPrefix: 'task-version-icon-' + this.view.id,
              iconSize: 30,
              cornerRadius: 6,
            })
          } else {
            AppIcon({
              name: taskCategoryIcon(this.view.category),
              iconSize: 22,
              color: this.categoryColor(),
            })
          }
        }
        .width(44).height(44)
        .borderRadius(14)
        .clip(true)
        .backgroundColor(this.categoryBg())

        // 标题列
        Column({ space: 3 }) {
          Text(this.view.title)
            .fontSize(15)
            .fontWeight(600)
            .fontColor(this.theme.textPrimary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
          Text(this.view.subtitle)
            .fontSize(11)
            .fontWeight(500)
            .fontColor(this.theme.textSecondary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        // 操作按钮组
        this.ActionGroup()
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // ============= progress row（隐藏：仅 done/error 不显示） =============
      if (!this.isDone() && !this.isError()) {
        Row({ space: 10 }) {
          Progress({
            value: Math.max(0, Math.min(this.view.progress, 100)),
            total: 100,
            type: ProgressType.Linear,
          })
            .layoutWeight(1)
            .height(6)
            .color(this.progressColor())
            .backgroundColor(this.progressBgColor())

          Text(this.percentLabel())
            .fontSize(this.isWaiting() ? 11 : 12)
            .fontWeight(this.isWaiting() ? 600 : 700)
            .fontColor(this.isWaiting() ? this.theme.warningText : this.theme.textPrimary)
            .maxLines(1)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }

      // ============= meta row =============
      Row() {
        Row({ space: 6 }) {
          AppIcon({
            name: this.statusIcon(),
            iconSize: 12,
            color: this.statusIconColor(),
          })
          Text(this.metaLeft())
            .fontSize(11)
            .fontWeight(500)
            .fontColor(this.isError() ? this.theme.errorText : this.theme.textSecondary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)

        if (this.metaRight().length > 0) {
          Text(this.metaRight())
            .fontSize(11)
            .fontWeight(500)
            .fontColor(this.theme.textHint)
            .maxLines(1)
            .margin({ left: 8 })
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(14)
    .backgroundColor(this.theme.bgCard)
    .borderRadius(16)
    .onClick(() => { if (this.view.canViewDetail) this.onTap() })
  }

  @Builder
  ActionGroup() {
    Row({ space: 6 }) {
      // 主操作（pause / resume / retry）
      if (this.view.canPause && !this.view.cancelling && this.isActive()) {
        this.IconButton(AppIconName.Pause, this.theme.bgInput, this.theme.textSecondary, () => this.onPause())
      } else if (this.view.canResume) {
        this.IconButton(AppIconName.Play, this.theme.primaryLight, this.theme.actionText, () => this.onResume())
      } else if (this.view.canRecoverExternally) {
        this.IconButton(AppIconName.Refresh, this.theme.primaryLight, this.theme.actionText, () => this.onExternalRecovery())
      } else if (this.view.canRetry) {
        this.IconButton(AppIconName.Refresh, this.theme.primaryLight, this.theme.actionText, () => this.onRetry())
      }

      // 副操作：取消（活跃 / 暂停）或 移除（终态）
      if (this.view.canCancel && !this.view.cancelling) {
        this.IconButton(AppIconName.Close, this.theme.errorBg, this.theme.errorText, () => this.onCancel())
      } else if (this.view.restored || this.isDone() || this.isError()) {
        this.IconButton(AppIconName.Trash, this.theme.bgInput, this.theme.textHint, () => this.onRemove())
      }
    }
    .alignItems(VerticalAlign.Center)
  }

  /** 读屏明确业务意图；X仍是取消任务，绝不改为关闭面板或退出下载。 */
  private taskActionLabel_(icon: AppIconName): string {
    if (icon === AppIconName.Close) return '取消任务';
    if (icon === AppIconName.Trash) return '移除任务记录';
    if (icon === AppIconName.Pause) return '暂停任务';
    if (icon === AppIconName.Play) return '继续任务';
    return this.view.canRecoverExternally ? '打开任务恢复入口' : '重试任务';
  }

  /** 与原ActionGroup分支共用实时能力，迟到激活不能执行已失效的操作。 */
  private taskActionEnabled_(icon: AppIconName): boolean {
    if (icon === AppIconName.Close) return this.view.canCancel;
    if (icon === AppIconName.Trash) return this.view.restored || this.isDone() || this.isError();
    if (icon === AppIconName.Pause) return this.view.canPause && this.isActive();
    if (icon === AppIconName.Play) return this.view.canResume;
    return this.view.canRecoverExternally || this.view.canRetry;
  }

  @Builder
  IconButton(icon: AppIconName, bgColor: ResourceColor, iconColor: ResourceColor, onClick: () => void) {
    // 正文操作如实回退普通样式，34vp视觉保持；44vp命中压缩的是标题留白而非按钮热区。
    AppRoundIconButton({ name: icon, theme: this.theme, color: iconColor, containerBg: bgColor,
      visualDiameter: 34, accessibilityLabel: this.taskActionLabel_(icon),
      actionEnabled: this.taskActionEnabled_(icon), controlId: 'task-card-action-' + this.view.id + '-' + icon,
      onAction: onClick })
  }
}
