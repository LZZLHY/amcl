/**
 * Minecraft 版本页和安装任务共享的版本清单请求。网络候选分别验证和缓存，防止镜像
 * 正文或条件响应被当作一次快速的官方直连取样。
 */
import { AppLogger, BMCLAPI_BASE } from 'commons';
import { DownloadManager } from '../download/DownloadManager';
import { canRelayPublicMcMetadata, fetchMcVersionListSources, getMcSourcePreference, isOfficialMcSourceOnly,
  observeDirectMojangManifest } from '../download/SourceProber';
import { getRelayClient } from '../download/RelayClient';
import { buildConditionalRequest } from './MetadataCache';
import { getMetadataCacheStore } from './MetadataCacheStore';

const TAG = 'McVersionManifest';
const OFFICIAL = 'https://launchermeta.mojang.com/mc/game/version_manifest_v2.json';
const OLD_OFFICIAL = 'https://piston-meta.mojang.com/mc/game/version_manifest_v2.json';
const MIRROR = BMCLAPI_BASE + '/mc/game/version_manifest_v2.json';
const FETCH_TIMEOUT_SECONDS = 30;
const SHAPE_TAG = '[Shape]';

export interface McManifestLatest {
  release: string;
  snapshot: string;
}

export interface McManifestVersion {
  id: string;
  type: string;
  url: string;
  releaseTime: string;
  sha1?: string;
}

export interface McVersionManifest {
  latest: McManifestLatest;
  versions: McManifestVersion[];
}

/** 只有完整且结构可用的上游清单才能结束候选竞争或改变优先级。 */
function parseManifest(body: string, requiredVersion: string): McVersionManifest {
  try {
    const value = JSON.parse(body) as McVersionManifest;
    if (!value || !value.latest || typeof value.latest.release !== 'string' ||
      typeof value.latest.snapshot !== 'string' || !Array.isArray(value.versions) || value.versions.length < 200) {
      throw new Error('版本清单缺少必要字段或条目过少');
    }
    if (!value.versions.every((version: McManifestVersion): boolean => version !== null &&
      typeof version.id === 'string' && typeof version.type === 'string' &&
      typeof version.url === 'string' && typeof version.releaseTime === 'string')) {
      throw new Error('版本清单含有不完整条目');
    }
    if (!value.versions.some((version: McManifestVersion): boolean => version.id === value.latest.release) ||
      !value.versions.some((version: McManifestVersion): boolean => version.id === value.latest.snapshot)) {
      throw new Error('版本清单缺少最新正式版或快照对应的条目');
    }
    if (requiredVersion.length > 0 && !value.versions.some((version: McManifestVersion): boolean =>
      version.id === requiredVersion && typeof version.url === 'string' && version.url.length > 0)) {
      throw new Error('版本 ' + requiredVersion + ' 未找到');
    }
    return value;
  } catch (error) {
    throw new Error(SHAPE_TAG + ' ' + (error as Error).message);
  }
}

/** 旧缓存可能把备用源正文写进主源键，新的键只写各自经过验证的响应。 */
function cacheKey(url: string): string {
  return 'mc-version-manifest:' + url;
}

/** 页面保活时只查两个小型元数据头。其他业务改写同源正文或确认官方撤回后，
 * 下次取快照才重读较大的 JSON；无网关镜像权限时不读取镜像标记。 */
export function browserManifestStamp(official: boolean): string {
  const store = getMetadataCacheStore();
  if (!store.isReady() || (!official && isOfficialMcSourceOnly())) return '';
  const meta = store.getMeta(cacheKey(official ? OFFICIAL : MIRROR));
  return meta === null ? '' : [String(meta.fetchedAt), meta.etag ?? '', meta.lastModified ?? ''].join('|');
}

/** 两个发布通道独立比较。新 ID 以对应条目的发布时间为准，同一时间须保有原 ID
 * 并新增了此前不存在的头部。证据不足时留给官方裁定，不按版本号或清单长度猜测。 */
export function manifestKeepsLatest(candidate: McVersionManifest, known: McVersionManifest): boolean {
  const ids = new Set<string>(candidate.versions.map((row: McManifestVersion): string => row.id));
  // 镜像不得自行撤下本地已有的中间版本，即使它报告的两个最新 ID 都相同。
  if (!known.versions.every((row: McManifestVersion): boolean => ids.has(row.id))) return false;
  const keeps = (nextId: string, oldId: string): boolean => {
    if (nextId === oldId) return true;
    const next = candidate.versions.find((row: McManifestVersion): boolean => row.id === nextId);
    const old = known.versions.find((row: McManifestVersion): boolean => row.id === oldId);
    if (next === undefined || old === undefined) return false;
    const nextTime = Date.parse(next.releaseTime);
    const oldTime = Date.parse(old.releaseTime);
    if (nextTime !== oldTime) return nextTime > oldTime;
    return candidate.versions.some((row: McManifestVersion): boolean => row.id === oldId) &&
      !known.versions.some((row: McManifestVersion): boolean => row.id === nextId);
  };
  return keeps(candidate.latest.release, known.latest.release) && keeps(candidate.latest.snapshot, known.latest.snapshot);
}

