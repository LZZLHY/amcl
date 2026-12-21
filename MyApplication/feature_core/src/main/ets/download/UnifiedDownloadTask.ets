/**
 * UnifiedDownloadTask.ets — 统一下载任务模型（2026-05-22）
 *
 * 该文件定义所有"用户可见的下载任务"在 UI 层的统一表示，使
 * MC 版本 / 模组 / 光影 / 资源包 / 数据包 / 整合包 / JDK 七类
 * 下载在 `DownloadTasksSheet` 里拥有一致的卡片样式 + 一致的操作集。
 *
 * 设计要点：
 *   - `UnifiedTaskView` 用 `@Observed` —— 让 TaskCard 用 `@ObjectLink` 直接订阅
 *     单个任务的字段刷新，避免每次进度 tick 都要重建整个列表
 *   - `UnifiedDownloadAdapter` 是适配器接口（不是基类）—— 三种 adapter
 *     （McVersionTask / ResourceInstallTask / JdkInstallTask）各自包装一种
 *     底层任务，对外暴露统一的 start/cancel/pause/resume/retry/canXxx API
 *
 * 相关文档：docs/guides/download-multi-task-design.md § 零
 * 设计源文件：docs/design/download_tasks_sheet.pen
 */

/** 版本和整合包共用的原地更新阶段行。每行只代表一个步骤，汇总不把状态事件计成文件。 */
@Observed
export class PhaseDetailModel {
  /** 阶段身份稳定，分组由安装计划提供。默认空分组沿用普通版本的平铺列表。 */
  group: string = '';
  unit: string = '';
  phase: string;
  label: string;
  status: string;
  current: number;
  total: number;
  message: string;
  /** 各分支独立更新。文件数、字节和速度不混为同一单位。 */
  fraction: number = 0;
  bytesDone: number = 0;
  bytesTotal: number = 0;
  speedBps: number = 0;
  etaSeconds: number = -1;
  estimated: boolean = false;
  /** 本分支的端到端快照，以分支最新事实覆盖，不能将连续回调的累计值相加。 */
  verifiedBytes: number = 0;
  verifiedFiles: number = 0;
  receivedBytes: number = 0;
  cachedBytes: number = 0;
  /** 仅用于界面展示的文件基本名和无新增字节的时间。等待时长不能推断出失败或重试次数。 */
  currentFile: string = '';
  idleSeconds: number = 0;

  constructor(phase: string, label: string, status: string = 'pending',
              current: number = 0, total: number = 0, message: string = '') {
    this.phase = phase;
    this.label = label;
    this.status = status;
    this.current = current;
    this.total = total;
    this.message = message;
  }
}

/** 所有下载在 sheet 中的统一类别。决定卡片色 / 图标 / 进度条颜色。 */
export enum TaskCategory {
  MC_VERSION = 'mc',         // 蓝色 ⛏ Minecraft（多阶段）
  MOD = 'mod',               // 紫色 🧩 拼图块
  SHADER = 'shader',         // 靛蓝 ✨ 闪光
  RESOURCE_PACK = 'rpack',   // 粉色 🎨 调色板
  DATAPACK = 'datapack',     // 青色 📜 卷轴
  MODPACK = 'modpack',       // 橙色 📦 礼盒
  JDK = 'jdk',               // 红橙 ☕ 咖啡杯
  APP_UPDATE = 'app_update', // 应用更新安装包；使用主题主色，与游戏下载分开识别。
  GAME_EXPORT = 'game_export', // 导出电脑依赖准备；不是游戏下载/安装成功。
}

/** 稳定的恢复策略由执行适配器声明，排队取消或兜底错误不能凭空制造内部重试能力。 */
export enum TaskRetryStrategy {
  INTERNAL = 'internal', EXTERNAL_UPDATE = 'external-update', EXTERNAL_EXPORT = 'external-export', NONE = 'none'
}

/** 任务在 sheet 中可见的统一状态。 */
export enum UnifiedTaskState {
  WAITING = 'waiting',       // 在 registry 队列里，未启动
  PREPARING = 'preparing',   // 已启动但还没开始拉文件（取版本元、解析依赖）
  DOWNLOADING = 'downloading',
  EXTRACTING = 'extracting', // JDK / modpack zip 解压
  VERIFYING = 'verifying',   // SHA-256 / 完整性
  PAUSED = 'paused',
  DONE = 'done',
  ERROR = 'error',
  ABORTED = 'aborted',
}

