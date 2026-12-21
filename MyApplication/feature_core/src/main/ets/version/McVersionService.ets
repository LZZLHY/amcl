/**
 * McVersionService.ets — MC 版本列表服务
 *
 * 从 Mojang API (launchermeta.mojang.com) 获取 MC 版本列表。
 * 支持 BMCLAPI 镜像加速。
 * 版本类型：release（正式版）、snapshot（快照）、old_beta、old_alpha
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import { browserManifestStamp, manifestKeepsLatest, McManifestVersion, McVersionManifest, McManifestLatest,
  readCachedMcVersionManifest, refreshMcVersionManifest } from './McVersionManifest';
import { getMcSourcePreference, isOfficialMcSourceOnly } from '../download/SourceProber';

const TAG = 'McVersionService';
/** 版本页的磁盘缓存窗口；显式刷新仍触发真实条件请求。 */
const TTL_MANIFEST_MS = 30 * 60 * 1000;

export interface McVersion extends McManifestVersion {
  displayDate: string;   // 格式化后的日期（如 "2023-12-07"）
}

export type McVersionLatest = McManifestLatest;

export interface McVersionList extends McVersionManifest {
  versions: McVersion[];
  /** 自动选择时只有镜像完成在线确认，供页面准确说明来源。 */
  mirrorFallback?: boolean;
}

type VersionPreview = (list: McVersionList) => void;

interface BrowserRefresh {
  result: Promise<McVersionList>;
  observers: Set<VersionPreview>;
}

export class McVersionService {
  private cachedList: McVersionList | null = null;
  private cachedSource: string = '';
  private officialStamp: string = '';
  private mirrorStamp: string = '';
  /** 同一服务的重叠调用共享同一来源请求；更换来源后发起独立复核。 */
  private pending: Map<string, BrowserRefresh> = new Map<string, BrowserRefresh>();

  /** 网关意图和显式官方源使用同一官方清单权限，自动与镜像保留各自的优先序。 */
  private sourceMode(): string {
    return isOfficialMcSourceOnly() ? 'official' : getMcSourcePreference();
  }

  /** 读取当前来源可展示的快照。过期磁盘正文只用于首显，后台检查仍须访问网络。 */
  peekVersionList(): McVersionList | null {
    const source = this.sourceMode();
    const official = browserManifestStamp(true);
    const mirror = browserManifestStamp(false);
    const memory = this.cachedSource === source ? this.cachedList : null;
    if (memory !== null && official === this.officialStamp && mirror === this.mirrorStamp) return memory;
    const stored = readCachedMcVersionManifest('', -1, false, true);
    // 网络可用而磁盘写失败时内存依然有效；另一业务刚确认的官方撤回则必须覆盖旧内存。
    const officialChanged = official.length > 0 && this.officialStamp !== official;
    if (stored !== null && (memory === null || officialChanged || manifestKeepsLatest(stored, memory))) {
      this.cachedList = this.toVersionList(stored);
      this.cachedSource = source;
    }
    if (this.cachedSource !== source) return null;
    this.officialStamp = official;
    this.mirrorStamp = mirror;
    return this.cachedList;
  }

  /** 发起条件请求；网络失败保持上次成功快照并向页面报告失败，不把旧数据当作已复核。 */
  async refreshVersionList(onPreview?: VersionPreview): Promise<McVersionList> {
    const source = this.sourceMode();
    const existing = this.pending.get(source);
    if (existing !== undefined) {
      if (onPreview !== undefined) existing.observers.add(onPreview);
      return existing.result;
    }
    const observers = new Set<VersionPreview>();
    if (onPreview !== undefined) observers.add(onPreview);
    const request = this.refreshForSource(source, observers);
    this.pending.set(source, { result: request, observers: observers });
    try {
      return await request;
    } finally {
      this.pending.delete(source);
    }
  }

