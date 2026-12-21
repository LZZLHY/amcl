/**
 * FileUtils.ets — 文件操作工具
 */

import { fileIo as fs } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { MC_INSTALL_PENDING, MODPACK_PENDING_FILE } from './InstancePaths';
import { AtomicFileWriter } from './AtomicFileWriter';

const INSTALL_COMMIT_MARKER: string = '.amcl-install-complete';
const INSTALL_COMMIT_TEXT: string = 'amcl-install-v1\n';

/**
 * 统一的版本安装检测标准。
 * 新安装必须存在 durable commit marker、jar > 1MiB、json 非空；旧版本为兼容历史
 * 仍允许 jar+json，但新流水线只在全部阶段成功后写 marker。
 */
export function isVersionInstalled(mcDir: string, versionId: string): boolean {
  let versionDir = mcDir + '/versions/' + versionId;
  // 整合包的基础 JAR 完成不代表整个实例已提交。持久 pending 存在时保持不可启动。
  try { if (fs.lstatSync(versionDir + '/' + MODPACK_PENDING_FILE).isFile()) return false; }
  catch (e) { /* 普通版本和完成后的整合包没有 pending。 */ }
  let jarPath = versionDir + '/' + versionId + '.jar';
  let jsonPath = versionDir + '/' + versionId + '.json';
  try {
    let jar = fs.statSync(jarPath);
    let json = fs.statSync(jsonPath);
    if (!jar.isFile() || !json.isFile() || jar.size <= 1024 * 1024 || json.size <= 0) return false;
    // 历史实例只需读取已知文件，无需列出目录。只有明确缺少标记才允许旧格式回退。
    let pending = true;
    try { fs.lstatSync(versionDir + '/' + MC_INSTALL_PENDING); }
    catch (e) {
      if ((e as BusinessError).code !== 13900002) return false;
      pending = false;
    }
    const path = versionDir + '/' + INSTALL_COMMIT_MARKER;
    let marker: fs.Stat;
    try { marker = fs.lstatSync(path); }
    catch (e) { return !pending && (e as BusinessError).code === 13900002; }
    return marker.isFile() && !marker.isSymbolicLink() && marker.size > 0 &&
      (!pending || fs.readTextSync(path) === INSTALL_COMMIT_TEXT);
  } catch (e) {
    return false;
  }
}

