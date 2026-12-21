/**
 * MergePhase.ets — Phase 6.3 第 6 阶段：合并 JSON + 迁入沙箱 libraries
 *
 * 职责：
 *   1. VersionJsonMerger.merge(tempJsonPath, loaderJsonPath, versionName, targetDir, mcJarPath)
 *      生成最终 mcDir/versions/<versionName>/<versionName>.json + 复制 jar
 *   2. 若 state.installSandboxDir 非空（Forge 路径）：把 sandbox/libraries 迁入 mcDir/libraries
 *      - 快速路径：mcDir/libraries 不存在 → 整目录 fs.rename（实测 0 ms）
 *      - 增量路径：递归 per-file rename（实测 5 ms / 200 文件）
 *
 * 进度：本阶段是 IO 密集型短任务，仅在开始/结束发 onProgress。
 *
 * 取消时等待已提交的 JAR 异步复制完成，进入库迁移前再次确认，避免清理与复制相撞。
 *
 * 创建日期：2026-05-06
 */

import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import {
  IDownloadPhase, PhaseContext, PhaseProgress,
} from '../PhaseRunner';
import { DownloadFlowState } from './DownloadFlowState';
import { AppLogger, CancelledError } from 'commons';
import { VersionJsonMerger } from '../../version/VersionJsonMerger';
import { safeBaseName } from '../../modloader/MavenUtils';
import { hashDownloadLibrary, publishDownloadLibrary } from '../DownloadManager';

const TAG = 'MergePhase';

class LibraryMigrationStats {
  migrated: number = 0;
  skipped: number = 0;
  failed: number = 0;
}

export class MergePhase implements IDownloadPhase {
  readonly name: string = 'merge';
  readonly weight: number;
  private state_: DownloadFlowState;

  constructor(state: DownloadFlowState, weight: number = 3) {
    this.state_ = state;
    this.weight = weight;
  }

  async run(_ctx: PhaseContext, onProgress: (p: PhaseProgress) => void): Promise<void> {
    if (this.state_.cancelled) throw new CancelledError();

    let phaseName = this.name;
    onProgress({
      phase: phaseName,
      progress: 0,
      speedBps: 0,
      message: '合并版本 JSON',
    });

    let mcJarPath = this.state_.tempVersionDir + '/' + this.state_.gameVersion + '.jar';
    await VersionJsonMerger.merge(
      this.state_.tempJsonPath,
      this.state_.loaderJsonPath,
      this.state_.versionName,
      this.state_.targetDir,
      mcJarPath,
    );

    if (this.state_.cancelled) throw new CancelledError();
    // 只有安装了加载器才需要迁移沙箱里的依赖库。逐层异步等待，不能在迁库过程中删除沙箱。
    if (this.state_.installSandboxDir.length > 0) {
      await MergePhase.migrateSandboxLibraries(this.state_.installSandboxDir, this.state_.mcDir,
        (): boolean => this.state_.cancelled);
    }

    if (this.state_.cancelled) throw new CancelledError();

    onProgress({
      phase: phaseName,
      progress: 1.0,
      speedBps: 0,
      message: '版本合并完成',
    });
    AppLogger.info(TAG, 'MergePhase done: ' + this.state_.targetDir);
  }

