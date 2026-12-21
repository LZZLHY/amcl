import { fileIo as fs } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { isVersionInstalled, MC_INSTALL_PENDING } from 'commons';
import { safeBaseName } from '../modloader/MavenUtils';
import { mergeVersionOrder } from './VersionOrdering';

/** 当前存储根的本地快照；读取本身不写选中版本、偏好、活动或页面状态。 */
export interface LocalVersionInventory {
  installed: string[];
  orphans: string[];
  error: string;
  committedPending?: string[];
}

// 首显库存和提交前即时复核共用元数据资格，不能只按 JAR 大小猜测实例。
function validInstanceJson(text: string): boolean {
  const json = JSON.parse(text) as Record<string, Object>;
  return !!json && typeof json['id'] === 'string' && (json['id'] as string).length > 0 &&
    ((typeof json['mainClass'] === 'string' && (json['mainClass'] as string).length > 0) ||
     (typeof json['inheritsFrom'] === 'string' && (json['inheritsFrom'] as string).length > 0));
}

/** 只复核单个明确目标，列表首次扫描仍异步执行。目录、JAR 或版本描述替换后旧准备结果失效。 */
export function installedTargetIdentity(root: string, name: string): string {
  if (!root || !name || name.startsWith('.') || name === 'download-temp' || name.includes('/') || name.includes('\\')) return '';
  try {
    const dir = root + '/versions/' + name;
    const file = dir + '/' + name;
    const directory = fs.lstatSync(dir), jar = fs.lstatSync(file + '.jar'), json = fs.lstatSync(file + '.json');
    if (!directory.isDirectory() || directory.isSymbolicLink() || !jar.isFile() || jar.isSymbolicLink() ||
      !json.isFile() || json.isSymbolicLink() || !isVersionInstalled(root, name) ||
      !validInstanceJson(fs.readTextSync(file + '.json'))) return '';
    // SDK 的 ino / mtimeNs 是 bigint。直接 JSON.stringify 会抛异常，转成 number 又会丢失高位。
    return JSON.stringify([root, name, String(directory.ino), String(jar.ino), String(jar.size),
      String(jar.mtimeNs ?? jar.mtime), String(json.ino), String(json.size), String(json.mtimeNs ?? json.mtime)]);
  } catch (_) { return ''; }
}

/** 读取与首页一致的 JAR/元数据判据，保留旧安装及残留目录，最后应用用户保存的顺序。 */
export async function readLocalVersionInventory(root: string, currentOrder: () => string[]): Promise<LocalVersionInventory> {
  const versionsDir = root + '/versions';
  const versions: string[] = [];
  const orphans: string[] = [];
  const mtimes = new Map<string, number>();
  const committedPending: string[] = [];
  let error = '';
  try {
    let entries = await fs.listFile(versionsDir)
    for (let name of entries) {
      if (name === 'download-temp' || name.startsWith('.')) continue
      let dirPath = versionsDir + '/' + name
      try {
        let dirStat = await fs.stat(dirPath)
        if (!dirStat.isDirectory()) continue
        mtimes.set(name, dirStat.mtime)
      } catch (e) {
        if ((e as BusinessError).code !== 13900002) error = (e as Error).message
        continue
      }

      // 判定规则 (2026-05-05 加强): 一个版本"真已安装" 当且仅当 同时满足:
      //   1. <id>.jar 存在且 > 1 MB
      //   2. <id>.json 存在且是合法 JSON, 且含 id 字段 + (mainClass 或 inheritsFrom)
      // 任一不满足 → orphan. 这样能识别出旧 DownloadTask bug 产生的
      // versions/<gameVersion>/<gameVersion>.jar (只有 vanilla jar 没有完整启动 JSON) 这种"假原版"残留.
      let jarPath = dirPath + '/' + name + '.jar'
      let jsonPath = dirPath + '/' + name + '.json'
      let jarOk = false
      try {
        let stat = await fs.stat(jarPath)
        jarOk = stat.size > 1024 * 1024
      } catch (e) { /* jar missing */ }

      let jsonOk = false
      if (jarOk) {
        try {
          jsonOk = validInstanceJson(await fs.readText(jsonPath));
        } catch (e) { /* json missing or malformed */ }
      }

      // 安装意图拥有的目录不得作为残留交给删除入口。成功提交后可列为可用，旧实例仍按原 JSON 条件判断。
      try {
        await fs.lstat(dirPath + '/' + MC_INSTALL_PENDING);
        if (!(jarOk && jsonOk && isVersionInstalled(root, name))) continue;
        committedPending.push(name);
      } catch (e) {
        if ((e as BusinessError).code !== 13900002) {
          error = (e as Error).message;
          continue;
        }
      }
      if (jarOk && jsonOk) {
        versions.push(name)
      } else {
        orphans.push(name)
      }
    }
  } catch (e) {
    if ((e as BusinessError).code !== 13900002) error = (e as Error).message
  }
  const result: LocalVersionInventory = { installed: mergeVersionOrder(versions, mtimes, currentOrder()), orphans: orphans, error: error };
  if (committedPending.length) result.committedPending = committedPending;
  return result;
}

/** 输入框与提交时使用同一文件名规则。底层任务仍负责目录归属和执行期独占校验。 */
export function versionInstallNameError(root: string, name: string): string {
  if (name.length === 0) return '版本名称不能为空';
  if (name.length > 64) return '版本名称不能超过 64 个字符';
  for (let i = 0; i < name.length; i++) {
    if ('/\\:*?"<>|'.includes(name[i])) return '不能包含字符: ' + name[i];
  }
  if (safeBaseName(name) !== name || name.startsWith('.') || name === 'download-temp') return '版本名称无效';
  return isVersionInstalled(root, name) ? '版本 ' + name + ' 已存在' : '';
}
