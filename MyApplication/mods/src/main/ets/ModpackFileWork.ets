/**
 * 只有可独立复制的数据进入任务池。所有写入都在父安装租约内等待结束，
 * 取消可打断只读规划，但不能让仍在解压、刷盘或清理的工作脱离原安装。
 */
import { BusinessError } from '@kit.BasicServicesKit';
import { disableFilename } from './ModInstaller';
import { taskpool } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { ensureDirSync, removeDirRecursive } from 'commons';
import { decompressFile, DownloadFileSpec } from 'feature_core';
import { ModpackPackageCandidate, preflightModpackArchive, discoverModpackPackages, materializeModpackPackage } from './ModpackPackage';
import { parseModrinthIndex, parseCurseForgeManifest, ParsedModpack, ModpackFile, safeRelPath, safeBaseName } from './ModpackManifest';
import { parseInstancePackage, isInstanceContentPath } from './ModpackInstance';
import { buildModpackDownloadUrls } from './ModpackDownloadUrls';
import { LocalModScanControl, runModFileTask } from './ModScanWork';
import { ModpackInstallSession, saveModpackSession, modpackWorkDir } from './ModpackInstallSession';
import { assertNoModpackJournalWriter } from './ModpackOverrideJournal';
import { ModpackSnapshot, writeModpackSnapshot } from './ModpackSnapshot';
import { OverrideCheck, OverrideWrite, inspectBatch, publishBatch } from './ModpackDelivery';

@Concurrent
async function unpack(work: string, archive: string, extracted: string): Promise<ModpackPackageCandidate[]> {
  // 解压前的目录预算、平台回调后的全树检查和内包发现均在工作线程，沿用已有安全判定。
  removeDirRecursive(extracted);
  ensureDirSync(extracted);
  preflightModpackArchive(archive);
  await decompressFile(archive, extracted);
  // 并发函数必须在工作线程消费完 Promise。任务池只接收可序列化的候选数组，不能返回尚在运行的发现任务。
  const candidates = await discoverModpackPackages(work, (): boolean => taskpool.Task.isCanceled());
  return candidates;
}

@Concurrent
async function expand(work: string, candidate: ModpackPackageCandidate): Promise<ModpackPackageCandidate[]> {
  // 内层归档与外层遵守相同的线程边界，结束后再归还独占的展开目录。
  const candidates = await materializeModpackPackage(work, candidate, (): boolean => taskpool.Task.isCanceled());
  return candidates;
}

@Concurrent
function readManifest(root: string, candidate: ModpackPackageCandidate): ParsedModpack {
  if (candidate.kind === 'modrinth') return parseModrinthIndex(fs.readTextSync(root + '/modrinth.index.json'));
  if (candidate.kind === 'curseforge') return parseCurseForgeManifest(fs.readTextSync(root + '/manifest.json'));
  return parseInstancePackage(root, candidate.kind, candidate.versionId, candidate.gameDir);
}

@Concurrent
function checkpoint(filesDir: string, session: ModpackInstallSession): void {
  saveModpackSession(filesDir, session);
}

@Concurrent
function publishSnapshot(path: string, snapshot: ModpackSnapshot): void {
  writeModpackSnapshot(path, snapshot);
}

@Concurrent
function cleanPublished(work: string, complete: boolean): void {
  const root = fs.lstatSync(work);
  if (root.isSymbolicLink() || !root.isDirectory()) throw new Error('整合包缓存根目录无效');
  for (const name of complete ? ['extracted', 'payloads', 'files'] : ['extracted', 'payloads']) {
    const path = work + '/' + name;
    if (!fs.accessSync(path)) continue;
    const item = fs.lstatSync(path);
    if (!item.isDirectory() || item.isSymbolicLink()) throw new Error('整合包缓存目录已变化');
    removeDirRecursive(path);
  }
}

/** 只对已选、无冲突的目标构造来源与目录。每批规格有界，避免创建巨大的同步 NAPI 参数。 */
@Concurrent
function buildSpecs(stage: string, files: ModpackFile[], modrinth: boolean, official: boolean): DownloadFileSpec[] {
  const dirs = new Set<string>();
  const specs: DownloadFileSpec[] = [];
  for (const file of files) {
    if (taskpool.Task.isCanceled()) throw new Error('已停止整合包准备');
    if (!file.path || safeRelPath(file.path) !== file.path) throw new Error('整合包暂存路径不安全');
    const local = stage + '/' + file.path;
    const parent = local.substring(0, local.lastIndexOf('/'));
    if (!dirs.has(parent)) { ensureDirSync(parent); dirs.add(parent); }
    specs.push({ localPath: local, allowedRoot: stage, urls: buildModpackDownloadUrls(file.urls, modrinth, official),
      check: { sha1: file.sha1, size: file.size } });
  }
  return specs;
}

