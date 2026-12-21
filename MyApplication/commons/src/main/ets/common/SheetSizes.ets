/**
 * SheetSizes.ets — bindSheet 统一尺寸与手机横屏呈现
 *
 * 鸿蒙 NEXT 的 SheetSize 三档（MEDIUM ≈ 50% / LARGE ≈ 90% / FIT_CONTENT）颗粒度太粗：
 *   - LARGE 几乎贴顶，跟全屏页很难视觉区分
 *   - MEDIUM 在内容多时（详情 / 版本管理）严重滚动焦虑
 *
 * 手机详情和登录 sheet 使用设置中已保存的展开比例，缺省为安全区高度的 80%；
 * 平板和电脑继续使用原来的详情 80%、登录 92% 及居中卡片封顶。比例统一换算成 vp，
 * 不让 height: '80%' 基于整屏计算而覆盖状态栏、底部导航条的安全区约束。
 *
 * 历史：
 *   - v1 (2026-05-17) 70%：早期偏保守，详情 sheet 内容多时仍滚动焦虑
 *   - v2 (2026-05-18) 80%：用户反馈想看到更多内容，且与设计稿 mock 更贴近
 *
 * 调用方先创建原生选项，统一用 fitPhoneSheet 适配窗口，并配合 launcherSheetBody 包裹正文。
 */

import { Breakpoint, DeviceForm } from './device/DeviceProfile';

/** 手机面板比例与偏好键由公共层统一定义，设置页、保存 owner 与尺寸消费者共用。 */
export const DEFAULT_PHONE_SHEET_HEIGHT_PERCENT: number = 80;
export const MIN_PHONE_SHEET_HEIGHT_PERCENT: number = 50;
export const MAX_PHONE_SHEET_HEIGHT_PERCENT: number = 100;
export const PHONE_SHEET_HEIGHT_STEP: number = 5;
export const PHONE_SHEET_HEIGHT_STORAGE_KEY: string = 'phoneSheetHeightPercent';

/**
 * 将已保存值或控件输入规范到 50–100、步进 5 的百分比。
 * 非有限数字回退默认值；越界值截到端点，避免损坏偏好生成负数或过高的 Sheet。
 * 保存入口仍要求输入本身合法，不能把这个兼容读取规则当成任意值写入的许可。
 */
export function normalizePhoneSheetHeightPercent(value: number): number {
  if (typeof value !== 'number' || !Number.isFinite(value)) return DEFAULT_PHONE_SHEET_HEIGHT_PERCENT;
  const bounded: number = Math.max(MIN_PHONE_SHEET_HEIGHT_PERCENT, Math.min(MAX_PHONE_SHEET_HEIGHT_PERCENT, value));
  return Math.round(bounded / PHONE_SHEET_HEIGHT_STEP) * PHONE_SHEET_HEIGHT_STEP;
}

/** 按原有屏幕缓存和安全区计算 vp 高度；异常缓存沿用 800vp 兜底，不读取用户偏好。 */
function safeSheetHeight_(bottomSafeHeight: number, topSafeHeight: number, percent: number): number {
  let screenH: number = AppStorage.get<number>('screenHeightVp') ?? 800;
  if (!Number.isFinite(screenH) || screenH <= 0) screenH = 800;
  let safeH: number = screenH - topSafeHeight - bottomSafeHeight;
  if (!Number.isFinite(safeH) || safeH <= 0) safeH = screenH;
  return Math.round(safeH * percent / 100);
}

/**
 * 详情类 sheet 推荐高度（vp）：屏幕安全区 80%。
 *
 * 调用方负责传入 `topSafeHeight / bottomSafeHeight`（来自 EntryAbility 写入 AppStorage 的
 * 'topRectHeight' / 'bottomRectHeight'）。fallback 用 800 vp（典型手机 ~ 1280×720dp 的可视区）。
 *
 * 2026-05-23 API NEXT 迁移：旧实现在工具函数里调全局 `px2vp(d.height)` 把屏幕
 * 高度从 px 转成 vp，这两个 API 都已弃用（API 18+），且工具函数没有 UIContext
 * 可用。改成由 EntryAbility.onWindowStageCreate 期把 `screenHeightVp` 写入
 * AppStorage（详见 entryability/EntryAbility.ets 与 docs/guides/api-migration-2026-05.md），
 * 工具函数直接读缓存。
 */
