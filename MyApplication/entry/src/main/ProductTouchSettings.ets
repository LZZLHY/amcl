/**
 * 产品触控设置的确认态宿主。交互模式仍由 RuntimeProductProfile 串行保存并判定是否冻结；
 * 本轮只统一组内排版与搜索锚点，不改变保存成功、失败或待重启的生命周期围栏。
 */
import { common } from '@kit.AbilityKit'
import { LauncherSkillBus } from './ets/launcherskill/LauncherSkillBus'
import { SettingsSkillData, settingKeys, settingText, settingFailure } from './ets/launcherskill/SettingsSkillValues'
import { ThemeColors, AppIconName } from 'commons'
import { getLayoutStore, InputConfigurationDefinitionListener, LayoutProfile } from 'gamecontrol'
import { AnimatedPillBar } from './ets/components/AnimatedPillBar'
import { SettingsGroup, SettingsDivider, SettingsValueRow } from './ets/components/SettingsPrimitives'
import { ProductInputProfile } from 'entry/ProductInputProfile'
import { PreferenceManager } from 'feature_system'
import { MobileInputSettings } from './ets/components/MobileInputSettings'
import { editorPalette } from './ets/components/TouchEditorTheme'
import { mobileInputSkill } from './ets/launcherskill/MobileInputSkill'

@Component
export struct ProductTouchSettings {
  @Prop theme: ThemeColors = {} as ThemeColors
  @Prop highlightedItem: string = ''
  onLocate: (id: string) => void = () => {}
  onOpen: (id: string) => void = () => {}
  onGuide: () => void = () => {}
  @State private activeLayout_: string = ''
  /** 只订阅已确认布局。选择、重命名和编辑器保存均由 LayoutStore 发布，不复刻存储逻辑。 */
  private layoutListener_: InputConfigurationDefinitionListener = (profile: LayoutProfile): void => {
    if (this.mounted) this.activeLayout_ = profile.name
  }
  @State interaction: string = ProductInputProfile.interaction()
  @State deferred: boolean = ProductInputProfile.interactionPending()
  @State private saving: boolean = false
  @State private saveMessage: string = ''
  private mounted: boolean = false
  private appearance: number = 0

  /** 每次挂接读本进程确认的desired与冻结状态，不从旧保存的临时显示借值。 */
  aboutToAppear(): void {
    LauncherSkillBus.bind('settingsMobileInput', this, async (method: string, args: SettingsSkillData): Promise<SettingsSkillData> =>
      mobileInputSkill(this.getUIContext().getHostContext() as Context, method, args),
      (): boolean => this.mounted && ProductInputProfile.canChooseMobileInput() &&
        AppStorage.get<boolean>('amclSettingsTabVisible') === true && AppStorage.get<boolean>('appInForeground') === true)
    LauncherSkillBus.bind('settingsInteraction',this,(method: string,args: SettingsSkillData): Promise<SettingsSkillData> =>
      this.skillInteraction_(method,args), (): boolean => this.mounted && ProductInputProfile.canChooseInteraction() &&
        AppStorage.get<boolean>('amclSettingsTabVisible') === true && AppStorage.get<boolean>('appInForeground') === true)
    this.mounted = true
    this.appearance++
    this.saving = false
    this.saveMessage = ''
    this.activeLayout_ = ''
    this.observeLayout_(this.appearance)
    this.interaction = ProductInputProfile.interaction()
    this.deferred = ProductInputProfile.interactionPending()
  }

  /** 仅在操控分区挂载时取得布局；打开失败仍可通过原入口查看加载错误。 */
  private async observeLayout_(appearance: number): Promise<void> {
    try {
      const store = getLayoutStore()
      await store.init(this.getUIContext().getHostContext() as common.UIAbilityContext)
      if (!this.mounted || appearance !== this.appearance) return
      store.addInputConfigurationDefinitionListener(this.layoutListener_)
    } catch (_) {
      if (this.mounted && appearance === this.appearance) this.activeLayout_ = ''
    }
  }

  /** 持久请求独立完成；旧await只能失去显示权，不能写新页面或切本局route。 */
  aboutToDisappear(): void {
    LauncherSkillBus.unbind('settingsInteraction',this)
    LauncherSkillBus.unbind('settingsMobileInput',this)
    this.mounted = false
    getLayoutStore().removeInputConfigurationDefinitionListener(this.layoutListener_)
    this.appearance++
  }

  /** 保存、冻结和回读与电脑交互选择行使用同一所有者。 */
  private async skillInteraction_(method: string,args: SettingsSkillData): Promise<SettingsSkillData> {
    if (this.saving) return settingFailure('busy')
    if (method === 'setDesktopInteraction' && settingKeys(args,['mode'])) {
      const mode = settingText(args,'mode')
      if (!['auto','touch','desktop'].includes(mode)) return settingFailure('invalidMode')
      await this.changeInteraction_(mode)
      if (!this.mounted || ProductInputProfile.interaction() !== mode) return settingFailure('notSaved')
    } else if (method !== 'getDesktopInteraction' || !settingKeys(args,[])) return settingFailure('invalidArguments')
    try {
      const context=this.getUIContext().getHostContext() as common.UIAbilityContext;
      const mode=new PreferenceManager(context).strictLauncherField('desktopInteraction');
      return mode === ProductInputProfile.interaction() ? {'state':'ready','mode':mode,'restartRequired':ProductInputProfile.interactionPending()} :
        {'state':'unknown','reason':'selectionChanged'};
    } catch (_) { return {'state':'unknown','reason':'settingUnreadable'}; }
  }