/** 将原生阻塞刷盘放在后台，原所有者一次只等一组文件，任何句柄关闭失败均不能提交。 */
@Concurrent
function syncPaths(files: string[], directories: boolean): void {
  for (const path of files) {
    const stat = fs.lstatSync(path);
    if (stat.isSymbolicLink() || (directories ? !stat.isDirectory() : !stat.isFile())) throw new Error('待提交路径已变化');
    const file = fs.openSync(path, (directories ? fs.OpenMode.READ_ONLY : fs.OpenMode.READ_WRITE) | fs.OpenMode.NOFOLLOW);
    try { fs.fsyncSync(file.fd); } finally { fs.closeSync(file); }
  }
}

export async function unpackModpack(work: string): Promise<ModpackPackageCandidate[]> {
  return await runModFileTask(new taskpool.Task(unpack, work, work + '/archive.zip', work + '/extracted')) as ModpackPackageCandidate[];
}

export async function expandModpack(work: string, candidate: ModpackPackageCandidate): Promise<ModpackPackageCandidate[]> {
  return await runModFileTask(new taskpool.Task(expand, work, candidate)) as ModpackPackageCandidate[];
}

export async function parseModpack(root: string, candidate: ModpackPackageCandidate, control: LocalModScanControl): Promise<ParsedModpack> {
  return await runModFileTask(new taskpool.Task(readManifest, root, candidate), control) as ParsedModpack;
}

/** 工作线程有独立的模块实例，旧日志写入者必须先在持有它的原环境核实。 */
export async function persistModpack(filesDir: string, session: ModpackInstallSession): Promise<void> {
  assertNoModpackJournalWriter(modpackWorkDir(filesDir, session.id), session.id);
  await runModFileTask(new taskpool.Task(checkpoint, filesDir, session));
}

export async function commitModpack(dir: string, snapshot: ModpackSnapshot): Promise<void> {
  await runModFileTask(new taskpool.Task(publishSnapshot, dir, snapshot));
}

export async function cleanModpack(work: string, complete: boolean): Promise<void> {
  await runModFileTask(new taskpool.Task(cleanPublished, work, complete));
}

export async function prepareModpackFiles(stage: string, files: ModpackFile[], modrinth: boolean, official: boolean,
  control: LocalModScanControl): Promise<DownloadFileSpec[]> {
  return await runModFileTask(new taskpool.Task(buildSpecs, stage, files, modrinth, official), control) as DownloadFileSpec[];
}

export async function flushModpackPaths(paths: string[], directories: boolean): Promise<void> {
  if (paths.length) await runModFileTask(new taskpool.Task(syncPaths, paths, directories));
}

/** 在独占的来源根内枚举一次，跨线程只返回经过检查的相对路径。工作期间不会写目标目录。 */
@Concurrent
function scanLayer(root: string, prefix: string, layer: string, versionName: string, sourceVersion: string,
  contentOnly: boolean): string[] {
  const files: string[] = [];
  const dirs: string[] = [prefix];
  while (dirs.length > 0) {
    const relDir = dirs.pop()!;
    const dir = relDir ? root + '/' + relDir : root;
    const stat = fs.lstatSync(dir);
    if (!stat.isDirectory() || stat.isSymbolicLink()) throw new Error('覆盖源不是普通目录');
    for (const name of fs.listFileSync(dir)) {
      if (taskpool.Task.isCanceled()) throw new Error('已停止覆盖文件检查');
      if (safeBaseName(name) !== name) throw new Error('覆盖文件名不安全');
      const rel = relDir.length > 0 ? relDir + '/' + name : name;
      if ((contentOnly || layer === '.' || layer.endsWith('/.minecraft')) && !isInstanceContentPath(rel, sourceVersion)) continue;
      if (!relDir && name === '.minecraft') throw new Error('覆盖目录额外包含 .minecraft 游戏根，请选择完整实例或正确的覆盖内容根');
      if (safeRelPath(rel) !== rel || rel.startsWith('.amcl-') || rel === versionName + '.json' || rel === versionName + '.jar')
        throw new Error('覆盖文件试图改写启动器实例元数据：' + rel);
      const entry = fs.lstatSync(dir + '/' + name);
      if (entry.isSymbolicLink()) throw new Error('拒绝覆盖符号链接');
      if (entry.isDirectory()) dirs.push(rel);
      else if (entry.isFile()) files.push(rel);
      else throw new Error('拒绝覆盖特殊文件：' + rel);
    }
  }
  return files;
}

export async function planOverridePaths(root: string, prefix: string, layer: string, name: string, source: string,
  contentOnly: boolean, control: LocalModScanControl): Promise<string[]> {
  return await runModFileTask(new taskpool.Task(scanLayer, root, prefix, layer, name, source, contentOnly), control) as string[];
}

export interface PackTarget {
  present: boolean;
  regular: boolean;
  disabled: string;
  world: boolean;
}