/**
 * 判定是否为**活跃态**（任务正在跑，不含 PAUSED）。
 *
 * 用法语义："任务能否被暂停 / 是否在执行"。UI 上"取消+暂停"按钮组的判定。
 *
 * 注意：如果你想问"任务是否还没结束（含暂停）"，请用 `isInProgressState`。
 */
export function isActiveState(s: string): boolean {
  return s === UnifiedTaskState.PREPARING
      || s === UnifiedTaskState.DOWNLOADING
      || s === UnifiedTaskState.EXTRACTING
      || s === UnifiedTaskState.VERIFYING;
}

/**
 * 判定是否为**进行中**（活跃 + 暂停）—— 任务尚未到终态、尚未离开队列。
 *
 * B-5 修复（2026-05-26）：原本各调用方在 `isActiveState() || PAUSED` 处复制了
 * 4 次，语义易漂移。统一收口到本函数，给 aggregateProgress / activeCount 等
 * 统计性场景用。详见 docs/self-inspection/2026-05-26_AMCL_多任务下载并发缺陷诊断.md §B-5
 *
 * 注意：本函数**不**包括 WAITING（"已 enqueue 但还没轮到跑"），需要 WAITING
 * 的调用方仍要单独 `|| state === WAITING`。
 */
export function isInProgressState(s: string): boolean {
  return isActiveState(s) || s === UnifiedTaskState.PAUSED;
}

/** 判定是否为终态。 */
export function isTerminalState(s: string): boolean {
  return s === UnifiedTaskState.DONE
      || s === UnifiedTaskState.ERROR
      || s === UnifiedTaskState.ABORTED;
}

/**
 * Sheet 用的统一任务视图。`@Observed` 让 TaskCard `@ObjectLink` 它后
 * 单字段刷新即可重绘卡片，无需父组件重建数组。
 */
@Observed
export class UnifiedTaskView {
  /** registry 内唯一 key（"mc:1.20.4" / "mod:sodium-0.5.8" / "jdk:17"） */
  id: string = '';
  category: TaskCategory = TaskCategory.MC_VERSION;
  /** 卡片标题（"Minecraft 1.20.4" / "Sodium" / "JDK 17"） */
  title: string = '';
  /** 副标题（"Fabric 0.16.10 · 285 MB" / "+ 2 依赖" / "OpenJDK 17.0.13-ohos-4"） */
  subtitle: string = '';
  /** 远程图标 URL（模组/资源的项目图标）；为空时卡片回退用分类图标。 */
  iconUrl: string = '';

  state: string = UnifiedTaskState.WAITING;
  /** 0-100；waiting 状态时为 0。多阶段任务为工作量估算，终态 DONE 必须为 100。 */
  progress: number = 0;
  /** true 表示当前百分比是阶段/工作量估算，而非端到端精确字节比。 */
  progressEstimated: boolean = false;
  /** 归档未展开前未知安装分母。阶段仍显示真实字节，整包不展示误导性的零进度。 */
  progressPending: boolean = false;
  /** 分阶段安装有独立的计划和结果，不能用正在传输的字节数给整个任务重新加权。 */
  phaseWeighted: boolean = false;
  /** 任务详情、卡片和具名查询读取同一批稳定对象。列表仅在计划组成变化时替换。 */
  stages: PhaseDetailModel[] = [];
  /** 只在子阶段对象替换时递增，普通进度刷新保留已有行引用。 */
  stageGeneration: number = 0;
  /** 已交付但仍有缺件时，任务状态与补齐入口分别保留。 */
  missingCount: number = 0;
  /** 从持久计划找回的卡片尚未领取执行资格。用户恢复前不发网络请求、不阻止应用更新。 */
  restored: boolean = false;
  /** 清理历史不能静默丢弃可恢复的整合包或它的本地输入。 */
  resumableInstall: boolean = false;
  /** 并行任务的累计处理量及已知计划量，独立于兼容接口的活动分支快照。 */
  processedBytes: number = 0;
  plannedBytes: number = 0;
  verifiedBytes: number = 0;
  verifiedFiles: number = 0;
  /** 任务收到的正文写入量、校验命中的本地字节。共享批次的传输量不重复分摊给各个任务。 */
  receivedBytes: number = 0;
  cachedBytes: number = 0;
  /** 运行中取消已受理，原状态和执行预约保持到真正收尾。 */
  cancelling: boolean = false;
  /** 当前活跃阶段 / 主文件名（"libraries (32/47)" / "fabric-api-0.91.3.jar"） */
  currentLabel: string = '';