  /**
   * 沙箱 libraries 迁入策略（基于 SandboxProbe 真机验证）：
   *   - 若 mcDir/libraries 不存在 → 整目录 rename（T8 实测 0 ms）
   *   - 否则递归遍历沙箱 libraries，per-file rename（T5 实测 5 ms / 200 文件）
   * 已存在的文件：校验为同尺寸普通文件后跳过，并保留沙箱源文件供调用方审计/重试；
   * 目标类型或尺寸不一致、复制/发布/删源任一步失败都抛错。
   */
  static async migrateSandboxLibraries(sandboxMcDir: string, realMcDir: string,
    stopped: () => boolean = (): boolean => false): Promise<void> {
    const sandbox = await fs.lstat(sandboxMcDir);
    if (!sandbox.isDirectory() || sandbox.isSymbolicLink()) throw new Error('Forge 安装器沙箱不是普通目录');
    let sandboxLibs = sandboxMcDir + '/libraries';
    const sandboxStat = await MergePhase.statIfPresent_(sandboxLibs);
    if (sandboxStat === undefined) return;
    if (!sandboxStat.isDirectory() || sandboxStat.isSymbolicLink()) throw new Error('library 迁移源不是普通目录');
    const realLibs = realMcDir + '/libraries';
    const realStat = await MergePhase.statIfPresent_(realLibs);
    if (realStat !== undefined && (!realStat.isDirectory() || realStat.isSymbolicLink())) throw new Error('library 迁移目标不是普通目录');

    // 整目录 rename 之前也必须扫描，避免把 installer 制造的链接/特殊文件带入真实库目录。
    await MergePhase.validateMigrationTree_(sandboxLibs, 0, stopped);
    if (stopped()) throw new CancelledError();

    // 快速路径：realLibs 不存在 → 整目录 rename。只有 rename 系统调用本身失败
    // 才允许进入 per-file fallback；发布后的 fsync/校验失败不能伪装成“尚未迁移”。
    if (realStat === undefined) {
      let renamed = false;
      try {
        await fs.rename(sandboxLibs, realLibs);
        renamed = true;
      } catch (e) {
        AppLogger.warn(TAG, 'Single-rename failed, fallback to per-file: ' + (e as Error).message);
      }
      if (renamed) {
        let published = await fs.lstat(realLibs);
        if (published.isSymbolicLink() || !published.isDirectory()) {
          throw new Error('libraries 整目录 rename 后目标校验失败');
        }
        let parent = await fs.open(realMcDir, fs.OpenMode.READ_ONLY);
        try { await fs.fsync(parent.fd); } finally { await fs.close(parent); }
        AppLogger.info(TAG, 'Migrated sandbox libraries via single-rename: ' + sandboxLibs + ' -> ' + realLibs);
        return;
      }
    }

    // 增量路径：per-file rename
    let stats = new LibraryMigrationStats();
    await MergePhase.migrateLibrariesRecursive(sandboxLibs, realLibs, stats, stopped);
    AppLogger.info(TAG, 'Library migration: migrated=' + stats.migrated
      + ' skipped=' + stats.skipped + ' failed=' + stats.failed);
  }

  /** 只有平台明确报告条目不存在才按可选库或空目标处理；权限、存储等错误交还原任务。 */
  private static async statIfPresent_(path: string): Promise<fs.Stat | undefined> {
    try { return await fs.lstat(path); }
    catch (error) {
      if ((error as BusinessError).code === 13900002) return undefined;
      throw error as Error;
    }
  }

  private static async validateMigrationTree_(dir: string, depth: number, stopped: () => boolean): Promise<void> {
    if (stopped()) throw new CancelledError();
    if (depth > 32) throw new Error('library 目录层级超限');
    let root = await fs.lstat(dir);
    if (root.isSymbolicLink() || !root.isDirectory()) throw new Error('library 迁移源不是普通目录');
    let entries = await fs.listFile(dir);
    for (let name of entries) {
      if (stopped()) throw new CancelledError();
      if (safeBaseName(name) !== name) throw new Error('library 迁移源包含非法文件名');
      let path = dir + '/' + name;
      let st = await fs.lstat(path);
      if (st.isSymbolicLink()) throw new Error('拒绝迁移符号链接: ' + path);
      if (st.isDirectory()) await MergePhase.validateMigrationTree_(path, depth + 1, stopped);
      else if (!st.isFile()) throw new Error('拒绝迁移非普通文件: ' + path);
    }
  }

