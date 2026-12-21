/**
 * 整合包覆盖文件的后台检查和发布。跨 TaskPool 只传本批路径、写前摘要和大小。
 * 执行环境按层管理写前记录。后台任务不改计划、不持有界面，也不越过目录租约。
 */
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo as fs, hash } from '@kit.CoreFileKit';
import { taskpool } from '@kit.ArkTS';
import { ensureDirSync, MODPACK_PENDING_FILE } from 'commons';
import { disableFilename } from './ModInstaller';
import { safeRelPath } from './ModpackManifest';
import { ModpackOverrideReceipt } from './ModpackInstallSession';

interface Pending { id: string; }
export interface OverrideCheck {
  relative: string;
  size: number;
  digest: string;
  previous: string;
  disabled: string;
}
export interface OverrideWrite {
  disabled: string;
  size: number;
  record: ModpackOverrideReceipt;
}

/** 主安装流程和每个后台批次使用相同的目录所有权判断，不以同名目录代替原实例。 */
export function assertPendingOwner(versionDir: string, id: string): void {
  const path = versionDir + '/' + MODPACK_PENDING_FILE;
  const marker = fs.lstatSync(path);
  if (!marker.isFile() || marker.isSymbolicLink()) throw new Error('安装标记不是普通文件');
  const owner = JSON.parse(fs.readTextSync(path)) as Pending;
  if (owner.id !== id) throw new Error('实例目录属于另一项安装，已停止写入');
}

/** 未发现禁用文件才能按启用名发布。读取失败交给现有失败流程，避免重新启用玩家的模组。 */
export function disabledModTarget(relative: string, target: string): string {
  if (!relative.startsWith('mods/') || !/\.(jar|zip)$/i.test(relative)) return '';
  const disabled = disableFilename(target);
  try {
    const stat = fs.lstatSync(disabled);
    if (!stat.isFile() || stat.isSymbolicLink()) throw new Error('禁用模组不是普通文件：' + relative);
    return disabled;
  } catch (error) {
    const code = String((error as BusinessError).code);
    if (code === '13900002' || code === 'ENOENT') return '';
    throw error as Error;
  }
}

/** 逐层拒绝目标父目录链接；只做字符串包含检查不足以阻止写入被重定向到实例外。 */
export function ensureInstanceParent(root: string, relative: string): void {
  if (safeRelPath(relative) !== relative) throw new Error('实例文件路径不安全');
  let current = root;
  let parts = relative.split('/');
  for (let index = 0; index < parts.length; index++) {
    if (index > 0) current += '/' + parts[index - 1];
    // 外部存储每次 stat 都要跨文件系统。已存在的路径只做一次不跟随链接的检查，
    // 只有明确缺层才创建，创建后仍需核实实际目录（另一个写入者可能已建好）。
    if (isPlainDirectory(current)) continue;
    ensureDirSync(current);
    if (!isPlainDirectory(current)) throw new Error('创建实例文件父目录失败');
  }
}

/** 只有不存在可以交由创建路径处理。链接、权限和设备故障都不能误判为缺层。 */
function isPlainDirectory(path: string): boolean {
  try {
    const entry = fs.lstatSync(path);
    if (!entry.isDirectory() || entry.isSymbolicLink()) throw new Error('实例文件父目录不是普通目录');
    return true;
  } catch (error) {
    const code = String((error as BusinessError).code);
    if (code === '13900002' || code === 'ENOENT') return false;
    throw error as Error;
  }
}

/** 只有明确的不存在能当作空目标。权限、类型和其他 I/O 异常不能授权覆盖。 */
function regular(path: string): boolean {
  try {
    const stat = fs.lstatSync(path);
    if (!stat.isFile() || stat.isSymbolicLink()) throw new Error('覆盖目标不是普通文件');
    return true;
  } catch (error) {
    const code = String((error as BusinessError).code);
    if (code === '13900002' || code === 'ENOENT') return false;
    throw error as Error;
  }
}

/** 不在主线程为每个几百字节的配置分配摘要缓冲区。系统文件摘要按路径读取，不带出文件正文。 */
async function digestOf(path: string): Promise<string> {
  const digest = (await hash.hash(path, 'sha1')).toLowerCase();
  if (!/^[a-f0-9]{40}$/.test(digest)) throw new Error('覆盖内容摘要读取失败');
  return digest;
}

