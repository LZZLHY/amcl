/** 主导航、控制区和渲染相机共享窗口分类。单位均为首页实际可用 vp，不猜测设备型号或物理分辨率。 */
export enum ShoreMode { Portrait, Compact, Wide }

export function shoreMode(width: number, height: number): ShoreMode {
  if (height <= 0 || width <= height * 1.035) return ShoreMode.Portrait;
  return height <= 530 || width <= 725 ? ShoreMode.Compact : ShoreMode.Wide;
}

/** 手机横屏去掉叠加在手势提示区上的额外留白。保留至少 16 vp，较大的系统避让区最多收回 8 vp。
 * 系统浮栏与列表的点击隔离层共用边距，右侧悬浮面板独立按三个方向的留白定位。
 */
export function launcherDockMargin(bottom: number, phoneLandscape: boolean): number {
  return phoneLandscape ? Math.max(16, bottom - 8) : Math.max(16, bottom) + 8;
}

/** HDS 三项浮栏默认宽度随窗口取 236 或 248 vp。窄手机横屏仅在首页按可用空间收窄，
 * 每项仍至少有 52 vp。这里只设置系统组件的宽度，不另绘导航或改变其他页面的材质。
 */
export function shoreDockWidth(width: number): number {
  const full = width < 600 ? 236 : 248;
  return Math.min(full, Math.max(156, Math.round(width * 0.30)));
}

/** 手指向右收窄、向左拉开。短距离只在同向快速甩动时吸附，反向或取消保持原状态。 */
export function settleShorePanel(folded: boolean, travel: number, offsetX: number, velocityX: number): boolean {
  const distance = folded ? -offsetX : offsetX;
  const speed = folded ? -velocityX : velocityX;
  if (travel > 0 && (distance > Math.min(64, travel * 0.30) || (distance > 16 && speed > 320))) {
    return !folded;
  }
  return folded;
}

/** 与浮栏、两侧控件和手势区域共享的布局快照。只在实际视口或避让区变化时重新计算。 */
export class ShoreLayout {
  mode: ShoreMode;
  width: number;
  height: number;
  panel: number;
  panelEnd: number;
  panelBottom: number;
  // 系统三项浮栏的预留范围，仅做避让，不参与系统栏布局。
  navWidth: number;
  toolsInMenu: boolean;
  roundTools: boolean;
  toolY: number;
  navBottom: number;
  navLeft: number;
  navHeight: number;
  header: number;
  top: number;
  inline: boolean;
  compact: boolean;
  phoneLandscape: boolean;
  sidePanel: boolean;
  rail: number;
  panelTop: number;
  icon: number;
  titleHeight: number = 48;
  railTitleY: number;
  showLibrary: boolean;
  centerPanel: boolean;
  portrait: boolean;
  strip: boolean;
  launch: number;
  panelMax: number;
  toolInset: number;
  pad: number;
  tight: boolean;
  headerInset: number;