/** 同一镜像正文曾被较晚核实的官方清单纠正。已有的两份快照足够辨别复活的行，
 * 无须另外保存撤回表；镜像追上官方后可以继续发布自己的后续新增。 */
function restoresSupersededRows(candidate: McVersionManifest, prior: McVersionManifest, official: McVersionManifest): boolean {
  if ((candidate.latest.release === prior.latest.release && candidate.latest.release !== official.latest.release) ||
    (candidate.latest.snapshot === prior.latest.snapshot && candidate.latest.snapshot !== official.latest.snapshot)) return true;
  const accepted = new Set<string>(official.versions.map((row: McManifestVersion): string => row.id));
  const ids = new Set<string>(candidate.versions.map((row: McManifestVersion): string => row.id));
  return prior.versions.some((row: McManifestVersion): boolean => !accepted.has(row.id) && ids.has(row.id));
}

/** 按当前来源读取缓存。页面首显用 -1 忽略 TTL 并验证元数据；旧调用失败时仍可读旧正文。 */
export function readCachedMcVersionManifest(requiredVersion: string, maxAgeMs: number,
  offlineFallback: boolean = false, forBrowser: boolean = false, mirror?: McVersionManifest): McVersionManifest | null {
  const store = getMetadataCacheStore();
  if (!store.isReady()) return null;
  let keys = [cacheKey(OFFICIAL)];
  if (!isOfficialMcSourceOnly()) {
    keys = !forBrowser && getMcSourcePreference() === 'mirror'
      ? [cacheKey(MIRROR), cacheKey(OFFICIAL), MIRROR, OFFICIAL, OLD_OFFICIAL]
      : [cacheKey(OFFICIAL), cacheKey(MIRROR), OFFICIAL, OLD_OFFICIAL, MIRROR];
  }
  let best: McVersionManifest | null = null;
  let official: McVersionManifest | null = null;
  let officialAt = 0;
  for (const key of keys) {
    // 独立来源键可用后，历史混合键只作迁移兜底，避免反复解析数份相同的大正文。
    if (forBrowser && best !== null && key === OFFICIAL) break;
    const body = offlineFallback ? store.getBody(key) : store.get(key, maxAgeMs);
    if (body === null) continue;
    let value: McVersionManifest;
    try { value = parseManifest(body, requiredVersion); }
    catch (error) { continue; }
    if (!forBrowser) return value;
    const checkedAt = store.getMeta(key)?.fetchedAt ?? 0;
    if (key === cacheKey(OFFICIAL)) {
      official = value;
      officialAt = checkedAt;
    } else if (official !== null && checkedAt > 0 && officialAt >= checkedAt) {
      // 官方已经在此快照之后复核过，同 ID 修订或官方撤回在重启后也应保留。
      if (mirror !== undefined && restoresSupersededRows(mirror, value, official)) throw new Error('镜像含官方已取代的版本');
      continue;
    }
    if (mirror !== undefined && !manifestKeepsLatest(mirror, value)) throw new Error('镜像版本清单落后于本地缓存');
    if (best === null || (manifestKeepsLatest(value, best) && !manifestKeepsLatest(best, value))) best = value;
  }
  return best;
}

/**
 * 每个候选只连接本源。条件请求绑定同源缓存；304 无可用正文时重取同一来源。
 * 只有新鲜官方 2xx 正文经过验证、全程保持直连模式，才报告 PCL 风格的四秒观察。
 */