  /** 异步返回后重新核对权限，防止已撤销来源的旧响应覆盖当前首屏。 */
  private async refreshForSource(source: string, observers: Set<VersionPreview>): Promise<McVersionList> {
    const known = this.peekVersionList();
    let preview: McVersionManifest | null = null;
    const checkMirror = (value: McVersionManifest): void => {
      if (source !== this.sourceMode()) throw new Error('版本清单下载来源已更改');
      if (known !== null && !manifestKeepsLatest(value, known)) throw new Error('镜像版本清单落后于已有清单');
      // 请求期间安装或其他服务可能已写入更新的官方清单，镜像回写之前再检查允许的磁盘快照。
      readCachedMcVersionManifest('', -1, false, true, value);
    };
    const raw = await refreshMcVersionManifest('', checkMirror, (value: McVersionManifest): void => {
      if (source !== this.sourceMode()) return;
      preview = value;
      if (known !== null) {
        const knownIds = new Set<string>(known.versions.map((row: McVersion): string => row.id));
        if (!value.versions.some((row: McManifestVersion): boolean => !knownIds.has(row.id))) return;
      }
      // 镜像首显或已补齐新行时即可浏览；没有新增不重播，官方完成前保留请求及页面票号。
      const list = this.toVersionList(value);
      this.cachedList = list;
      this.cachedSource = source;
      this.officialStamp = browserManifestStamp(true);
      this.mirrorStamp = browserManifestStamp(false);
      observers.forEach((show: VersionPreview): void => {
        try { show(list); } catch (error) { hilog.warn(0, TAG, '版本预览显示失败'); }
      });
    });
    if (source !== this.sourceMode()) throw new Error('版本清单下载来源已更改');
    // 镜像首返回到官方超时之间可能有其他下载写入更新的官方正文；最终提交也要复核。
    if (raw === preview) checkMirror(raw);
    this.cachedList = this.toVersionList(raw);
    if (raw === preview) this.cachedList.mirrorFallback = true;
    this.cachedSource = source;
    this.officialStamp = browserManifestStamp(true);
    this.mirrorStamp = browserManifestStamp(false);
    return this.cachedList;
  }

  /** 其他调用保留已有的内存命中、磁盘 TTL、强制刷新与失败时离线回退语义。 */
  async getVersionList(forceRefresh: boolean = false): Promise<McVersionList> {
    const source = this.sourceMode();
    if (!forceRefresh) {
      if (this.cachedList !== null && this.cachedSource === source) {
        const memory = this.peekVersionList();
        if (memory !== null) return memory;
      }
      const stored = readCachedMcVersionManifest('', TTL_MANIFEST_MS, false, true);
      if (stored !== null) {
        // TTL 命中允许免网络；若另一个已过 TTL 的缓存里有新版，所有入口采用同一首显。
        return this.peekVersionList() ?? this.toVersionList(stored);
      }
    }
    try {
      return await this.refreshVersionList();
    } catch (error) {
      const usable = this.peekVersionList();
      if (usable !== null) return usable;
      const cached = readCachedMcVersionManifest('', TTL_MANIFEST_MS, true, true);
      if (cached !== null) {
        hilog.warn(0x0000, TAG, 'Using cached Minecraft list: %{public}s', (error as Error).message);
        this.cachedList = this.toVersionList(cached);
        this.cachedSource = this.sourceMode();
        return this.cachedList;
      }
      throw error as Error;
    }
  }

  /**
   * 获取正式版列表
   */
  async getReleases(): Promise<McVersion[]> {
    const list = await this.getVersionList()
    return list.versions.filter(v => v.type === 'release')
  }

  /**
   * 获取快照版列表
   */
  async getSnapshots(): Promise<McVersion[]> {
    const list = await this.getVersionList()
    return list.versions.filter(v => v.type === 'snapshot')
  }

  /**
   * 按类型筛选
   */
  async getByTypes(types: string[]): Promise<McVersion[]> {
    const list = await this.getVersionList()
    return list.versions.filter(v => types.includes(v.type))
  }

  /**
   * 清除缓存
   */
  clearCache() {
    this.cachedList = null
  }

  /** 内存与磁盘快照均使用页面既有的日期和版本投影。 */
  private toVersionList(raw: McVersionManifest): McVersionList {
    const versions = raw.versions.map((version: McManifestVersion): McVersion => ({
      id: version.id,
      type: version.type,
      url: version.url,
      releaseTime: version.releaseTime,
      displayDate: this.formatDate(version.releaseTime),
    }));
    hilog.info(0x0000, TAG, 'Parsed %{public}d versions, latest release: %{public}s',
      versions.length, raw.latest.release);
    const latest: McVersionLatest = { release: raw.latest.release, snapshot: raw.latest.snapshot };
    const result: McVersionList = { latest: latest, versions: versions };
    return result;
  }

  private formatDate(isoStr: string): string {
    try {
      const d = new Date(isoStr)
      const y = d.getFullYear()
      const m = String(d.getMonth() + 1).padStart(2, '0')
      const day = String(d.getDate()).padStart(2, '0')
      return y + '-' + m + '-' + day
    } catch (e) {
      return isoStr.substring(0, 10)
    }
  }
}
