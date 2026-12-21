import { ThemeColors } from 'commons'

/** Desktop-only does not link touch settings or layout routes. */
@Component
export struct ProductTouchSettings {
  @Prop theme: ThemeColors = {} as ThemeColors
  /** 与通用设置页保持同一展示接口，独立电脑产品没有移动布局路由。 */
  @Prop highlightedItem: string = ''
  onLocate: (id: string) => void = () => {}
  onOpen: (id: string) => void = () => {}
  onGuide: () => void = () => {}
  build() {
    Column() {}.height(0)
  }
}