async function fetchCandidate(url: string, requiredVersion: string,
  check?: (value: McVersionManifest) => void): Promise<McVersionManifest> {
  const store = getMetadataCacheStore();
  const key = cacheKey(url);
  const meta = store.isReady() ? store.getMeta(key) : null;
  const direct = url === OFFICIAL && !getRelayClient().isEnabled();
  const headers = meta !== null ? buildConditionalRequest(meta) : undefined;
  const manager = DownloadManager.instance();
  const allowRelay = url === OFFICIAL && !direct && canRelayPublicMcMetadata([url]);
  const startedAt = Date.now();
  let response = await manager.fetchTextEx(url, [], FETCH_TIMEOUT_SECONDS, headers, undefined, allowRelay);
  if (response.statusCode === 304) {
    // 无条件请求收到的 304 不能证明旧清单有效。只有发出了校验头才能接受对应来源的缓存。
    const current = store.isReady() ? store.getMeta(key) : null;
    const nowHeaders = current === null ? undefined : buildConditionalRequest(current);
    // 同源请求重叠时，发出的条件头未必仍对应盘上正文。验证器改变就用剩余预算重取。
    const conditional = headers !== undefined && Object.keys(headers).length > 0 && nowHeaders !== undefined &&
      headers['If-None-Match'] === nowHeaders['If-None-Match'] &&
      headers['If-Modified-Since'] === nowHeaders['If-Modified-Since'];
    const cached = conditional && store.isReady() ? store.get(key, -1) : null;
    if (cached !== null) {
      let value: McVersionManifest | null = null;
      try { value = parseManifest(cached, requiredVersion); }
      catch (error) { /* 无有效同源缓存时重取正文。 */ }
      if (value !== null) {
        check?.(value);
        store.touch(key);
        return value;
      }
    }
    // 残缺缓存的修复也受此候选的原始时间预算约束。
    const remainingMs = FETCH_TIMEOUT_SECONDS * 1000 - (Date.now() - startedAt);
    if (remainingMs <= 0) throw new Error('版本清单条件请求超时');
    response = await manager.fetchTextEx(url, [], Math.max(1, Math.ceil(remainingMs / 1000)),
      undefined, undefined, allowRelay);
  }
  if (response.statusCode < 200 || response.statusCode >= 300) {
    throw new Error('版本清单 HTTP ' + response.statusCode.toString());
  }
  if (url === MIRROR && isOfficialMcSourceOnly()) throw new Error('版本清单镜像已被当前来源策略禁止');
  const value = parseManifest(response.body, requiredVersion);
  // 在写盘前核实镜像未落后，失败时保留本源之前的可用快照。
  check?.(value);
  if (direct && !getRelayClient().isEnabled()) observeDirectMojangManifest(Date.now() - startedAt);
  if (store.isReady()) store.put(key, response.body, response.headers);
  return value;
}

/** 在线校验只接受来源候选的有效响应（含同源 304），供页面区分检查失败和没有新版。 */
export async function refreshMcVersionManifest(requiredVersion: string = '',
  checkMirror?: (value: McVersionManifest) => void,
  onMirrorPreview?: (value: McVersionManifest) => void): Promise<McVersionManifest> {
  try {
    let officialAccepted = false;
    return await fetchMcVersionListSources(
      (): Promise<McVersionManifest> => fetchCandidate(OFFICIAL, requiredVersion, (): void => { officialAccepted = true; }),
      (): Promise<McVersionManifest> => fetchCandidate(MIRROR, requiredVersion, (value: McVersionManifest): void => {
        // 迟到的镜像无权更新刚被官方校正的本地依据；安装仍沿用原有的双源缓存。
        if (checkMirror !== undefined && officialAccepted) throw new Error('官方版本清单已完成校验');
        checkMirror?.(value);
      }), onMirrorPreview);
  } catch (error) {
    const message = (error as Error).message;
    if (message.startsWith(SHAPE_TAG)) throw new Error('版本清单解析失败：' + message.substring(SHAPE_TAG.length).trim());
    throw new Error('无法获取版本列表，请检查网络连接（' + message + '）');
  }
}

/** 保留 TTL、手动刷新与离线缓存，安装调用还要求清单实际含所选版本。 */
export async function loadMcVersionManifest(maxAgeMs: number, forceRefresh: boolean = false,
  requiredVersion: string = ''): Promise<McVersionManifest> {
  if (!forceRefresh) {
    const cached = readCachedMcVersionManifest(requiredVersion, maxAgeMs);
    if (cached !== null) return cached;
  }
  try {
    return await refreshMcVersionManifest(requiredVersion);
  } catch (error) {
    const cached = readCachedMcVersionManifest(requiredVersion, maxAgeMs, true);
    if (cached !== null) {
      AppLogger.warn(TAG, 'Using cached Minecraft manifest after request failure: ' + (error as Error).message);
      return cached;
    }
    throw error as Error;
  }
}


/** 旧原版身份核对使用 Mojang 独立来源缓存，历史与镜像混写的旧键不能充当官方内容身份。 */
export async function officialVersionEntry(id: string): Promise<McManifestVersion | null> {
  const store = getMetadataCacheStore();
  const cached = store.isReady() ? store.get(cacheKey(OFFICIAL), -1) : null;
  if (cached !== null) {
    try {
      const manifest = parseManifest(cached, id);
      const entry = manifest.versions.find((v: McManifestVersion): boolean => v.id === id);
      if (entry !== undefined && typeof entry.sha1 === 'string' && /^[a-f0-9]{40}$/.test(entry.sha1)) return entry;
    } catch (_) { /* 当前官方索引中找不到此版本时再复查同一来源。 */ }
  }
  const fresh = await fetchCandidate(OFFICIAL, id);
  return fresh.versions.find((v: McManifestVersion): boolean => v.id === id) ?? null;
}
