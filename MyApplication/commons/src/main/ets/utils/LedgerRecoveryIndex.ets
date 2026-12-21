/**
 * 诊断恢复专用的派生小索引。每份原始文件仍是事实源，缓存丢失、低精度或读写中断
 * 只会增加后台核验。两个进程无需共同覆盖一个队列，也不在游戏派发线程刷索引。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { ensureEvidenceDirectoryAsync, evidenceTextDigest, writeEvidenceTextAtomicAsync } from './EvidenceIo';

interface IndexEnvelope { schema: number; directory: string; body: string; digest: string; }

/** 每个调用者有固定索引名。完整包络和目录身份都吻合才接受派生行。 */
export async function readRecoveryIndex<T>(filesDir: string, name: string): Promise<T[]> {
  try {
    const path = filesDir + '/logs/recovery/' + name;
    const stat = await fs.stat(path);
    if (!stat.isFile() || stat.size > 8 * 1024 * 1024) return [];
    const envelope = JSON.parse(await fs.readText(path)) as IndexEnvelope;
    if (envelope.schema !== 1 || envelope.directory !== filesDir || typeof envelope.body !== 'string'
      || evidenceTextDigest(name + '\n' + envelope.body) !== envelope.digest) return [];
    const rows = JSON.parse(envelope.body) as T[];
    return Array.isArray(rows) ? rows : [];
  } catch (_) { return []; }
}

/** 索引不参与原件提交资格，写失败时继续使用真实来源，下一次可重建。 */
export async function saveRecoveryIndex<T>(filesDir: string, name: string, rows: T[]): Promise<void> {
  try {
    const body = JSON.stringify(rows);
    if (body.length > 3 * 1024 * 1024) return;
    const envelope: IndexEnvelope = { schema: 1, directory: filesDir, body: body, digest: evidenceTextDigest(name + '\n' + body) };
    await ensureEvidenceDirectoryAsync(filesDir + '/logs/recovery');
    await writeEvidenceTextAtomicAsync(filesDir + '/logs/recovery/' + name, JSON.stringify(envelope));
  } catch (_) { /* 索引加速失败不能改变游戏结局和原件。 */ }
}

/** 已发表的私有元数据以 inode 和纳秒 ctime/mtime 辨别。缺席单列，其他未知一律复核原件。 */
export async function recoveryPathVersion(path: string): Promise<string> {
  try {
    const st = await fs.lstat(path);
    if (st.isSymbolicLink() || st.mtimeNs === undefined || st.ctimeNs === undefined) return '';
    return String(st.ino) + '/' + String(st.size) + '/' + String(st.ctimeNs) + '/' + String(st.mtimeNs);
  } catch (error) { return (error as BusinessError).code === 13900002 ? '-' : ''; }
}