  /** 保存等待期间保持原选项；重复点击拒绝，失败可见且保留旧UI，成功才展示待重启事实。 */
  private async changeInteraction_(value: string): Promise<void> {
    if (!this.mounted || this.saving || value === this.interaction) return
    const appearance: number = this.appearance
    this.saving = true
    this.saveMessage = '正在保存…'
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext
      const applied: boolean = await ProductInputProfile.setInteraction(value, context)
      if (!this.mounted || this.appearance !== appearance) return
      this.interaction = ProductInputProfile.interaction()
      this.deferred = !applied && ProductInputProfile.interactionPending()
      this.saveMessage = this.deferred ? '已保存，重启启动器后生效。' : '已保存。'
    } catch (error) {
      if (!this.mounted || this.appearance !== appearance) return
      this.saveMessage = '保存失败：' + (error as Error).message
    } finally {
      if (this.mounted && this.appearance === appearance) this.saving = false
    }
  }

  /** 电脑仍只使用原有的冻结交互设置，手机和平板的即时偏好由 MobileInputSettings 持有。 */
  @Builder
  private Interaction_() {
    Column({ space: 12 }) {
      AnimatedPillBar({ labels: ['自动', '触屏', '键鼠'], theme: this.theme, largeControls: true,
        disabled: this.saving, selectedIndex: ['auto', 'touch', 'desktop'].indexOf(this.interaction),
        onSelect: (index: number): void => { this.changeInteraction_(['auto', 'touch', 'desktop'][index]) } })
      Text(this.saveMessage || (this.deferred ? '已保存，重启启动器后生效。' :
        '自动使用桌面交互，旧系统回退触屏。触屏模式也支持键鼠。'))
        .fontSize(14).lineHeight(20).fontColor(this.saveMessage.startsWith('保存失败') ?
          this.theme.errorText : this.theme.textSecondary).width('100%')
    }.width('100%').padding(16).alignItems(HorizontalAlign.Start)
      .backgroundColor(this.highlightedItem === 'interaction' ? this.theme.primaryLight : Color.Transparent)
  }

  @Builder
  private Preference_() {
    Column() { MobileInputSettings({ theme: this.theme, palette: editorPalette(this.theme) }) }
      .width('100%').padding(16)
      .backgroundColor(this.highlightedItem === 'mobile-input' ? this.theme.primaryLight : Color.Transparent)
  }

  @Builder
  private Layouts_() {
    SettingsValueRow({ title: '手感与输入', description: '灵敏度、视角与触觉反馈', showIcon: true,
      icon: AppIconName.Aim, theme: this.theme, controlId: 'settings-item-input', highlighted: this.highlightedItem === 'input',
      onLayout: (): void => { this.onLocate('input') }, onAction: (): void => { this.onOpen('input') } })
    SettingsDivider({ theme: this.theme })
    SettingsValueRow({ title: '操控方案', description: '管理、导入和切换方案', showIcon: true,
      icon: AppIconName.LayoutList, theme: this.theme, controlId: 'settings-item-layouts', highlighted: this.highlightedItem === 'layouts',
      onLayout: (): void => { this.onLocate('layouts') }, onAction: (): void => { this.onOpen('layouts') } })
    SettingsDivider({ theme: this.theme })
    SettingsValueRow({ title: '编辑当前布局', description: this.activeLayout_ ? '当前方案 · ' + this.activeLayout_ : '调整控件的位置与外观',
      showIcon: true, icon: AppIconName.Edit, theme: this.theme, controlId: 'settings-item-edit-layout',
      highlighted: this.highlightedItem === 'edit-layout', onLayout: (): void => { this.onLocate('edit-layout') },
      onAction: (): void => { this.onOpen('edit-layout') } })
    SettingsDivider({ theme: this.theme })
    SettingsValueRow({ title: '触控操作引导', description: '下次进入世界时练习摇杆、物品栏和菜单操作',
      showIcon: true, icon: AppIconName.Trigger, value: '预约', actionValue: true, showTrailing: false,
      theme: this.theme, controlId: 'settings-item-touch-help', highlighted: this.highlightedItem === 'touch-help',
      onLayout: (): void => { this.onLocate('touch-help') }, onAction: (): void => { this.onGuide() } })
  }

  build() {
    Column({ space: 24 }) {
      if (ProductInputProfile.canChooseMobileInput()) {
        SettingsGroup({ title: '外设连接偏好', theme: this.theme, content: (): void => { this.Preference_() } })
          .id('settings-item-mobile-input').onAreaChange((): void => { this.onLocate('mobile-input') })
      }
      if (ProductInputProfile.canChooseInteraction()) {
        SettingsGroup({ title: '电脑游戏交互', theme: this.theme, content: (): void => { this.Interaction_() } })
          .id('settings-item-interaction').onAreaChange((): void => { this.onLocate('interaction') })
      }
      SettingsGroup({ title: '触控与布局', theme: this.theme, content: (): void => { this.Layouts_() } })
    }.width('100%')
  }
}
