import { deviceInfo } from '@kit.BasicServicesKit';
import { HdsTabsAttribute, HdsTabsFloatingStyle, hdsMaterial } from '@kit.UIDesignKit';
import { DockLightMode } from 'commons';
import { launcherDockMargin } from './shore/ShorePolicy';

/** 只维护底部栏样式；调用方传入有效档位，不在 UI 刷新阶段读存储或探测设备。 */
export class LauncherTabsStyle implements AttributeModifier<HdsTabsAttribute> {
  private bottomMargin: number;
  private mode: DockLightMode;
  private plainBackground: ResourceColor;
  private viewing: boolean;
  private home: boolean;
  private homeWidth: number;

  /** 普通背景随应用主题变化；关闭再开启时必须显式清除它，避免盖住系统材质。 */
  constructor(bottomSafeHeight: number, mode: DockLightMode, plainBackground: ResourceColor, viewing: boolean = false,
    phoneLandscape: boolean = false, home: boolean = false, homeWidth: number = 0) {
    this.home = home;
    this.homeWidth = homeWidth;
    this.viewing = viewing;
    this.bottomMargin = launcherDockMargin(bottomSafeHeight, phoneLandscape);
    this.mode = mode;
    this.plainBackground = plainBackground;
  }

  /**
   * 每次状态变化完整写回颜色、模糊和材质，不依赖上一轮分支遗留值。
   * API23+ 的模糊由系统材质负责；旧系统自动档沿用原 COMPONENT_THICK 回退。
   * 三个主页面在所有窗口统一去掉背板渐变。只有首页需要按启动面板收窄胶囊。
   */
  applyNormalAttribute(instance: HdsTabsAttribute): void {
    // 纯观景需要撤掉整套浮栏。普通收展仅调用原生控制器，不重建页签或改变材质。
    if (this.viewing) {
      instance.barBackgroundColor(Color.Transparent);
      instance.barBackgroundBlurStyle(BlurStyle.NONE);
      if (deviceInfo.apiAvailable('6.1.0')) {
        instance.barFloatingStyle(undefined);
        instance.cachedMaxCount(2, TabsCacheMode.CACHE_BOTH_SIDE);
      }
      return;
    }
    const off: boolean = this.mode === DockLightMode.OFF;
    instance.barBackgroundColor(off ? this.plainBackground : Color.Transparent);
    if (deviceInfo.apiAvailable('6.1.0')) {
      let level: hdsMaterial.MaterialLevel = hdsMaterial.MaterialLevel.ADAPTIVE;
      if (this.mode === DockLightMode.EXQUISITE) level = hdsMaterial.MaterialLevel.EXQUISITE;
      else if (this.mode === DockLightMode.GENTLE) level = hdsMaterial.MaterialLevel.GENTLE;
      else if (this.mode === DockLightMode.SMOOTH) level = hdsMaterial.MaterialLevel.SMOOTH;
      instance.barBackgroundBlurStyle(BlurStyle.NONE);
      const floating: HdsTabsFloatingStyle = {
        barBottomMargin: this.bottomMargin,
        // HDS 不允许零高度。仅透明化背板，保留胶囊高光、系统材质及用户档位。
        gradientMask: { maskColor: Color.Transparent },
        systemMaterialEffect: {
          materialType: off ? hdsMaterial.MaterialType.NONE : hdsMaterial.MaterialType.ADAPTIVE,
          materialLevel: level,
        },
      };
      if (this.home && this.homeWidth > 0) {
        floating.barWidth = { smallWidth: this.homeWidth, mediumWidth: this.homeWidth, largeWidth: this.homeWidth };
      }
      instance.barFloatingStyle(floating);
      instance.cachedMaxCount(2, TabsCacheMode.CACHE_BOTH_SIDE);
    } else {
      // 旧系统不调用 HDS 新接口；关闭档连同兼容模糊一起关闭，但不改变布局占位。
      instance.barOverlap(true);
      instance.barBackgroundBlurStyle(off ? BlurStyle.NONE : BlurStyle.COMPONENT_THICK);
    }
  }
}
