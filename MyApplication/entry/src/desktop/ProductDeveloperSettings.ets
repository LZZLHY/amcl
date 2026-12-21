import { ThemeColors } from 'commons'
import { SettingsValueRow } from '../main/ets/components/SettingsPrimitives'

/** 独立电脑产品只装配电脑的诊断页面；是否显示设置入口仍由运行时准入决定。 */
export function developerToolRoute(tool: string): string {
  return tool === 'desktop' ? 'pages/DesktopDeveloperToolsPage' : '';
}

@Component
export struct ProductDeveloperSettings {
  @Prop theme: ThemeColors = {} as ThemeColors
  build() {
    // 桌面诊断继续保留 OpenGL 验证入口。
    SettingsValueRow({ title: '开发者工具', value: 'OpenGL 验证', theme: this.theme,
      onAction: (): void => { this.getUIContext().getRouter().pushUrl({ url: developerToolRoute('desktop') }) } })
  }
}