  /** 字节进度。bytesTotal=0 表示未知 */
  bytesDone: number = 0;
  bytesTotal: number = 0;
  /** 文件计数。filesTotal=0 表示单文件任务 */
  filesDone: number = 0;
  filesTotal: number = 0;
  speedBps: number = 0;
  etaSeconds: number = -1;   // -1 = 未知
  durationMs: number = 0;
  startedAtMs: number = 0;
  /**
   * 构造任务时固定的领域信息。Registry统一开账，页面不再凭task id猜实例和类别；
   * 重试保留这些输入并取得新startedAtMs，依赖文件仍继承父事务。
   */
  activityCategory: string = '';
  activityGameVersion: string = '';
  activityMcDir: string = '';
  activityLoaderType: string = '';
  activityLoaderVersion: string = '';
  /** 明确的上次尝试/父任务身份；只由入队调用方或 retry 操作设置，不按标题猜关系。 */
  parentActivityId: number = 0;
  activityRelation: string = '';
  /** 导出准备的原任务身份；恢复必须重新检查并另存，不能复用旧目标URI。 */
  exportTaskId: string = '';
  /** 仅用于恢复导出页面的固定源身份，不包含或延长Document Picker目标授权。 */
  exportMcRoot: string = '';
  exportVersionId: string = '';
  exportVersionIsolation: boolean = true;

  /** 可执行的操作（决定卡片右侧按钮组）。 */
  canPause: boolean = false;
  canResume: boolean = false;
  canCancel: boolean = false;
  canRetry: boolean = false;
  /** 应用更新或游戏导出需重新检查原业务授权，UI显示完整流程入口而非adapter内部retry。 */
  canRecoverExternally: boolean = false;
  retryStrategy: TaskRetryStrategy = TaskRetryStrategy.INTERNAL;
  /** MC 整版有 6 阶段详情；JDK 有 3 阶段；mod 有文件级 */
  canViewDetail: boolean = false;
  /** 整合包清单准备完成、尚未确认内容；详情显示确认表单而不是普通继续按钮。 */
  requiresConfirmation: boolean = false;

  /** 仅 ERROR 态：错误类型（"Network" / "Sha1Mismatch"）+ 文案 */
  errorKind: string = '';
  errorMessage: string = '';

  /** 队列位置（仅 WAITING 态使用，1-based） */
  queuePosition: number = 0;
}

/** 整合包进入本地交付后，已收齐的传输字节不能再代表安装进度。列表与详情共用阶段事实。 */
export function isModpackPublishing(view: UnifiedTaskView): boolean {
  return view.category === TaskCategory.MODPACK && isActiveState(view.state) &&
    view.stages.some((row: PhaseDetailModel): boolean => row.status === 'running' &&
      (row.phase === 'activate' || row.phase === 'overrides' || row.phase === 'commit'));
}

/**
 * 适配器接口。Registry 仅持有 adapter 引用；adapter 自己 hold underlying
 * task（DownloadTask / ModInstaller invocation / JdkManager invocation）。
 *
 * 生命周期约定：
 *   - 构造 adapter 时已经预填好 view（title / subtitle / category）
 *   - registry.enqueue() 调 start()
 *   - adapter 在内部回调里持续刷 view 字段（自动触发 @ObjectLink）
 *   - 终态时 adapter 不要清 view —— 等用户主动清理 / 自动 purge
 */
export interface UnifiedDownloadAdapter {
  readonly view: UnifiedTaskView;
  /** 缺省保持旧游戏下载适配器内部重试；声明后在一次适配器寿命内不能升级。 */
  readonly retryStrategy?: TaskRetryStrategy;

  /** 启动任务。返回 Promise 用于 registry 串联终态 */
  start(): Promise<void>;

  /** 取消（用户主动）。adapter 内部决定是否清理已下文件 */
  cancel(cleanupFiles: boolean): Promise<void>;

  /** 暂停（部分类型不支持，看 view.canPause） */
  pause(): Promise<void>;

  /** 恢复 */
  resume(): Promise<void>;

  /** 重试（仅 ERROR / ABORTED / PAUSED 态可用） */
  retry(): Promise<void>;

  /**
   * 可选 native owner purge hook。返回 false 时 Registry 必须保留 adapter，供稍后重试清理。
   * 老 adapter 无此 hook 时仍只走 dispose，保持结构兼容。
   */
  purgeNativeOwner?: () => boolean;

