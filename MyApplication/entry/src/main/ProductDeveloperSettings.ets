import { ThemeColors, DiagnosticPolicy, AppLogger } from 'commons'
import { SettingsValueRow } from './ets/components/SettingsPrimitives'

/** 开发产品的具名探针入口随本产品编译；设置页与系统 Skill 共用同一组目的页。 */
export function developerToolRoute(tool: string): string {
  switch (tool) {
    case 'tools': return 'pages/DevToolsPage';
    case 'gles': return 'pages/RenderPage';
    case 'vulkan': return 'pages/VulkanPage';
    case 'input': return 'pages/InputProbePage';
    default: return '';
  }
}

@Component
export struct ProductDeveloperSettings {
  @Prop theme: ThemeColors = {} as ThemeColors

  build() {
    Column() {
      if (DiagnosticPolicy.hasTestHooks()) {
        // 使用与诊断分组一致的行高和箭头，路由仍由当前产品决定。
        SettingsValueRow({ title: '开发者工具', theme: this.theme, onAction: (): void => {
          this.getUIContext().getRouter().pushUrl({ url: developerToolRoute('tools') }).catch((e: Error) => {
            AppLogger.error('DeveloperSettings', '打开开发者工具失败', e)
          })
        } })
      }
    }.width('100%')
  }
}