/** 批量 stat 只生成候选事实。发布前仍由原安装者核对目录、禁用状态与同名目标。 */
@Concurrent
function inspectTargets(root: string, paths: string[], curse: boolean): PackTarget[] {
  const result: PackTarget[] = [];
  for (const relative of paths) {
    if (taskpool.Task.isCanceled()) throw new Error('已停止整合包准备');
    const item: PackTarget = { present: false, regular: false, disabled: '', world: false };
    result.push(item);
    if (!relative || safeRelPath(relative) !== relative) continue;
    const target = root + '/' + relative;
    if (relative.startsWith('mods/') && /\.(jar|zip)$/i.test(relative)) {
      const disabled = disableFilename(target);
      try {
        const st = fs.lstatSync(disabled);
        if (!st.isFile() || st.isSymbolicLink()) throw new Error('禁用模组不是普通文件：' + relative);
        item.disabled = disabled;
      } catch (error) {
        const code = String((error as BusinessError).code);
        if (code !== '13900002' && code !== 'ENOENT') throw error as Error;
      }
    }
    try {
      const st = fs.lstatSync(target);
      item.present = true;
      item.regular = st.isFile() && !st.isSymbolicLink();
    } catch (error) {
      const code = String((error as BusinessError).code);
      if (code !== '13900002' && code !== 'ENOENT') throw error as Error;
    }
    if (curse && /^saves\/[^/]+\.zip$/i.test(relative)) {
      const world = target.substring(0, target.length - 4);
      if (fs.accessSync(world)) {
        const st = fs.lstatSync(world);
        item.world = st.isDirectory() && !st.isSymbolicLink();
      }
    }
  }
  return result;
}

export async function inspectPackTargets(root: string, paths: string[], curse: boolean,
  control: LocalModScanControl): Promise<PackTarget[]> {
  return await runModFileTask(new taskpool.Task(inspectTargets, root, paths, curse), control) as PackTarget[];
}

/** 并发函数仅调用跨模块导入的实现，工作线程等待检查和写入的 Promise 完整收敛。 */
@Concurrent
async function inspectLayerTask(source: string, root: string, id: string, files: string[]): Promise<OverrideCheck[]> {
  const result = await inspectBatch(source, root, id, files);
  return result;
}

export async function inspectOverrides(source: string, root: string, id: string,
  files: string[], control: LocalModScanControl): Promise<OverrideCheck[]> {
  if (files.length < 32) {
    return await runModFileTask(new taskpool.Task(inspectLayerTask, source, root, id, files), control) as OverrideCheck[];
  }
  // 摘要和目标检查互相独立。结果按原顺序合并，用户文件冲突仍由安装器统一决定。
  const middle = Math.ceil(files.length / 2);
  const parts = await runOverridePair(new taskpool.Task(inspectLayerTask, source, root, id, files.slice(0, middle)),
    new taskpool.Task(inspectLayerTask, source, root, id, files.slice(middle)), control);
  return (parts[0] as OverrideCheck[]).concat(parts[1] as OverrideCheck[]);
}

/** 两部分共用进程原有的两个文件槽。失败先记下，等另一部分也退出后才归还目录或允许恢复。 */
async function runOverridePair(left: taskpool.Task, right: taskpool.Task, control?: LocalModScanControl): Promise<Object[]> {
  const faults: Error[] = [];
  const parts: Object[] = [];
  const run = async (task: taskpool.Task, index: number): Promise<void> => {
    try { parts[index] = await runModFileTask(task, control); }
    catch (error) { faults.push(error as Error); }
  };
  await Promise.all([run(left, 0), run(right, 1)]);
  if (faults.length > 0) throw faults[0];
  return parts;
}

@Concurrent
async function writeLayerTask(source: string, root: string, id: string, batch: OverrideWrite[]): Promise<void> {
  await publishBatch(source, root, id, batch);
}

/** 同一个物理目录树枚举出的新文件可以分开写。替换、禁用别名、大小写及暂存名冲突保持串行。 */
function independentTargets(batch: OverrideWrite[]): boolean {
  if (batch.length < 4) return false;
  const paths = new Set<string>();
  const directories = new Set<string>();
  for (const item of batch) {
    const path = item.record.path.toLowerCase();
    if (item.disabled || item.record.previousSha1 || path.startsWith('mods/') || path.includes('.amcl-copy-') ||
      paths.has(path) || directories.has(path)) return false;
    paths.add(path);
    for (let i = path.indexOf('/'); i >= 0; i = path.indexOf('/', i + 1)) {
      const dir = path.slice(0, i);
      if (paths.has(dir)) return false;
      directories.add(dir);
    }
  }
  return true;
}

/** 仍在同一份写前记录和最多 16 件的边界内，绝不对正在写入的工作线程调用 taskpool.cancel。 */
export async function writeOverrides(source: string, root: string, id: string, batch: OverrideWrite[]): Promise<void> {
  if (!independentTargets(batch)) {
    await runModFileTask(new taskpool.Task(writeLayerTask, source, root, id, batch));
    return;
  }
  const middle = Math.ceil(batch.length / 2);
  await runOverridePair(new taskpool.Task(writeLayerTask, source, root, id, batch.slice(0, middle)),
    new taskpool.Task(writeLayerTask, source, root, id, batch.slice(middle)));
}