  private static async migrateLibrariesRecursive(srcDir: string, dstDir: string, stats: LibraryMigrationStats,
    stopped: () => boolean): Promise<void> {
    let entries = await fs.listFile(srcDir);
    try { await fs.mkdir(dstDir, true); } catch (e) { /* exists */ }
    let dstRoot = await fs.lstat(dstDir);
    if (dstRoot.isSymbolicLink() || !dstRoot.isDirectory()) throw new Error('library 迁移目标不是普通目录');
    for (let name of entries) {
      if (stopped()) throw new CancelledError();
      if (safeBaseName(name) !== name) throw new Error('library 迁移源包含非法文件名');
      let srcPath = srcDir + '/' + name;
      let dstPath = dstDir + '/' + name;
      let srcStat = await fs.lstat(srcPath);
      if (srcStat.isSymbolicLink()) throw new Error('拒绝迁移符号链接: ' + srcPath);
      if (srcStat.isDirectory()) {
        try { await fs.mkdir(dstPath, true); } catch (e) { /* exists */ }
        await MergePhase.migrateLibrariesRecursive(srcPath, dstPath, stats, stopped);
        try { await fs.rmdir(srcPath); } catch (e) { /* 不为空则忽略 */ }
      } else if (srcStat.isFile()) {
        const existing = await MergePhase.statIfPresent_(dstPath);
        if (existing !== undefined) {
          if (existing.isSymbolicLink() || !existing.isFile() || existing.size !== srcStat.size ||
              await hashDownloadLibrary(dstPath) !== await hashDownloadLibrary(srcPath)) {
            stats.failed += 1;
            throw new Error('library 迁移目标与源文件内容不一致: ' + dstPath);
          }
          // 内容完全相同才允许跳过；保留源供沙箱 finally 清理，不影响已验证目标。
          stats.skipped += 1;
          // 批次结束后汇总跳过数量，无需逐个记录本地命中。
        } else {
          // R-03 同源修复（per-file 粒度）：只有 rename 系统调用本身失败（如跨设备）
          // 才允许 copy fallback。rename 已成功后的校验失败必须直接抛出——此时源已被移走，
          // 再走 copyFileAtomic_ 只会因源缺失产生误导性错误，且目标其实已发布。
          let renamed = false;
          try {
            await fs.rename(srcPath, dstPath);
            renamed = true;
          } catch (e) {
            await MergePhase.copyFileAtomic_(srcPath, dstPath, srcStat.size);
          }
          if (renamed) {
            let moved = await fs.lstat(dstPath);
            if (moved.isSymbolicLink() || !moved.isFile() || moved.size !== srcStat.size) {
              stats.failed += 1;
              throw new Error('library rename 后目标校验失败: ' + dstPath);
            }
          }
          stats.migrated += 1;
        }
      } else {
        throw new Error('拒绝迁移非普通文件: ' + srcPath);
      }
    }
  }

  private static async copyFileAtomic_(srcPath: string, dstPath: string, expectedSize: number): Promise<void> {
    let tempPath = dstPath + '.amcl-copy-' + Date.now().toString() + '-'
      + Math.floor(Math.random() * 1000000).toString();
    try {
      // 临时文件必须与目标同目录，确保最终 rename 不再跨设备。
      await fs.copyFile(srcPath, tempPath);
      let copied = await fs.lstat(tempPath);
      if (copied.isSymbolicLink() || !copied.isFile() || copied.size !== expectedSize ||
          await hashDownloadLibrary(tempPath) !== await hashDownloadLibrary(srcPath)) {
        throw new Error('library fallback 复制后内容校验失败');
      }
      let tempFile = await fs.open(tempPath, fs.OpenMode.READ_ONLY);
      try { await fs.fsync(tempFile.fd); } finally { await fs.close(tempFile); }
      // native helper 在同一父目录执行 no-replace publish + parent fsync，消除
      // lstat→rename 的覆盖窗口；失败时源和 temp 均保留到 catch 清理。
      if (!(await publishDownloadLibrary(tempPath, dstPath))) {
        throw new Error('library fallback no-replace 发布失败: ' + dstPath);
      }
      let published = await fs.lstat(dstPath);
      if (published.isSymbolicLink() || !published.isFile() || published.size !== expectedSize ||
          await hashDownloadLibrary(dstPath) !== await hashDownloadLibrary(srcPath)) {
        throw new Error('library fallback 发布后内容校验失败');
      }
      // 只有目标发布并复核成功后才删除源；删除失败同样向上抛错。
      await fs.unlink(srcPath);
    } catch (e) {
      try { await fs.unlink(tempPath); } catch (cleanupError) { /* */ }
      AppLogger.error(TAG, 'Library copy fallback failed: ' + srcPath + ' -> ' + dstPath
        + ', ' + (e as Error).message);
      throw e as Error;
    }
  }
}
