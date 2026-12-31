/**
 * 更新状态徽章的小字和勾号使用成功前景色，与 successBg 成对适配明暗；版本筛选、
 * 发布记录及外跳流程不变，实色筛选按钮继续使用填充色与反色文字。
 */
import { applyNativeTheme } from '../components/AppTheme';
import { LauncherSkillBus, SkillFields } from '../launcherskill/LauncherSkillBus';
import { ProductBuildProfile } from 'entry/ProductBuildProfile';
import { DistributionPolicy } from 'commons';
/**
 * ChangelogPage.ets — 更新日志页
 *
 * 入口：关于页「更新日志」行、更新弹窗的「查看完整更新日志」。
 *
 * 数据：`ChangelogService`（update HAR）——内存 → 磁盘缓存 → 随包 rawfile 快照，
 * 后台带 ETag 拉一次远程，有新内容经 `onChangelogUpdated` 通知本页重刷。
 * 事实源与网页 /changelog、GitHub Release Note 同一份，见 AMCL-web/CHANGELOG-SPEC.md。
 *
 * 上架轨（DeviceProfile.isStoreTrack）：ChangelogService 不发任何请求，本页只读随包快照，
 * 并隐藏「在浏览器打开」与「前往下载」（更新由应用市场负责）。
 *
 * 主题 / 安全区 / 返回导航沿用其它 push 页（AboutPage / DownloadHistoryPage）的约定。
 *
 * 设计稿：Pencil `pencil-new.pen` 的「更新日志页 · 浅色 / 深色 / 有新版本」三屏。
 *
 * 创建日期：2026-08-08
 */

import { common, ConfigurationConstant, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ThemeColors, ThemeMode, resolveTheme, resolveIsDark } from 'commons';
import { APP_VERSION, APP_REPO_URL, CHANGELOG_PAGE_URL } from 'commons';
import { DeviceProfile } from 'commons';
import { AppIconName } from 'commons';
import { AppIcon } from '../components/AppIcon';
import { ImmersiveTitleScaffold } from '../components/ImmersiveTitleScaffold';
import { changelogTone } from '../components/SemanticColors';
import { PreferenceManager } from 'feature_system';
import {
  ChangelogService, ChangelogSnapshot, ChangelogRelease, ChangelogEntry,
  UpdateChecker, UpdateManifest, AppUpdatePolicy, noteTypeLabel, noteTypeRank,
  onChangelogUpdated, offChangelogUpdated,
} from 'update';

const TAG = 'ChangelogPage'

/** 筛选项：'' 表示全部。 */
interface FilterChip {
  type: string;
  label: string;
}

@Entry
@Component
struct ChangelogPage {
  @State theme: ThemeColors = resolveTheme(ThemeMode.SYSTEM, false)
  @StorageProp('topRectHeight') topSafeHeight: number = 0
  @StorageProp('bottomRectHeight') bottomSafeHeight: number = 0
  @StorageProp('currentColorMode') @Watch('onColorModeChange') currentColorMode: number = 0
  /** 同进程主题确认后重建本页快照；不触发业务重载、偏好写入或新的窗口订阅。 */
  @StorageProp('appThemeRevision') @Watch('onColorModeChange') private appThemeRevision: number = 0;

  @State private loading: boolean = true
  @State private releases: ChangelogRelease[] = []
  @State private source: string = ''
  @State private filter: string = ''
  @State private chips: FilterChip[] = []
  /** 已装 versionCode，用于「已是最新 / 有新版本」判定。 */
  @State private currentCode: number = 0
  /** 日志可先于放行或包含其他产品。可更新徽标只认当前产品、实际订阅核出的清单。 */
  @State private recommendation?: UpdateManifest = undefined;
  private requestGeneration: number = 0;

  private context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('uiAbilityContext')!
  private prefManager: PreferenceManager = new PreferenceManager(this.context)
  private storeTrack: boolean = DistributionPolicy.isStore()
  private onUpdated_: () => void = () => { this.reloadFromCache_() }

