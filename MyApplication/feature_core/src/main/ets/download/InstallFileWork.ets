/**
 * 安装目录的重操作使用系统 TaskPool。只传本次已取得租约的路径与普通数据，等待作业结束后
 * 再归还版本目录。工作线程不读界面、下载引擎或全局任务列表。
 */
import { taskpool } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { removeDirRecursive, writeVersionInstallCommit } from 'commons';
import { McInstallSession, saveMcInstallSession, writeMcInstallRecord } from '../version/McInstallSession';

@Concurrent
function cleanOwnedTree(path: string): void {
  // 根目录本身也必须是普通目录。既有清理器对下级条目逐层 lstat，不跟随符号链接。
  try {
    const root = fs.lstatSync(path);
    if (!root.isSymbolicLink() && root.isDirectory()) removeDirRecursive(path);
  } catch (_) { /* 未创建或不可访问时保留现场，不扩大清理范围。 */ }
}

@Concurrent
function saveIntent(filesDir: string, intent: McInstallSession): void {
  saveMcInstallSession(filesDir, intent);
}

@Concurrent
function writePending(path: string, owner: string): void {
  const record: Record<string, string> = { 'id': owner };
  writeMcInstallRecord(path, record);
}

@Concurrent
function commitVersion(root: string, name: string): void {
  writeVersionInstallCommit(root, name);
}

/** 只有独占暂存与安装器沙箱走批量清理；删除未交付实例的授权仍由原业务对象逐项判断。 */
export async function cleanInstallTree(path: string): Promise<void> {
  try { await taskpool.execute(new taskpool.Task(cleanOwnedTree, path)); }
  catch (_) { /* 清理异常不反转已完成的安装。 */ }
}

export async function persistInstallIntent(filesDir: string, intent: McInstallSession): Promise<void> {
  await taskpool.execute(new taskpool.Task(saveIntent, filesDir, intent));
}

export async function persistPendingOwner(path: string, owner: string): Promise<void> {
  await taskpool.execute(new taskpool.Task(writePending, path, owner));
}

export async function publishVersion(root: string, name: string): Promise<void> {
  await taskpool.execute(new taskpool.Task(commitVersion, root, name));
}