/** 预检只读，不通过父目录链接读取实例外的文件。目录缺失时等提交阶段再建。 */
function parentExists(root: string, rel: string): boolean {
  if (safeRelPath(rel) !== rel) throw new Error('覆盖文件相对路径不安全');
  let current = root;
  const parts = rel.split('/');
  for (let i = 0; i < parts.length; i++) {
    if (i > 0) current += '/' + parts[i - 1];
    if (!isPlainDirectory(current)) {
      if (i === 0) throw new Error('覆盖文件根目录不存在');
      return false;
    }
  }
  return true;
}

export async function inspectBatch(source: string, root: string, id: string, files: string[]): Promise<OverrideCheck[]> {
  assertPendingOwner(root, id);
  const results: OverrideCheck[] = [];
  for (const rel of files) {
    if (taskpool.Task.isCanceled()) throw new Error('已停止覆盖检查');
    const src = source + '/' + rel;
    if (!parentExists(source, rel) || !regular(src)) throw new Error('覆盖来源文件已变化：' + rel);
    const size = fs.lstatSync(src).size;
    const target = root + '/' + rel;
    const present = parentExists(root, rel);
    const disabled = present ? disabledModTarget(rel, target) : '';
    if (disabled && regular(target)) throw new Error('启用和禁用模组同时存在，已保留：' + rel);
    const dst = disabled || target;
    const digest = await digestOf(src);
    const previous = present && regular(dst) ? await digestOf(dst) : '';
    results.push({ relative: rel, size: size, digest: digest, previous: previous, disabled: disabled });
  }
  return results;
}

/** 必须等本批每次刷盘及关闭返回，才可以向主安装器报告写入成功。 */
function syncEntry(path: string, dir: boolean): void {
  const handle = fs.openSync(path, (dir ? fs.OpenMode.READ_ONLY : fs.OpenMode.READ_WRITE) | fs.OpenMode.NOFOLLOW);
  try { fs.fsyncSync(handle.fd); } finally { fs.closeSync(handle); }
}

export async function publishBatch(source: string, root: string, id: string, batch: OverrideWrite[]): Promise<void> {
  const parents = new Set<string>();
  for (const item of batch) {
    const rel = item.record.path;
    const active = root + '/' + rel;
    const dst = item.disabled || active;
    const src = source + '/' + rel;
    if (!parentExists(source, rel) || !regular(src)) throw new Error('覆盖来源文件已变化：' + rel);
    assertPendingOwner(root, id);
    ensureInstanceParent(root, rel);
    if (disabledModTarget(rel, active) !== item.disabled || (item.disabled && regular(active)))
      throw new Error('模组启用状态发生变化，请重试：' + rel);
    const staging = dst + '.amcl-copy-' + id;
    // 只准复用本安装的普通暂存文件，最终目标在拷贝等待后仍要按写前摘要复核。
    regular(staging);
    await fs.copyFile(src, staging);
    if (!regular(staging) || fs.lstatSync(staging).size !== item.size || await digestOf(staging) !== item.record.sha1)
      throw new Error('覆盖暂存校验失败：' + rel);
    syncEntry(staging, false);
    // 新文件只在改名前检查一次空目标。替换旧文件要先在有效父目录下验摘要，
    // 等摘要返回后与新文件一样重验目录及目标状态；禁止在复制途中重建消失的目录。
    const replacing = item.record.previousSha1.length > 0;
    if (replacing && (!parentExists(root, rel) || !regular(dst) || await digestOf(dst) !== item.record.previousSha1))
      throw new Error('覆盖目标在复制期间发生变化，已保留：' + rel);
    assertPendingOwner(root, id);
    if (!parentExists(root, rel) || regular(dst) !== replacing)
      throw new Error('覆盖目标在提交前发生变化，已保留：' + rel);
    if (disabledModTarget(rel, active) !== item.disabled || (item.disabled && regular(active)))
      throw new Error('复制期间模组启用状态发生变化，请重试：' + rel);
    fs.renameSync(staging, dst);
    parents.add(dst.substring(0, dst.lastIndexOf('/')));
  }
  for (const parent of Array.from(parents)) syncEntry(parent, true);
}