export function writeVersionInstallCommit(mcDir: string, versionId: string): void {
  let versionDir = mcDir + '/versions/' + versionId;
  let markerPath = versionDir + '/' + INSTALL_COMMIT_MARKER;
  let tempPath = markerPath + '.tmp-' + Date.now().toString();
  let file: fs.File | null = null;
  try {
    file = fs.openSync(tempPath, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    if (fs.writeSync(file.fd, INSTALL_COMMIT_TEXT) !== INSTALL_COMMIT_TEXT.length) throw new Error('安装完成标记未写满');
    fs.fsyncSync(file.fd);
    fs.closeSync(file);
    file = null;
    fs.renameSync(tempPath, markerPath);
    let dir = fs.openSync(versionDir, fs.OpenMode.READ_ONLY);
    try { fs.fsyncSync(dir.fd); } finally { fs.closeSync(dir); }
  } catch (e) {
    if (file) { try { fs.closeSync(file); } catch (closeError) { /* */ } }
    try { fs.unlinkSync(tempPath); } catch (cleanupError) { /* */ }
    throw e as Error;
  }
}

export function removeVersionInstallCommit(mcDir: string, versionId: string): void {
  try { fs.unlinkSync(mcDir + '/versions/' + versionId + '/' + INSTALL_COMMIT_MARKER); }
  catch (e) { /* absent */ }
}

/**
 * 幂等递归建目录：目录已存在 = 成功；路径被非目录占用 = 抛错。
 *
 * ⚠️ 背景（2026-07-28 真机定位，JDK 下载点击即失败）：
 *   `fs.mkdirSync(path, true)` 的 recursion **只作用于中间层级**，当【目标目录本身】
 *   已存在时仍抛 EEXIST（"File exists"）。项目里 30+ 处调用点全都靠
 *   `catch (e) { /* exists *\/ }` 吞掉，唯独 JdkInstaller 直接 rethrow，于是
 *   `filesDir/jdk` 一旦存在（任何装过一次 JDK 的设备都存在），第二次下载任何版本的 JDK
 *   都会在**下载开始之前**以 "下载失败: File exists" 终止，UI 无任何进度。
 *
 * 收敛成本函数的意义：
 *   - 语义单一事实源，避免各调用点 catch 语义漂移（有的吞、有的抛）
 *   - 仍然把真错误暴露出来：权限不足 / 磁盘满 / 路径被普通文件占用
 *   - stat→mkdir 之间的并发竞争按"已成为目录即成功"处理（多任务并发建同一父目录）
 */
export function ensureDirSync(dirPath: string): void {
  if (dirPath.length === 0) throw new Error('ensureDirSync: 目录路径为空');
  if (directoryPresent(dirPath)) return;
  try {
    fs.mkdirSync(dirPath, true);
  } catch (e) {
    // 并行写入可能先一步建好同层目录。仅在“已存在”后复查类型，不吞掉磁盘和权限错误。
    const code = String((e as BusinessError).code);
    if ((code === '13900015' || code === 'EEXIST') && directoryPresent(dirPath)) return;
    throw e as Error;
  }
}

/** 同一次 stat 区分目录和文件。分别查询“是否目录”和“是否存在”会把两次查询间
 * 刚建好的目录误判成同名文件。只有明确不存在才允许创建，链接准入由各写入点的 lstat 负责。 */
function directoryPresent(path: string): boolean {
  let entry: fs.Stat;
  try { entry = fs.statSync(path); }
  catch (e) {
    const code = String((e as BusinessError).code);
    if (code === '13900002' || code === 'ENOENT') return false;
    throw e as Error;
  }
  if (!entry.isDirectory()) throw new Error('ensureDirSync: 路径已被非目录占用: ' + path);
  return true;
}

/**
 * 递归删除目录
 */
export function removeDirRecursive(dirPath: string): void {
  try {
    let files = fs.listFileSync(dirPath)
    for (let file of files) {
      let fullPath = dirPath + '/' + file
      try {
        // lstatSync 不跟随符号链接：若用 statSync，指向目录的 symlink 会被判为目录并递归删除
        // 链接目标（可能在 dirPath 之外）。清理解压出的不可信内容时这会造成越界删除。
        let stat = fs.lstatSync(fullPath)
        if (stat.isSymbolicLink()) {
          fs.unlinkSync(fullPath)
        } else if (stat.isDirectory()) {
          removeDirRecursive(fullPath)
        } else {
          fs.unlinkSync(fullPath)
        }
      } catch (e) {
        // 忽略单个文件删除失败
      }
    }
    fs.rmdirSync(dirPath)
  } catch (e) {
    // 忽略
  }
}

/**
 * 检查文件是否存在且非空（size > 0）。
 *
 * 工程注意：本函数曾在 ForgeInstallerUtils 内定义（功能与 utils 模块归属不符），
 * 2026-05-06 收敛到 FileUtils。所有调用方应从 utils/FileUtils 导入。
 */
export function fileExistsAndNonEmpty(path: string): boolean {
  try {
    let st = fs.statSync(path);
    return st.size > 0;
  } catch (e) {
    return false;
  }
}

/**
 * 同步写文本文件（覆盖模式 / RW + CREATE + TRUNC）。
 *
 * 工程注意：原本在 VersionJsonMerger / PreparePhase / ModloaderPhase 各
 * 维护一份 private static writeTextFile（行为完全一致），2026-05-06 收敛
 * 到 FileUtils。所有写 .json / 文本 stub 的场景都应改用此函数。
 *
 * 失败时抛原生异常（fs / 文件系统层），调用方按需 try/catch。
 *
 * 2026-05-23 ArkTS 严格模式：fs.openSync / writeSync / closeSync 都会报
 * 'Function may throw'。包外层 try-catch + hilog + rethrow 保持原行为，
 * 只是多了一行可观测性日志。详见 docs/guides/api-migration-2026-05.md。
 */
export function writeTextFile(path: string, content: string): void {
  let file: fs.File | null = null;
  try {
    file = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    fs.writeSync(file.fd, content);
  } catch (e) {
    hilog.warn(0x0000, 'FileUtils', 'writeTextFile %{public}s failed: %{public}s',
      path, (e as Error).message);
    throw e as Error;
  } finally {
    if (file) {
      try { fs.closeSync(file); } catch (_) { /* ignore close error */ }
    }
  }
}

/**
 * 版本重命名结果。ok=true 表示成功；否则 error 是可直接展示给用户的中文原因。
 */
export interface RenameVersionResult {
  ok: boolean;
  error: string;
}

// 版本目录名禁用字符（路径分隔符 + Windows/通用保留字符）。
// 不限制中文——本项目已统一按 UTF-8 处理路径，中文目录名是受支持的。
const ILLEGAL_VERSION_NAME_CHARS = /[\/\\:\*\?"<>\|]/;

/**
 * 校验用户输入的版本名能否作为 .minecraft/versions/ 下的目录名。
 * 仅做"文件系统安全 + 跨平台合理"的最小约束。
 *
 * @returns 空串 = 合法；否则返回可直接展示的中文错误原因。
 */
export function validateVersionName(name: string): string {
  let n = name.trim();
  if (n.length === 0) return '名称不能为空';
  if (n.startsWith('.') || n === 'download-temp') return '名称不能是隐藏目录或下载暂存目录';
  if (ILLEGAL_VERSION_NAME_CHARS.test(n)) return '名称不能包含 / \\ : * ? " < > |';
  if (n.endsWith('.') || n.endsWith(' ')) return '名称不能以空格或点结尾';
  if (n.length > 120) return '名称过长（≤120 字符）';
  return '';
}

/** 改名只在同一根下交接。恢复时仍核对目录、主 JAR 和旧配置的文件身份。 */
export interface VersionRenamePlan {
  root: string;
  from: string;
  to: string;
  directory: string;
  jar: string;
  json: string;
}

function renameFileId(path: string, directory: boolean = false): string {
  try {
    const st = fs.lstatSync(path);
    if (st.isSymbolicLink() || !(directory ? st.isDirectory() : st.isFile())) throw new Error('实例文件类型已改变');
    // 同一游戏根内移动使用 SDK 公开的 inode。目录内预备文件会改变时间和大小，只有普通文件附加这两项。
    const ino = String(st.ino);
    if (!ino || ino === '0' || ino === 'undefined') throw new Error('实例文件身份不可用');
    const modified: string = st.mtimeNs === undefined ? String(st.mtime) : String(st.mtimeNs);
    return directory ? ino : ino + '/' + String(st.size) + '/' + modified;
  } catch (error) {
    if ((error as BusinessError).code === 13900002) return '';
    throw error as Error;
  }
}

/** 只根据完整读取的旧元数据构造候选。自定义目录下另有真实版本 ID 时保留其值。 */
function renamedJson(original: string, from: string, to: string): string {
  const obj = JSON.parse(original) as Record<string,Object>;
  if (!obj || typeof obj['id'] !== 'string' || (!obj['mainClass'] && !obj['inheritsFrom'])) throw new Error('版本元数据不完整');
  if (obj['id'] !== from) return original;
  obj['id'] = to;
  return JSON.stringify(obj);
}

/** 同时检查内部目标名，避免同名辅助文件被覆盖。 */
export function prepareVersionRename(root: string, from: string, to: string): VersionRenamePlan {
  if (!root || validateVersionName(from) || validateVersionName(to) || from === to || to.trim() !== to) {
    throw new Error('无效的实例名');
  }
  const dir = root + '/versions/' + from;
  const plan: VersionRenamePlan = { root: root, from: from, to: to, directory: renameFileId(dir, true),
    jar: renameFileId(dir + '/' + from + '.jar'), json: renameFileId(dir + '/' + from + '.json') };
  if (!plan.directory || !plan.jar || !plan.json || !isVersionInstalled(root, from) ||
    renameFileId(dir + '/' + MC_INSTALL_PENDING) || renameFileId(root + '/versions/' + to, true) ||
    renameFileId(dir + '/' + to + '.jar') || renameFileId(dir + '/' + to + '.json')) {
    throw new Error('实例未就绪或目标同名文件已存在');
  }
  return plan;
}

/** 目录发布是分界点。旧目录仍在就撤销预备文件，只有已发布且回读一致才切换偏好。 */
export function settleVersionRename(plan: VersionRenamePlan, rollback: boolean = false): boolean {
  const base = plan.root + '/versions/';
  const from = plan.from, to = plan.to;
  if (validateVersionName(from) || validateVersionName(to) || from === to || !plan.directory || !plan.jar || !plan.json) {
    throw new Error('改名记录无效');
  }
  const left = renameFileId(base + from, true), right = renameFileId(base + to, true);
  if ((left && right) || (!left && !right) || (left || right) !== plan.directory) throw new Error('实例目录已变化，保留现场');
  let dir = base + (left ? from : to);
  const oldText = dir + '/' + from + '.json', newText = dir + '/' + to + '.json';
  if (renameFileId(oldText) !== plan.json) throw new Error('原版本元数据已改变');
  const hasNew = renameFileId(newText) !== '';
  if (hasNew && fs.readTextSync(newText) !== renamedJson(fs.readTextSync(oldText), from, to)) {
    throw new Error('目标配置已被修改，保留两份文件');
  }
  if (right) {
    if (!hasNew || renameFileId(dir + '/' + to + '.jar') !== plan.jar || renameFileId(dir + '/' + from + '.jar')) {
      throw new Error('改名后的文件身份不符');
    }
    if (!rollback) return true;
    fs.renameSync(dir, base + from);
    dir = base + from;
  }
  const jar = dir + '/' + from + '.jar', staged = dir + '/' + to + '.jar';
  if (!renameFileId(jar) && renameFileId(staged) === plan.jar) fs.renameSync(staged, jar);
  if (renameFileId(jar) !== plan.jar) throw new Error('无法恢复原实例文件');
  if (hasNew) fs.unlinkSync(dir + '/' + to + '.json');
  return false;
}

/** 仅在偏好持久提交之后清理旧配置。回读不符或外部替换时保留原件。 */
export function finishVersionRename(plan: VersionRenamePlan): void {
  if (settleVersionRename(plan)) fs.unlinkSync(plan.root + '/versions/' + plan.to + '/' + plan.from + '.json');
}

/** 在旧原件仍然可用时完整写入并比对新 JSON，主目录最后改名。中断由同一事务恢复。 */
export function renameVersion(mcDir: string, oldId: string, newIdRaw: string, expected?: VersionRenamePlan): RenameVersionResult {
  let plan: VersionRenamePlan | undefined = undefined;
  try {
    const checked = prepareVersionRename(mcDir, oldId, newIdRaw.trim());
    if (expected && JSON.stringify(checked) !== JSON.stringify(expected)) throw new Error('实例已替换，请重新确认');
    plan = checked;
    const dir = mcDir + '/versions/' + oldId;
    const from = dir + '/' + oldId, to = dir + '/' + checked.to;
    const text = renamedJson(fs.readTextSync(from + '.json'), oldId, checked.to);
    AtomicFileWriter.write(to + '.json', text);
    if (fs.readTextSync(to + '.json') !== text || renameFileId(from + '.jar') !== checked.jar ||
      renameFileId(from + '.json') !== checked.json || renameFileId(to + '.jar') ||
      renameFileId(mcDir + '/versions/' + checked.to, true)) throw new Error('实例文件在改名期间变化');
    fs.renameSync(from + '.jar', to + '.jar');
    fs.renameSync(dir, mcDir + '/versions/' + checked.to);
    if (!settleVersionRename(checked)) throw new Error('实例改名没有完成');
    if (!expected) finishVersionRename(checked);
    return { ok: true, error: '' };
  } catch (error) {
    if (plan) {
      try { settleVersionRename(plan, true); }
      catch (_) { return { ok: false, error: '未能确认改名回滚，请保留原文件并重试' }; }
    }
    return { ok: false, error: '重命名失败：' + (error as Error).message };
  }
}

/**
 * 统计目录下匹配若干扩展名的文件数（不递归）。
 *
 * 用途：HomeTab Quick Stats、VersionManagerSheet 详情资源格、InstalledResourcesSheet 行数
 *      统一走这一份扫描，确保三处的"已装数量"语义一致。
 *
 * 行为：
 *   - 目录不存在 / 权限错误：返回 0，不抛
 *   - 大小写不敏感（filename → toLowerCase 再 endsWith）
 *   - 优先匹配最长扩展名，避免 `.jar.disabled` 既被 `.jar` 命中又被 `.jar.disabled` 命中
 *
 * @param dir 目标目录绝对路径，不带尾部 /
 * @param extensions 要计入的扩展名列表（如 ['.jar', '.jar.disabled']）。空数组返回 0。
 */
export function countFilesWithExtensions(dir: string, extensions: string[]): number {
  if (extensions.length === 0) return 0;
  let entries: string[] = [];
  try {
    entries = fs.listFileSync(dir);
  } catch (e) {
    return 0;
  }
  let count = 0;
  for (let name of entries) {
    let lower = name.toLowerCase();
    let bestExt = '';
    for (let ext of extensions) {
      if (lower.endsWith(ext) && ext.length > bestExt.length) bestExt = ext;
    }
    if (bestExt.length > 0) count++;
  }
  return count;
}
