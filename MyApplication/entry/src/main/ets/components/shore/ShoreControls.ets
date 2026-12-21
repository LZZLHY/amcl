import { AppIconName, ThemeColors } from 'commons';
import { AppIcon } from '../AppIcon';
import { ShoreLayout } from './ShorePolicy';

/** 主题与时段复用原有场景菜单。窄窗口也能从同一入口到达，不增加底栏占用或抢走翻页手势。 */
@Component
export struct ShoreControls {
  @Prop layout: ShoreLayout = new ShoreLayout();
  @Prop theme: ThemeColors = new ThemeColors();
  @Prop boat: boolean = false;
  @Prop plain: boolean = false;
  @Prop unavailable: boolean = false;
  @Prop automatic: boolean = true;
  @Prop light: number = 0;
  onSceneChoice: (choice: string) => void = () => {};
  @Link still: boolean;
  @Link willow: boolean;
  @Link baseOnly: boolean;
  @Link watchScene: boolean;

  private surface(): ResourceColor {
    return this.theme.isDark ? '#F5222429' : '#F9FFFEFA';
  }

  private lightLabel(): string {
    if (this.plain || this.unavailable) return '背景';
    return this.light === 3 ? '月夜' : this.light === 1 ? '夕照' : this.light === 2 ? '朝雾' : '晴日';
  }

  @Builder
  private LightMenu() {
    Menu() {
      MenuItemGroup({ header: '首页主题' }) {
        MenuItem({ content: '花岸垂钓' }).id('shore-theme-meadow').selected(!this.plain && !this.boat).selectIcon(true)
          .onClick(() => { this.onSceneChoice('meadow') })
        MenuItem({ content: '湖上小舟' }).id('shore-theme-boat').selected(!this.plain && this.boat).selectIcon(true)
          .onClick(() => { this.onSceneChoice('boat') })
        MenuItem({ content: '无背景' }).id('shore-theme-none').selected(this.plain).selectIcon(true)
          .onClick(() => { this.onSceneChoice('none') })
      }
      if (!this.plain && !this.unavailable) {
        MenuItemGroup({ header: '光照' }) {
          MenuItem({ content: '跟随明暗' }).id('shore-light-auto').selected(this.automatic).selectIcon(true)
            .onClick(() => { this.onSceneChoice('auto') })
          MenuItem({ content: '朝雾' }).id('shore-light-mist').selected(!this.automatic && this.light === 2).selectIcon(true)
            .onClick(() => { this.onSceneChoice('mist') })
          MenuItem({ content: '晴日' }).id('shore-light-day').selected(!this.automatic && this.light === 0).selectIcon(true)
            .onClick(() => { this.onSceneChoice('day') })
          MenuItem({ content: '夕照' }).id('shore-light-sunset').selected(!this.automatic && this.light === 1).selectIcon(true)
            .onClick(() => { this.onSceneChoice('sunset') })
          MenuItem({ content: '月夜' }).id('shore-light-night').selected(!this.automatic && this.light === 3).selectIcon(true)
            .onClick(() => { this.onSceneChoice('night') })
        }
        if (this.layout.toolsInMenu) {
          MenuItem({ content: '进入观景' }).onClick(() => { this.watchScene = true })
        }
        MenuItem({ content: this.still ? '恢复动态' : '暂停动态' }).onClick(() => { this.still = !this.still })
        MenuItem({ content: this.willow ? '换成方块竿' : '换成细竹竿' }).onClick(() => { this.willow = !this.willow })
        MenuItem({ content: this.baseOnly ? '显示皮肤外层' : '仅显示基础皮肤' })
          .onClick(() => { this.baseOnly = !this.baseOnly })
      }
    }
  }

  @Builder
  private Light() {
    Row({ space: 5 }) {
      if (this.plain || this.unavailable) {
        AppIcon({ name: AppIconName.Scene, iconSize: 20, color: this.theme.textPrimary })
      } else {
        SymbolGlyph(this.light === 3 ? $r('sys.symbol.moon') : $r('sys.symbol.sun_max')).fontSize(20)
          .fontColor([this.layout.roundTools ? this.theme.textPrimary : Color.White])
      }
      if (!this.plain && !this.unavailable && !this.layout.inline && !this.layout.portrait && this.layout.width > 870) {
        Text(this.lightLabel()).fontColor(Color.White).fontSize(15).fontWeight(600)
        AppIcon({ name: AppIconName.ChevronUp, iconSize: 11, color: Color.White })
      }
    }
    .id('shore-light').justifyContent(FlexAlign.Center).height(44).constraintSize({ minWidth: 44 })
    .backgroundColor(this.plain || this.unavailable ? this.theme.bgCard : (this.layout.roundTools ? this.surface() : Color.Transparent)).borderRadius(24)
    .accessibilityGroup(true).accessibilityText(this.plain ? '背景画廊，无背景' : '场景设置，' +
      (this.boat ? '湖上小舟' : '花岸垂钓') + '，' + this.lightLabel()).focusable(true)
    .bindMenu(this.LightMenu(), { placement: Placement.Top })
  }

  @Builder
  private View() {
    Row() {
      SymbolGlyph($r('sys.symbol.fullscreen')).fontSize(19)
        .fontColor([this.layout.roundTools ? this.theme.textPrimary : Color.White])
    }.id('shore-view').width(44).height(44).borderRadius(22).justifyContent(FlexAlign.Center)
    .backgroundColor(this.layout.roundTools ? this.surface() : Color.Transparent)
    .accessibilityText('进入观景').focusable(true).onClick(() => { this.watchScene = true })
  }

  build() {
    Row({ space: 2 }) {
      this.Light()
      if (!this.plain && !this.unavailable && !this.layout.toolsInMenu && !this.layout.portrait) {
        Row() {
          AppIcon({ name: this.still ? AppIconName.Play : AppIconName.Pause, iconSize: 17, color: Color.White })
        }.id('shore-still').width(44).height(44).justifyContent(FlexAlign.Center)
        .accessibilityText(this.still ? '恢复动态' : '暂停动态').focusable(true)
        .onClick(() => { this.still = !this.still })
      }
      if (!this.plain && !this.unavailable && !this.layout.toolsInMenu) {
        if (this.layout.portrait) {
          Blank().hitTestBehavior(HitTestMode.None)
        }
        this.View()
      }
    }
    .width(!this.plain && !this.unavailable && this.layout.portrait && !this.layout.toolsInMenu ? this.layout.width - 2 * this.layout.toolInset : 'auto')
    .height(44).hitTestBehavior(HitTestMode.Transparent)
  }
}