  /** 从与页面相同的发布记录分页，类别必须属于当前渠道返回的筛选项。 */
  private async skillAction_(method: string, args: SkillFields): Promise<SkillFields> {
    if (this.loading) return { 'state': 'initializing' };
    if (method === 'openLatestRelease') {
      if (this.storeTrack || (this.releases.length > 0 && !this.hasUpdate_())) return { 'state': 'unavailable', 'reason': 'noReleaseLink' };
      const opened = await this.openReleaseListOrUpdate_();
      return { 'state': opened ? 'needsUser' : 'failed', 'surface': 'browser' };
    }
    if (method !== 'readReleaseNotes') return { 'state': 'failed', 'reason': 'unknownOperation' };
    const filter = String(args['category'] ?? '');
    if (filter.length > 0 && !this.chips.some((chip: FilterChip): boolean => chip.type === filter)) {
      return { 'state': 'failed', 'reason': 'invalidCategory' };
    }
    const offset = Number(args['offset'] ?? 0);
    if (!Number.isSafeInteger(offset) || offset < 0) return { 'state': 'failed', 'reason': 'invalidOffset' };
    this.filter = filter;
    const releases = this.visibleReleases_();
    return { 'state': 'ready', 'source': this.sourceLabel_(), 'total': releases.length, 'offset': offset,
      'releases': releases.slice(offset,offset + 8).map((r: ChangelogRelease): SkillFields =>
        ({ 'version': r.versionName, 'preview': r.prerelease, 'entries': this.entriesOf_(r).map((e: ChangelogEntry): string => e.text) })) };
  }

  private bindSkill_(): void {
    LauncherSkillBus.bind('changelog', this, (method: string, args: SkillFields): Promise<SkillFields> => this.skillAction_(method,args), (): boolean => {
      const page = this.getUIContext().getRouter().getState().name;
      return page === 'ChangelogPage' || page === 'pages/ChangelogPage';
    });
  }

  aboutToAppear() {
    this.applyTheme_()
    this.currentCode = UpdateChecker.currentVersionCode()
    onChangelogUpdated(this.onUpdated_)
    this.load_()
    this.refreshRecommendation_()
  }

  private async refreshRecommendation_(): Promise<void> {
    const generation=++this.requestGeneration,channel=this.prefManager.appUpdateChannel;
    this.recommendation=undefined;
    if(this.storeTrack || !UpdateChecker.automaticAllowed()) return;
    try {
      const result=await UpdateChecker.checkForUpdate(undefined,ProductBuildProfile.product,channel);
      if (generation!==this.requestGeneration || channel!==this.prefManager.appUpdateChannel) return;
      if (result.ok && result.manifest && !UpdateChecker.isStableReturn(result.manifest)) this.recommendation=result.manifest;
    } catch (_) { /* 不可读取更新推荐时，日志本身仍可离线阅读。 */ }
  }

  aboutToDisappear() { LauncherSkillBus.unbind('changelog',this);
    this.requestGeneration++
    offChangelogUpdated(this.onUpdated_)
  }

  private applyTheme_(): void {
    let systemIsDark = (this.currentColorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK)
    let mode = this.prefManager.themeMode
    this.theme = resolveTheme(mode, resolveIsDark(mode, systemIsDark), this.prefManager.themeAccent)
    applyNativeTheme(this.theme);
  }

  onColorModeChange(): void {
    this.applyTheme_()
  }

  private async load_(): Promise<void> {
    let snapshot: ChangelogSnapshot = await ChangelogService.load()
    this.apply_(snapshot)
    this.loading = false
  }

  /** 后台远程刷新拿到新内容后重刷（ChangelogService 已把新快照放进进程内缓存）。 */
  private reloadFromCache_(): void {
    let snapshot = ChangelogService.peek()
    if (snapshot !== null) this.apply_(snapshot)
  }

  private apply_(snapshot: ChangelogSnapshot): void {
    this.releases = snapshot.releases
    this.source = snapshot.source
    this.chips = this.buildChips_(snapshot.releases)
    // 当前筛选在新数据里不存在了 → 回到全部，避免空白页
    if (this.filter.length > 0 && !this.chips.some((c: FilterChip) => c.type === this.filter)) {
      this.filter = ''
    }
  }

  /** 只为**实际出现过**的分类生成筛选 chip（避免出现点了永远空的分类）。 */
  private buildChips_(releases: ChangelogRelease[]): FilterChip[] {
    let present: string[] = []
    for (let r of releases) {
      for (let e of r.entries) {
        if (present.indexOf(e.type) < 0) present.push(e.type)
      }
    }
    present.sort((a: string, b: string) => noteTypeRank(a) - noteTypeRank(b))
    let out: FilterChip[] = [{ type: '', label: '全部' }]
    for (let t of present) out.push({ type: t, label: noteTypeLabel(t) })
    return out
  }