  /** 销毁 adapter —— registry purge 时调用，给 adapter 一次释放 ArkTS 回调/资源的机会 */
  dispose(): void;
}

// ============================================================
//  纯函数：分类色 + 图标映射 + 状态文本（UI 复用）
// ============================================================

/** 分类对应的主色 token 名（直接给 fill 字符串用）。 */
export function categoryColorToken(c: TaskCategory): string {
  switch (c) {
    case TaskCategory.MC_VERSION:    return '$taskMcBlue';
    case TaskCategory.MOD:           return '$taskModPurple';
    case TaskCategory.SHADER:        return '$taskShaderIndigo';
    case TaskCategory.RESOURCE_PACK: return '$taskRpackPink';
    case TaskCategory.DATAPACK:      return '$taskDatapackTeal';
    case TaskCategory.MODPACK:       return '$taskModpackOrange';
    case TaskCategory.JDK:           return '$taskJdkRedOrange';
    default:                          return '$primary';
  }
}

/** 分类对应的浅色背景 token（徽章背景用）。 */
export function categoryBgToken(c: TaskCategory): string {
  switch (c) {
    case TaskCategory.MC_VERSION:    return '$taskMcBg';
    case TaskCategory.MOD:           return '$taskModBg';
    case TaskCategory.SHADER:        return '$taskShaderBg';
    case TaskCategory.RESOURCE_PACK: return '$taskRpackBg';
    case TaskCategory.DATAPACK:      return '$taskDatapackBg';
    case TaskCategory.MODPACK:       return '$taskModpackBg';
    case TaskCategory.JDK:           return '$taskJdkBg';
    default:                          return '$primaryLight';
  }
}

/** 状态对应的中文文案（用于 TaskCard 状态行）。 */
export function stateLabel(s: string): string {
  switch (s) {
    case UnifiedTaskState.WAITING:     return '等待中';
    case UnifiedTaskState.PREPARING:   return '准备中';
    case UnifiedTaskState.DOWNLOADING: return '下载中';
    case UnifiedTaskState.EXTRACTING:  return '解压中';
    case UnifiedTaskState.VERIFYING:   return '校验中';
    case UnifiedTaskState.PAUSED:      return '已暂停';
    case UnifiedTaskState.DONE:        return '已完成';
    case UnifiedTaskState.ERROR:       return '失败';
    case UnifiedTaskState.ABORTED:     return '已取消';
    default:                            return s;
  }
}

/** 分类对应的中文短标签（用于副标题前缀）。 */
export function categoryLabel(c: TaskCategory): string {
  switch (c) {
    case TaskCategory.MC_VERSION:    return 'Minecraft';
    case TaskCategory.MOD:           return '模组';
    case TaskCategory.SHADER:        return '光影';
    case TaskCategory.RESOURCE_PACK: return '资源包';
    case TaskCategory.DATAPACK:      return '数据包';
    case TaskCategory.MODPACK:       return '整合包';
    case TaskCategory.JDK:           return 'JDK';
    case TaskCategory.APP_UPDATE:    return '应用更新';
    case TaskCategory.GAME_EXPORT:   return '导出准备';
    default:                          return '';
  }
}

/**
 * 固定大小的普通传输按字节加权。队列包含分阶段任务时按任务等权，避免可变在途量导致整体进度倒退。
 * Registry 给 FAB 提供"全局进度"用。
 */
export function aggregateProgress(views: UnifiedTaskView[]): number {
  let actives: UnifiedTaskView[] = [];
  for (let v of views) {
    if (!v.restored && isInProgressState(v.state)) {
      actives.push(v);
    }
  }
  if (actives.length === 0) return 0;
  // 按 bytesTotal 加权
  let totalWeight = 0;
  let weightedSum = 0;
  let anyKnown = false;
  for (let v of actives) {
    if (v.bytesTotal > 0) {
      anyKnown = true;
      totalWeight += v.bytesTotal;
      weightedSum += v.bytesTotal * v.progress;
    }
  }
  if (anyKnown && totalWeight > 0 && !actives.some((v: UnifiedTaskView): boolean => v.phaseWeighted)) {
    return weightedSum / totalWeight;
  }
  // 全部未知字节 → 等权重
  let sum = 0;
  for (let v of actives) sum += v.progress;
  return sum / actives.length;
}