  constructor(width: number = 360, height: number = 800, top: number = 0, bottom: number = 0,
    phone: boolean = false, floating: boolean = true) {
    this.width = Math.max(1, width);
    this.height = Math.max(1, height);
    this.mode = shoreMode(width, height);
    this.compact = this.mode === ShoreMode.Compact;
    this.portrait = this.mode === ShoreMode.Portrait;
    this.phoneLandscape = phone && !this.portrait;
    this.centerPanel = this.compact && !this.phoneLandscape;
    this.strip = this.portrait && (width > 650 || height < 741);
    this.inline = this.compact || this.strip;
    this.header = this.compact ? 42 : 48;
    this.navBottom = launcherDockMargin(bottom, this.phoneLandscape);
    this.navHeight = 56;

    // 旧系统是全宽标签栏，先从可用画布扣除它。新系统的胶囊可以和右侧面板并排。
    const reserved = floating ? 0 : 52 + Math.max(0, bottom);
    const inset = Math.max(12, Math.min(22, Math.round(height * 0.043)), top, floating ? bottom - 12 : 0);
    const dock = shoreDockWidth(width);
    const space = (width - dock) / 2 - inset - 10;
    const available = height - reserved - 2 * inset;
    this.sidePanel = this.phoneLandscape && width >= 520 && height >= 240 && space >= 156 && available >= 216;
    this.navWidth = this.sidePanel ? dock : Math.min(width, 256);
    this.navLeft = (width - this.navWidth) / 2;
    this.panelTop = 0;
    this.rail = 0;
    this.icon = 0;
    this.railTitleY = 0;
    if (this.sidePanel) {
      // 右边缘固定。面板内的留白也参与避让指示条，顶部、底部和右侧使用同一个外边距。
      this.panelTop = inset;
      this.panelBottom = inset + reserved;
      this.panelEnd = inset;
      this.panelMax = available;
      this.panel = Math.min(Math.max(209, Math.min(329, Math.round(width * 0.316))),
        Math.floor(height * 0.782), space);
      this.pad = Math.max(12, Math.min(21, Math.round(height * 0.0455),
        Math.floor((this.panel - 132) / 2), available - 203));
      this.tight = this.panel < 215 || available < 300;
      this.launch = Math.max(44, Math.min(56, Math.round(height * 0.1335), available - 159 - this.pad));
      // 窄栏由固定按钮高度和两侧内边距反推。改变宽度时主行动的右、下两条边始终不动。
      this.rail = this.launch + 2 * this.pad;
      // 账号、摘要和内边距先扣除。紧凑侧栏给标题预留两行，同时至少留下 44 vp 给封面与切换箭头。
      const versionRoom = available - this.launch - (this.tight ? 86 + this.pad : 91 + this.pad * 2);
      this.titleHeight = this.tight ? Math.min(36, versionRoom - 44) : 48;
      const iconRoom = versionRoom - this.titleHeight;
      this.icon = Math.max(42, Math.min(86, Math.round(available * 0.24), this.panel - 2 * this.pad - 84, iconRoom));
      // 窄栏文字跟在缩小的贴图下方，避免沿用完整版的大图高度而空出一整段间距。
      this.railTitleY = 54 - versionRoom / 2;
      this.top = inset;
      this.headerInset = inset + 5;
      this.showLibrary = false;
    } else {
      this.headerInset = Math.max(12, Math.min(64, width * (this.portrait ? .047 : .035)));
      this.top = Math.max(0, top) + (this.compact ? 4 : 10);
      this.panelEnd = this.compact ? Math.max(14, width * 0.034) : Math.max(16, Math.min(64, width * 0.034));
      if (this.portrait) {
        this.panel = Math.max(1, Math.min(width - 2 * this.headerInset, this.strip ? 536 : 435));
        this.panelEnd = (width - this.panel) / 2;
      } else if (this.compact) {
        this.panel = Math.max(176, Math.min(width * 0.448, Math.max(218, Math.min(309, width * 0.333))));
      } else {
        this.panel = Math.max(260, Math.min(400, width * 0.296));
      }
      this.tight = this.panel < 265 || (this.strip && this.panel < 424);
      this.pad = this.tight ? 10 : this.portrait ? 14 : this.compact ? 15 : 17;
      this.launch = this.compact ? 48 : this.portrait ? 49 : 52;
      const hadLibrary = !this.portrait && this.panel >= 216;
      this.showLibrary = hadLibrary && !this.phoneLandscape;
      if (this.phoneLandscape) {
        // 极窄或极矮的小窗沿用原短卡，完整保留切换、详情与启动入口。
        if (hadLibrary) this.panel -= (this.compact || this.panel < 288 ? this.launch : 85) + 9;
        this.panelEnd = Math.max(12, Math.min(this.panelEnd, this.navLeft - this.panel - 12));
      }
      this.panelBottom = this.portrait || width - this.panelEnd - this.panel <= this.navLeft + this.navWidth + 10 ?
        this.navBottom + this.navHeight + 12 : this.navBottom;
      if (this.phoneLandscape) this.panelBottom = Math.max(this.panelBottom, reserved);
      this.panelMax = Math.max(1, this.height - this.top - this.header -
        (this.centerPanel ? this.navBottom + this.navHeight + 8 : this.panelBottom + 10));
    }
    this.toolsInMenu = this.navLeft < (this.portrait ? 55 : 159);
    this.roundTools = this.portrait || this.toolsInMenu;
    this.toolInset = this.toolsInMenu ? this.headerInset : this.portrait ?
      Math.min(this.headerInset, this.navLeft - 50) : Math.max(6, Math.min(this.headerInset - 6, this.navLeft - 145));
    const toolBottom = this.phoneLandscape ? Math.max(this.navBottom, reserved) : this.navBottom;
    this.toolY = this.toolsInMenu ? this.top + this.header + 4 : this.height - toolBottom - 48;
  }
}

/** 开屏只给当前首页纹理预绘资格，其他首页观察者仍等归位结束。 */
export enum ShoreOpening { Live, Covered, Revealing }

/** 透明面板不改变壁纸状态。遮满屏幕时只睡眠，保留最后的真实画面，游戏接管或宿主销毁才释放。 */
export enum SceneWork { Release, Sleep, Draw }
export function sceneWork(alive: boolean, foreground: boolean, host: boolean, home: boolean, blocked: boolean,
  released: boolean, opening: ShoreOpening = ShoreOpening.Live): SceneWork {
  if (!alive || released) return SceneWork.Release;
  return foreground && host && (home || opening !== ShoreOpening.Live) && !blocked ? SceneWork.Draw : SceneWork.Sleep;
}
