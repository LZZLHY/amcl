/** 用户主动请求的上传节选。只处理已冻结脱敏副本，原始账本不变。 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { EvidenceExportSnapshot, FrozenEvidenceFile, sealEvidenceExportSnapshot } from './EvidenceExportSnapshot';
import { EvidenceTextCursor, evidenceTextDigest, writeEvidenceTextAtomic } from './EvidenceIo';
import { allocateExportBudget, ExportPartDemand } from './LogExportBudget';
import { utf8ByteLength } from './LogExport';
import { ensureDirSync, removeDirRecursive } from './FileUtils';

function priority(file: FrozenEvidenceFile): number {
  if (file.role === 'crash-report' || file.role === 'jvm-fatal' || file.role === 'system-crash') return 0;
  if (file.role === 'minecraft-main') return 1;
  if (file.role === 'launcher' || file.role === 'public-summary') return 2;
  return 3;
}

/** 从一侧按 UTF-8 字节和换行数同时截取。以完整 Unicode 标量为界，允许保留超长行的一部分。 */
function excerptEdge(text: string, bytes: number, breaks: number, tail: boolean): string {
  let index: number = tail ? text.length : 0;
  while (tail ? index > 0 : index < text.length) {
    const code: number = text.charCodeAt(tail ? index - 1 : index);
    const pair: boolean = tail ? code >= 0xdc00 && code <= 0xdfff : code >= 0xd800 && code <= 0xdbff;
    const cost: number = pair ? 4 : code < 128 ? 1 : code < 2048 ? 2 : 3;
    if (bytes < cost || (code === 10 && breaks === 0)) break;
    if (code === 10) breaks--;
    bytes -= cost;
    index += (tail ? -1 : 1) * (pair ? 2 : 1);
  }
  return tail ? text.substring(index) : text.substring(0, index);
}

/** 页游标只保留预算内的头尾，不能为等待一条超长行的换行符而累积整份日志。 */
async function excerptFile(file: FrozenEvidenceFile, bytes: number, lines: number): Promise<string> {
  const separator: string = lines >= 3 ? '\n' : '';
  const marker: string = separator + '[AMCL 用户确认的上传节选：原脱敏文件 ' + file.bytes + ' 字节 / '
    + file.lines + ' 行；保留文件头尾，中间内容省略。完整证据保留在本地。]' + separator;
  const usable: number = bytes - utf8ByteLength(marker);
  if (usable < 16 || lines < 1) throw new Error('节选配额不足以保留文件头尾和省略标志，请改用本地导出');
  const headBytes: number = Math.floor(usable * 0.3);
  const tailBytes: number = usable - headBytes;
  const breaks: number = lines - 1 - separator.length * 2;
  const headBreaks: number = Math.floor(breaks * 0.3);
  const tail: string[] = [];
  let tailLength: number = 0;
  let head: string = '';
  const cursor = new EvidenceTextCursor();
  try {
    await cursor.open(file.path);
    let eof: boolean = false;
    while (!eof) {
      const page = await cursor.read();
      eof = page.eof;
      if (page.text.length === 0) continue;
      // UTF-16 码元数是 UTF-8 字节数的下界。额外至多留一页，最后在完整字符处精确裁切。
      if (head.length < headBytes) head += page.text;
      tail.push(page.text);
      tailLength += page.text.length;
      while (tail.length > 1 && tailLength - tail[0].length >= tailBytes) {
        tailLength -= tail[0].length;
        tail.shift();
      }
    }
  } finally { await cursor.close(); }
  return excerptEdge(head, headBytes, headBreaks, false) + marker
    + excerptEdge(tail.join(''), tailBytes, breaks - headBreaks, true);
}

export async function createEvidenceExcerptSnapshot(original: EvidenceExportSnapshot,
  maxBytes: number, maxLines: number): Promise<EvidenceExportSnapshot> {
  const files: FrozenEvidenceFile[] = original.files.filter((file: FrozenEvidenceFile): boolean => file.name !== '_amcl/evidence-manifest.json');
  const demands: ExportPartDemand[] = files.map((file: FrozenEvidenceFile): ExportPartDemand => {
    return { id: file.name, bytes: file.bytes, priority: priority(file), floorBytes: priority(file) <= 1 ? 32768 : 8192 };
  });
  const lineDemands: ExportPartDemand[] = files.map((file: FrozenEvidenceFile): ExportPartDemand => {
    return { id: file.name, bytes: file.lines, priority: priority(file), floorBytes: 20 };
  });
  // 公开清单保留独立预算，不从某个正文尾部扣除。
  const byteBudget: number = maxBytes - files.length * 2048 - 4096;
  const lineBudget: number = maxLines - files.length * 14 - 32;
  if (byteBudget <= 0 || lineBudget <= 0) throw new Error(files.length > 1
    ? '文件清单已超过服务预算，请减少所选文件' : '服务配额不足以容纳节选清单，请改用本地导出');
  const grants = allocateExportBudget(demands, byteBudget);
  const lineGrants = allocateExportBudget(lineDemands, lineBudget);
  const result: EvidenceExportSnapshot = { activityId: original.activityId, revision: original.revision,
    createdAt: Date.now(), directory: original.directory + '-excerpt-' + Date.now(), digest: '',
    redactionVersion: original.redactionVersion, files: [] };
  try {
    for (let index = 0; index < files.length; index++) {
      const file = files[index];
      const path: string = result.directory + '/' + file.name;
      ensureDirSync(path.substring(0, path.lastIndexOf('/')));
      if (!grants[index].truncated && !lineGrants[index].truncated) {
        fs.copyFileSync(file.path, path);
        result.files.push({ name: file.name, path: path, role: file.role, bytes: file.bytes,
          sourceBytes: file.sourceBytes, digest: file.digest, lines: file.lines, state: file.state, reason: file.reason,
          rawSha256: file.rawSha256, captureMode: file.captureMode, verification: file.verification });
      } else {
        const text: string = await excerptFile(file, grants[index].granted, lineGrants[index].granted);
        writeEvidenceTextAtomic(path, text);
        result.files.push({ name: file.name, path: path, role: file.role, bytes: utf8ByteLength(text),
          sourceBytes: file.sourceBytes, digest: evidenceTextDigest(text), lines: text.split('\n').length,
          state: 'partial', reason: '用户主动生成的上传节选，原始证据保留在本地',
          rawSha256: file.rawSha256, captureMode: 'excerpt', verification: 'excerpt-of-verified-snapshot' });
      }
    }
    // 主概览不得继续声称附件完整；节选与原快照使用不同正文/摘要，AI 同样能看到降级事实。
    const diagnosis = result.files.find((file: FrozenEvidenceFile): boolean => file.name === '_amcl/diagnosis.txt');
    if (diagnosis !== undefined) {
      const text: string = '[AMCL UPLOAD EXCERPT: selected attachments may omit middle ranges; see evidence-manifest.json]\n'
        + fs.readTextSync(diagnosis.path);
      writeEvidenceTextAtomic(diagnosis.path, text);
      diagnosis.bytes = utf8ByteLength(text); diagnosis.lines = text.split('\n').length;
      diagnosis.digest = evidenceTextDigest(text); diagnosis.state = 'partial';
      diagnosis.reason = '上传节选，完整原件保留在本地';
    }
    sealEvidenceExportSnapshot(result);
    return result;
  } catch (e) {
    try { removeDirRecursive(result.directory); } catch (ignored) { /* 尚未创建 */ }
    throw new Error((e as Error).message);
  }
}
