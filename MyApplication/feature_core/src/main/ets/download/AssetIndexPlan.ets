/**
 * 单个 TaskPool 作业生成资源计划。只传文件名、预期元数据和可选新正文，避免把解析出的
 * 数千个 JS 对象带回 UI。新正文只写请求专属的暂存路径，发布权仍归等待方。
 */
import { taskpool, util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';

interface AssetEntry { hash: string; size: number; }
interface AssetIndexContent {
  objects: Record<string, AssetEntry>;
  virtual?: boolean;
  map_to_resources?: boolean;
}

/** 现代布局去重到真实的内容对象。命名布局保留全部名称，包括多个名称共用相同摘要的情形。 */
export interface AssetIndexPlan {
  valid: boolean;
  virtual: boolean;
  mapped: boolean;
  logicalCount: number;
  /** 仅供整批进度展示；缺少大小时为 -1，校验始终使用每个对象的原始行。 */
  totalBytes: number;
  count: number;
  rows: string;
  names: string[];
}

@Concurrent
function inspectIndex(path: string, expectedSha1: string, expectedSize: number, body: string): AssetIndexPlan {
  const plan: AssetIndexPlan = { valid: false, virtual: false, mapped: false, logicalCount: 0, totalBytes: 0, count: 0, rows: '', names: [] };
  if (body.length > 0) {
    const staging = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      const bytes = new util.TextEncoder().encodeInto(body);
      let pos = 0;
      while (pos < bytes.length) {
        const written = fs.writeSync(staging.fd, pos === 0 ? bytes.buffer : bytes.slice(pos).buffer);
        if (written <= 0 || written > bytes.length - pos) throw new Error('资源索引写入不完整');
        pos += written;
      }
      fs.fsyncSync(staging.fd);
    } finally { fs.closeSync(staging); }
  }
  try {
    const before = fs.lstatSync(path);
    if (!before.isFile() || before.isSymbolicLink() || before.size <= 0 || before.size > 64 * 1024 * 1024 ||
      (expectedSize > 0 && expectedSize !== before.size)) return plan;
    const bytes = new Uint8Array(before.size);
    const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      const opened = fs.statSync(file.fd);
      if (!opened.isFile() || opened.ino !== before.ino || opened.size !== before.size) return plan;
      let pos = 0;
      while (pos < bytes.length) {
        const buffer = pos === 0 ? bytes.buffer : new ArrayBuffer(bytes.length - pos);
        const read = fs.readSync(file.fd, buffer, { offset: pos, length: bytes.length - pos });
        if (read <= 0 || read > bytes.length - pos) return plan;
        if (pos > 0) bytes.set(new Uint8Array(buffer, 0, read), pos);
        pos += read;
      }
    } finally { fs.closeSync(file); }
    // 校验和解析使用同一份实际字节，不能在两次打开之间读到同名不同内容的索引。
    if (expectedSha1.length > 0) {
      const md = cryptoFramework.createMd('SHA1');
      md.updateSync({ data: bytes });
      let hex = '';
      for (const b of md.digestSync().data) hex += b.toString(16).padStart(2, '0');
      if (hex !== expectedSha1) return plan;
    }
    const data = JSON.parse(util.TextDecoder.create('utf-8').decodeToString(bytes)) as AssetIndexContent;
    if (!data || !data.objects || Array.isArray(data.objects) || typeof data.objects !== 'object') return plan;
    plan.virtual = data.virtual === true;
    plan.mapped = data.map_to_resources === true;
    const names = Object.keys(data.objects);
    const rows: string[] = [];
    const seen = new Map<string, number>();
    for (const name of names) {
      const item = data.objects[name];
      if (!item || typeof item.hash !== 'string' || !/^[0-9a-fA-F]{40}$/.test(item.hash) ||
        !Number.isSafeInteger(item.size) || item.size < 0 || item.size > 1099511627776) return plan;
      const hash = item.hash.toLowerCase();
      if (plan.virtual || plan.mapped) plan.names.push(name);
      else {
        const previous = seen.get(hash);
        if (previous !== undefined) {
          if (previous !== item.size) return plan;
          continue;
        }
        seen.set(hash, item.size);
      }
      if (item.size === 0 || !Number.isSafeInteger(plan.totalBytes + item.size)) plan.totalBytes = -1;
      else if (plan.totalBytes >= 0) plan.totalBytes += item.size;
      rows.push(hash + item.size.toString());
      if (rows.length > 16384) return plan;
    }
    plan.rows = rows.join('\n');
    plan.count = rows.length;
    plan.logicalCount = names.length;
    plan.valid = true;
    return plan;
  } catch (_) { return plan; }
}

/** 保留作业到真实完成，取消者不提前删除正在写的暂存文件；发布或发请求前由业务线程复查。 */
export async function readAssetPlan(path: string, sha1: string, size: number,
  body: string = ''): Promise<AssetIndexPlan | undefined> {
  const task = new taskpool.Task(inspectIndex, path, sha1, size, body);
  const result = await taskpool.execute(task) as AssetIndexPlan;
  return result.valid ? result : undefined;
}
