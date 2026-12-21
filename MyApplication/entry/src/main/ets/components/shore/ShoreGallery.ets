import { AppIconName, ThemeColors } from 'commons';
import { AppIcon } from '../AppIcon';
import { AnimatedPillBar } from '../AnimatedPillBar';

/**
 * 首页壁纸画廊使用同一渲染器离线生成的小图，不在设置页启动 3D 线程或读取账户。
 * 选中态来自 Index 刷盘后的快照，首页菜单和设置不各自保管草稿。
 */
@Component
export struct ShoreGallery {
  @Prop theme: ThemeColors = new ThemeColors();
  @Prop boat: boolean = false;
  @Prop plain: boolean = false;
  @Prop automatic: boolean = true;
  @Prop light: number = 0;
  @Prop saving: boolean = false;
  onChoice: (choice: string) => void = () => {};

  /** 两张缩略图总是显示同一时段。纯色仍可预览再次开启场景时保留的光照。 */
  private preview_(boat: boolean): Resource {
    if (boat) {
      if (this.light === 3) return $r('app.media.shore_boat_night');
      if (this.light === 2) return $r('app.media.shore_boat_mist');
      if (this.light === 1) return $r('app.media.shore_boat_sunset');
      return $r('app.media.shore_boat_day');
    }
    if (this.light === 3) return $r('app.media.shore_meadow_night');
    if (this.light === 2) return $r('app.media.shore_meadow_mist');
    if (this.light === 1) return $r('app.media.shore_meadow_sunset');
    return $r('app.media.shore_meadow_day');
  }

  private selected_(choice: string): boolean {
    return this.plain ? choice === 'none' : choice === (this.boat ? 'boat' : 'meadow');
  }

  /** 选中标记和描边不改变预览尺寸，标签可随系统字号换行。 */
  @Builder
  private Tile_(choice: string, label: string) {
    Button({ type: ButtonType.Normal }) {
      Column({ space: 7 }) {
        Stack({ alignContent: Alignment.TopEnd }) {
          if (choice === 'none') {
            Row() {
              AppIcon({ name: AppIconName.EyeSlash, iconSize: 23, color: this.theme.textSecondary })
            }.width('100%').height('100%').justifyContent(FlexAlign.Center).backgroundColor(this.theme.bgPrimary)
          } else {
            Image(this.preview_(choice === 'boat')).width('100%').height('100%').objectFit(ImageFit.Cover)
          }
          if (this.selected_(choice)) {
            Row() {
              AppIcon({ name: AppIconName.Check, iconSize: 13, color: this.theme.textOnPrimary })
            }.width(22).height(22).borderRadius(11).justifyContent(FlexAlign.Center)
            .backgroundColor(this.theme.actionPrimary).border({ width: 1.5, color: this.theme.bgCard })
            .margin({ top: 6, right: 6 })
          }
        }.width('100%').aspectRatio(1.5).borderRadius(13).clip(true)
        .border({ width: 2, color: this.selected_(choice) ? this.theme.actionPrimary : Color.Transparent })
        Text(label).fontSize(14).fontWeight(this.selected_(choice) ? 600 : 400)
          .fontColor(this.selected_(choice) ? this.theme.actionText : this.theme.textPrimary)
          .width('100%').textAlign(TextAlign.Center)
      }.width('100%')
    }.layoutWeight(1).padding(0).borderRadius(13).backgroundColor(Color.Transparent)
    .id('gallery-' + choice).enabled(!this.saving)
    .accessibilityText(label + (this.selected_(choice) ? '，已选择' : ''))
    .onClick((): void => {
      if (!this.saving && !this.selected_(choice)) this.onChoice(choice);
    })
  }

  build() {
    Column({ space: 14 }) {
      Row({ space: 8 }) {
        this.Tile_('meadow', '花岸垂钓')
        this.Tile_('boat', '湖上小舟')
        this.Tile_('none', '无背景')
      }.width('100%').alignItems(VerticalAlign.Top)
      if (this.plain) {
        Text('首页使用主题底色，不加载 3D 场景。')
          .width('100%').fontSize(14).fontColor(this.theme.textSecondary)
      } else {
        Row({ space: 8 }) {
          Text('光照').fontSize(16).fontColor(this.theme.textPrimary)
          Blank()
          Text(this.automatic ? '跟随明暗 · ' + (this.light === 3 ? '月夜' : '晴日') : '已记住选择')
            .fontColor(this.theme.textSecondary).fontSize(13)
        }.width('100%')
        AnimatedPillBar({ labels: ['自动', '朝雾', '晴日', '夕照', '月夜'], theme: this.theme,
          largeControls: true, disabled: this.saving,
          selectedIndex: this.automatic ? 0 : [2, 3, 1, 4][this.light],
          onSelect: (index: number): void => {
            if (!this.saving) this.onChoice(['auto', 'mist', 'day', 'sunset', 'night'][index]);
          } })
      }
    }.width('100%').padding(16)
  }
}