export function detailSheetHeight(bottomSafeHeight: number, topSafeHeight: number): number {
  return safeSheetHeight_(bottomSafeHeight, topSafeHeight, 80);
}

/**
 * 加大尺寸 sheet 推荐高度（vp）：屏幕安全区 92%。
 *
 * 用途（项目里**唯一**用到这个的就是登录流）：
 *   - AddAccountSheet（含 Microsoft OAuth WebView）
 *
 * 其他详情 / 设置类 sheet 一律走 detailSheetHeight (80%) 保持视觉节奏一致；
 * 加高 12% 只给"内嵌 WebView 必须高才好用"的场景。
 *
 * 选 92% 而不是 SheetSize.LARGE：
 *   原生 LARGE 几乎贴到状态栏底（>= 95%），跟全屏页视觉无区别；92% 留 ~8%
 *   背景给"这是一个 sheet"的语义，又比 detailSheetHeight 的 80% 高出整整 12%
 *   ——足够把 Microsoft 登录卡片完整露出 + 底部 ArkWeb 提示栏不被裁。
 *
 * 同样的"先读 AppStorage 缓存的 screenHeightVp"逻辑见 detailSheetHeight。
 */
export function largeSheetHeight(bottomSafeHeight: number, topSafeHeight: number): number {
  return safeSheetHeight_(bottomSafeHeight, topSafeHeight, 92);
}

/**
 * 三 Tab 滚动内容应预留的"悬浮 dock 占高"（vp）。
 *
 * 2026-05-24：底部从 Tabs 内置 bar (52 + safe) → 鸿蒙沉浸光感 FloatingDock 之后，
 * 每个 Tab 的 Scroll 内容 padding.bottom 都需要预留这个高度，否则最后一项会被
 * dock 盖住。组成：
 *
 *   FloatingDock 高度 = 60vp（pill 高）
 *   FloatingDock 离 home indicator 余量 = 10vp（设计美感）
 *   home indicator 安全区 = bottomSafeHeight（设备相关，典型 ~30vp）
 *   视觉缓冲（最后一项不贴 dock 上沿）= 8vp
 *   合计 = 78 + bottomSafeHeight
 *
 * 这个值由 Index.ets 算好之后透传到 HomeTab / DownloadTab / SettingsTab，
 * 仅用于 Scroll/List 的内容尾部，不可用于视口 margin 或固定根布局的 padding，
 * 否则会在 dock 上方产生截断空带。首页竖屏的余量放在最近活动内部 Scroll。
 */
export function floatingDockReserveHeight(bottomSafeHeight: number): number {
  return 78 + bottomSafeHeight;
}

/**
 * 手机横屏可见卡片与系统宿主的尺寸。原生底部面板从窗口底边起量，
 * 所以宿主比卡片多一段透明的下边距。正文只占卡片，不能把这段留白当作滚动内容。
 */
export interface PhoneSheetCard {
  width: number;
  height: number;
  bottom: number;
}

/**
 * 用主窗口 vp 判断横屏，不能用锚点、分栏或嵌套面板自己的宽度。上下以安全区为界居中，
 * 横屏取约 64% 窗宽，极窄窗口仍保留两侧边距。默认上下各留约 4%，与系统避让按边取大值。
 * 手机偏好低于默认档时按比例缩短，高于默认档时继续收窄留白，不再对安全区二次折算。
 */
export function phoneSheetCard(form: DeviceForm, width: number, height: number, top: number, bottom: number,
  percent: number): PhoneSheetCard | undefined {
  if (form !== DeviceForm.PHONE || !Number.isFinite(width) || !Number.isFinite(height) ||
    height <= 0 || width <= height) return undefined;
  const upper: number = Number.isFinite(top) && top > 0 ? top : 0;
  const lower: number = Number.isFinite(bottom) && bottom > 0 ? bottom : 0;
  const safe: number = height - upper - lower;
  // 旋转时旧安全区可能比新窗口还高；等下一份有效尺寸，不能把负数交给 ArkUI。
  if (safe < 48 || width < 64) return undefined;
  const choice: number = normalizePhoneSheetHeightPercent(percent);
  const extra: number = Math.max(0, choice - DEFAULT_PHONE_SHEET_HEIGHT_PERCENT);
  const gap: number = Math.max(8, Math.round(height * (0.04 - extra * 0.001)));
  const topEdge: number = Math.max(upper, gap);
  const bottomEdge: number = Math.max(lower, gap);
  const available: number = height - topEdge - bottomEdge;
  if (available <= 0) return undefined;
  const visible: number = Math.min(available,
    Math.max(232, Math.round(available * choice / DEFAULT_PHONE_SHEET_HEIGHT_PERCENT)));
  return {
    width: Math.min(width - 32, 600, Math.max(448, Math.round(width * 0.64))),
    height: visible,
    bottom: bottomEdge + (available - visible) / 2
  };
}