  private entriesOf_(release: ChangelogRelease): ChangelogEntry[] {
    if (this.filter.length === 0) return release.entries
    return release.entries.filter((e: ChangelogEntry) => e.type === this.filter)
  }

  private visibleReleases_(): ChangelogRelease[] {
    if (this.filter.length === 0) return this.releases
    return this.releases.filter((r: ChangelogRelease) => this.entriesOf_(r).length > 0)
  }

  private latestRelease_(): ChangelogRelease | null {
    const m=this.recommendation;
    if (!m || UpdateChecker.selectedChannel(m)!==this.prefManager.appUpdateChannel) return null;
    return this.releases.find((r: ChangelogRelease): boolean => r.tag===m.tag && r.versionCode===m.versionCode &&
      r.versionName===m.versionName && r.prerelease===(m.prerelease===true)) ?? null;
  }

  private latestVersionName_(): string {
    return this.recommendation ? UpdateChecker.targetLabel(this.recommendation) : '';
  }

  private hasUpdate_(): boolean {
    const m=this.recommendation;
    if (this.storeTrack || !m || !UpdateChecker.automaticAllowed() || this.currentCode<=0 ||
        UpdateChecker.selectedChannel(m)!==this.prefManager.appUpdateChannel) return false;
    return !UpdateChecker.isStableReturn(m) && UpdateChecker.canInstall(m,this.prefManager.appUpdateChannel);
  }

  /** 只打开真实推荐对应的标签；没有日志时仍提供公开发行列表。 */
  private openReleaseListOrUpdate_(): Promise<boolean> {
    const m=this.hasUpdate_()?this.recommendation:undefined;
    if (DistributionPolicy.isDesktopInstaller()) {
      return this.openUrl_(UpdateChecker.desktopDownloadPage(this.prefManager.appUpdateChannel,m));
    }
    return this.openUrl_(m ? APP_REPO_URL+'/releases/tag/'+encodeURIComponent(m.tag) : APP_REPO_URL+'/releases');
  }