/**
 * 手机系统主题可能把 CENTER 回退成贴底面板。以透明的原生底部 Sheet 承载居中卡片，
 * 保留同一个锚点、系统遮罩、返回拦截、软键盘避让和生命周期，不在旋转时切换弹层。
 * 只修改调用方刚创建的显示选项；颜色与圆角由 LauncherSheetSurface 在可见范围内绘制。
 */
export function fitPhoneSheet(options: SheetOptions, card: PhoneSheetCard | undefined): SheetOptions {
  if (card === undefined) return options;
  options.width = card.width;
  options.height = card.height + card.bottom;
  options.preferType = SheetType.BOTTOM;
  options.dragBar = false;
  options.showClose = false;
  options.blurStyle = BlurStyle.NONE;
  options.backgroundColor = '#00000000';
  options.radius = { topLeft: 0, topRight: 0, bottomLeft: 0, bottomRight: 0 };
  return options;
}

/** 只判断是否使用系统原生 CENTER。手机横屏的可见位置由 phoneSheetCard 决定。 */
export function centerSheetForLayout(form: DeviceForm, bp: Breakpoint): boolean {
  return form !== DeviceForm.PHONE && bp !== Breakpoint.SM;
}

/**
 * 一多：sheet 宽度（vp）。
 * - 普通底部抽屉不指定宽度。手机横屏由 fitPhoneSheet 统一给出卡片宽度。
 * - 居中卡片：MD 520 / LG 600（再宽内容显空旷）。
 */
export function sheetWidthForLayout(form: DeviceForm, bp: Breakpoint): number | undefined {
  if (!centerSheetForLayout(form, bp)) return undefined;
  return bp === Breakpoint.LG ? 600 : 520;
}

/**
 * 一多：sheet 高度（vp）。
 * - 手机形态：使用已确认的手机面板比例，横屏另计居中卡片边距。
 * - 非手机的底部抽屉：沿用 `detailSheetHeight`（安全区 80%）。
 * - 居中卡片：在 80% 安全区基础上封顶 640vp，避免平板上一张超高窄卡。
 *
 * 可显式传入被组件观察的 phoneHeightPercent，确保设置变化能触发真实 SheetOptions
 * 重算；无显式参数的旧调用方读取 AppStorage 中已经发布的确认值，缺失时使用 80%。
 */
export function detailSheetHeightForLayout(form: DeviceForm, bp: Breakpoint, bottomSafeHeight: number, topSafeHeight: number,
  phoneHeightPercent: number = AppStorage.get<number>(PHONE_SHEET_HEIGHT_STORAGE_KEY) ?? DEFAULT_PHONE_SHEET_HEIGHT_PERCENT): number {
  if (form === DeviceForm.PHONE) {
    return safeSheetHeight_(bottomSafeHeight, topSafeHeight, normalizePhoneSheetHeightPercent(phoneHeightPercent));
  }
  const base = detailSheetHeight(bottomSafeHeight, topSafeHeight);
  if (!centerSheetForLayout(form, bp)) return base;
  return Math.min(base, 640);
}

/**
 * 一多：手机登录面板同样遵从用户的展开比例，缺省为 80%，不再另设不可调整的 92%。
 * 非手机底部抽屉仍为 92%；居中卡片封顶 720vp，保持平板和电脑的登录空间。
 */
export function largeSheetHeightForLayout(form: DeviceForm, bp: Breakpoint, bottomSafeHeight: number, topSafeHeight: number,
  phoneHeightPercent: number = AppStorage.get<number>(PHONE_SHEET_HEIGHT_STORAGE_KEY) ?? DEFAULT_PHONE_SHEET_HEIGHT_PERCENT): number {
  if (form === DeviceForm.PHONE) {
    return safeSheetHeight_(bottomSafeHeight, topSafeHeight, normalizePhoneSheetHeightPercent(phoneHeightPercent));
  }
  const base = largeSheetHeight(bottomSafeHeight, topSafeHeight);
  if (!centerSheetForLayout(form, bp)) return base;
  return Math.min(base, 720);
}