  private safeToast_(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 2000 })
    } catch (e) { /* UI 实例已销毁，忽略 */ }
  }

  private async openUrl_(url: string): Promise<boolean> {
    // 更新日志在store仅本地阅读，所有二级动作/错误兜底均不得外跳网页。
    if (DistributionPolicy.isStore()) return false;
    try {
      let want: Want = {
        action: 'ohos.want.action.viewData',
        entities: ['entity.system.browsable'],
        uri: url,
      }
      await this.context.startAbility(want)
      return true
    } catch (e) {
      hilog.error(0x0000, TAG, 'openUrl failed: %{public}s', (e as Error).message)
      this.safeToast_('无法打开浏览器，请手动访问 ' + url)
      return false
    }
  }

  /** 数据来源说明：让「为什么没有最新版本」可自证，而不是让用户猜。 */
  private sourceLabel_(): string {
    if (this.storeTrack) return '随包数据'
    if (this.source === 'remote') return '已同步最新'
    if (this.source === 'cache') return '本地缓存'
    if (this.source === 'bundled') return '随包数据'
    return ''
  }

  /** 缓存路由再次显示时补取确认主题，只更新显示快照。 */
  onPageShow(): void { this.bindSkill_(); this.applyTheme_(); }

  build() {
    Column() {
    // 只迁移返回和获准的外跳入口；商店态继续不生成外跳菜单项，正文过滤与滚动保持原状态。
    ImmersiveTitleScaffold({ title: '更新日志', theme: this.theme, topSafeHeight: this.topSafeHeight,
      surfaceColor: this.theme.bgPrimary, showExternal: !this.storeTrack,
      onBack: (): void => { this.getUIContext().getRouter().back(); },
      onExternal: (): void => { this.openUrl_(CHANGELOG_PAGE_URL); },
      content: (): void => { this.ImmersiveTitleContent1_(); }
    })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.theme.bgPrimary)
  }

  @Builder
  EmptyState() {
    Column({ space: 14 }) {
      AppIcon({ name: AppIconName.EmptySad, iconSize: 48, color: this.theme.textHint })
      Text('暂无更新日志')
        .fontSize(16).fontWeight(600).fontColor(this.theme.textPrimary)
      Text(this.storeTrack
        ? '本版本未随包提供更新日志数据。'
        : '还没有取到更新日志数据，可能是网络暂时不可用。')
        .fontSize(13).fontColor(this.theme.textSecondary)
        .textAlign(TextAlign.Center)
      if (!this.storeTrack) {
        Button(DistributionPolicy.isDesktopInstaller() ? '去官网下载页' : '去 GitHub 查看')
          .type(ButtonType.Capsule).height(42)
          .fontSize(14).fontWeight(600)
          .backgroundColor(this.theme.primary).fontColor(this.theme.textOnPrimary)
          .onClick(() => { this.openReleaseListOrUpdate_() })
      }
    }
    .width('100%').layoutWeight(1)
    .padding({ left: 32, right: 32 })
    .justifyContent(FlexAlign.Center)
  }

  /** 当前版本卡：已是最新 / 有新版本两态。 */
  @Builder
  CurrentVersionCard() {
    Row({ space: 12 }) {
      Stack() {
        Image($r('app.media.amcl_axe'))
          .width(30).height(30).draggable(false)
      }
      .width(46).height(46).borderRadius(12)
      .backgroundColor(this.theme.primaryLight)

      Column({ space: 3 }) {
        Text('AMCL')
          .fontSize(16).fontWeight(700).fontColor(this.theme.textPrimary)
        Text(this.hasUpdate_()
          ? `当前 ${UpdateChecker.currentLabel()} → ${this.latestVersionName_()}`
          : `当前 ${UpdateChecker.currentLabel()}`)
          .fontSize(12).fontColor(this.theme.textHint)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start).layoutWeight(1)

      if (this.hasUpdate_() && !this.storeTrack) {
        Button() {
          Row({ space: 5 }) {
            AppIcon({ name: AppIconName.Download, iconSize: 13, color: this.theme.textOnPrimary })
            Text('更新').fontSize(12).fontWeight(600).fontColor(this.theme.textOnPrimary)
          }
          .alignItems(VerticalAlign.Center)
        }
        .type(ButtonType.Normal).borderRadius(9)
        .height(32).padding({ left: 12, right: 12 })
        .backgroundColor(this.theme.primary)
        .onClick(() => { this.openReleaseListOrUpdate_() })
      } else {
        Row({ space: 4 }) {
          AppIcon({ name: AppIconName.Check, iconSize: 12, color: this.theme.successText })
          Text(this.recommendation ? '已是最新' : '版本记录')
            .fontSize(11).fontWeight(600).fontColor(this.theme.successText)
        }
        .padding({ left: 9, right: 9, top: 4, bottom: 4 })
        .borderRadius(7)
        .backgroundColor(this.theme.successBg)
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .padding(14)
    .backgroundColor(this.theme.bgCard)
    .borderRadius(this.theme.cardRadius)
    .shadow({ radius: this.theme.cardShadowRadius, color: this.theme.cardShadowColor })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  FilterChips() {
    Scroll() {
      Row({ space: 8 }) {
        ForEach(this.chips, (c: FilterChip) => {
          Text(c.label)
            .fontSize(12)
            .fontWeight(this.filter === c.type ? 600 : 400)
            .fontColor(this.filter === c.type ? this.theme.textOnPrimary : this.theme.textSecondary)
            .padding({ left: 13, right: 13, top: 6, bottom: 6 })
            .borderRadius(9)
            .backgroundColor(this.filter === c.type ? this.theme.primary : this.theme.bgCard)
            .onClick(() => { this.filter = c.type })
        }, (c: FilterChip) => c.type)
      }
      .padding({ right: 4 })
    }
    .width('100%')
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
    .align(Alignment.Start)
  }

  @Builder
  ReleaseCard(r: ChangelogRelease) {
    Column() {
      // 卡头：版本号 + 徽章 + 日期
      Row() {
        Row({ space: 8 }) {
          Text(r.versionName + (r.prerelease ? ' · 测试版' : ' · 正式版'))
            .fontSize(17).fontWeight(700).fontColor(this.theme.textPrimary)
          if (this.isLatest_(r)) {
            Text(this.hasUpdate_() ? '可更新' : '最新')
              .fontSize(10).fontWeight(600).fontColor(this.theme.textOnPrimary)
              .padding({ left: 7, right: 7, top: 2, bottom: 2 })
              .borderRadius(6)
              .backgroundColor(this.theme.primary)
          } else if (r.versionCode === this.currentCode && r.versionName === (UpdateChecker.currentVersionName() || APP_VERSION)) {
            Text('当前')
              .fontSize(10).fontWeight(600).fontColor(this.theme.textSecondary)
              .padding({ left: 7, right: 7, top: 2, bottom: 2 })
              .borderRadius(6)
              .backgroundColor(this.theme.bgInput)
          } else if (r.prerelease && this.recommendation && AppUpdatePolicy.compare(r.versionName,this.recommendation.versionName)<=0 && !this.recommendation.prerelease) {
            Text('测试已结束')
              .fontSize(10).fontWeight(600).fontColor(this.theme.textHint)
              .padding({ left: 7, right: 7, top: 2, bottom: 2 })
              .borderRadius(6)
              .backgroundColor(this.theme.bgInput)
          }
        }
        .alignItems(VerticalAlign.Center).layoutWeight(1)
        Text(r.date)
          .fontSize(11).fontColor(this.theme.textHint)
      }
      .width('100%')
      .padding({ left: 14, right: 14, top: 13, bottom: 13 })
      .backgroundColor(this.isLatest_(r) ? this.theme.primaryLight : Color.Transparent)
      .alignItems(VerticalAlign.Center)

      Divider().color(this.theme.divider).strokeWidth(0.5)

      Column({ space: 10 }) {
        if (r.title.length > 0 && this.filter.length === 0) {
          Text(r.title)
            .fontSize(13).fontWeight(600).fontColor(this.theme.textPrimary)
            .width('100%')
        }
        ForEach(this.entriesOf_(r), (e: ChangelogEntry) => {
          Row({ space: 8 }) {
            Text(noteTypeLabel(e.type))
              .fontSize(11).fontWeight(600)
              .fontColor(changelogTone(e.type, this.theme).color)
              .padding({ left: 7, right: 7, top: 3, bottom: 3 })
              .borderRadius(6)
              .backgroundColor(changelogTone(e.type, this.theme).bg)
            Text(e.text)
              .fontSize(13).lineHeight(19.5).fontColor(this.theme.textSecondary)
              .layoutWeight(1)
          }
          .width('100%').alignItems(VerticalAlign.Top)
        }, (e: ChangelogEntry, i: number) => r.tag + ':' + i + ':' + e.text)
      }
      .width('100%')
      .padding(14)
    }
    .width('100%')
    .clip(true)
    .backgroundColor(this.theme.bgCard)
    .borderRadius(this.theme.cardRadius)
    .shadow({ radius: this.theme.cardShadowRadius, color: this.theme.cardShadowColor })
  }

  private isLatest_(r: ChangelogRelease): boolean {
    let latest = this.latestRelease_()
    return latest !== null && latest.tag === r.tag
  }

  /** 保留原正文的父组件状态与业务回调；具名content只转调此真正@Builder，避免this漂移。 */
  @Builder
  private ImmersiveTitleContent1_() {
      if (this.loading) {
        Column({ space: 12 }) {
          LoadingProgress().width(40).height(40).color(this.theme.actionText)
          Text('正在读取更新日志…').fontSize(13).fontColor(this.theme.textHint)
        }
        .width('100%').layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.releases.length === 0) {
        this.EmptyState()
      } else {
        Scroll() {
          Column({ space: 14 }) {
            this.CurrentVersionCard()
            this.FilterChips()
            ForEach(this.visibleReleases_(), (r: ChangelogRelease) => {
              this.ReleaseCard(r)
            }, (r: ChangelogRelease) => r.tag + ':' + this.filter)
            Text('仅展示面向用户的变更 · 完整开发日志见 GitHub 仓库'
              + (this.sourceLabel_().length > 0 ? ' · ' + this.sourceLabel_() : ''))
              .fontSize(11).fontColor(this.theme.textHint)
              .textAlign(TextAlign.Center).width('100%')
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 4, bottom: Math.max(24, this.bottomSafeHeight + 16) })
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }
    }
}
