import { DistributionPolicy, APP_RELEASE_KIND, APP_VERSION } from 'commons';
import { SideloadDelivery } from './SideloadUpdateModels';
import { GitHubUpdateAssetResolver } from './GitHubUpdateAssetResolver';
import { AppUpdatePolicy } from './AppUpdatePolicy';
/**
 * UpdateChecker.ets — 检查更新（官网当前推荐头、发布者静态快照兜底）
 *
 * 系统 versionCode 负责安装兼容性，发行 versionName 负责同 code 的预览序列与返回正式版。
 * 清单按产品和订阅通道隔离；GitHub 的 /latest 跳过 prerelease，不能用作预览通道事实源。
 *
 * 网络走 DownloadManager.fetchText（libcurl NAPI，CA bundle 已在 EntryAbility 初始化，
 * 内置多源 fallback）。纯逻辑 + 易测：解析与比较拆成静态纯函数。
 */

import { bundleManager } from '@kit.AbilityKit';
import { DownloadManager, DownloadFailure } from 'feature_core';
import { UPDATE_MANIFEST_URLS } from 'commons';
import { formatError } from 'commons';
import { AppLogger } from 'commons';
import { normalizeNoteType } from './ChangelogTypes';

const TAG = 'UpdateChecker';

/** 本客户端支持的 update.json 结构版本。线上 schema 更大 → 只用老字段（前向兼容）。 */
const SUPPORTED_MANIFEST_SCHEMA: number = 1;

/** 更新说明的一个结构化条目（新弹窗按分类渲染）。type 见 AMCL-web/CHANGELOG-SPEC.md。 */
export interface UpdateNoteEntry {
  type: string;   // highlight | added | improved | refactored | fixed | notice
  text: string;   // 纯文本（生成期已剥掉 Markdown，可直接显示）
}

/**
 * 线上 update.json 的结构（由 AMCL-web/scripts/gen-update-manifest.mjs 生成，不再手写）。
 *
 * 兼容硬约束（详见 AMCL-web/CHANGELOG-SPEC.md 第四节）：
 *   - 上半部分是**老字段**，语义/类型永不变更：≤1.0.1 的客户端只认这些，且把 `notes`
 *     原样塞进系统弹窗，所以 notes 必须一直是 ≤6 行中文纯文本。
 *   - 下半部分是**新字段**：老客户端静默忽略；新客户端按 `schema` 判定可用性，
 *     拿不到就降级回 `notes`（update.json 被回滚时会走到这条路）。
 */
export interface UpdateManifest {
  /** 仅由电脑直装专用接口核实后填入。永不作为 HAP 的 delivery 处理。 */
  installerSha256?: string;
  installerHostProtocols?: number[];
  /** 缺失仅兼容旧稳定正式清单；preview 必须由发布者明确声明。 */
  updateChannel?: string;
  /** 四段包独立声明阶段。selectedChannel 仅由本地可信选择逻辑写入，绝不从网络反序列化。 */
  releaseKind?: string;
  selectedChannel?: string;
  baseSerial?: number;
  serial?: number;
  upgradeFrom?: string[];
  prerelease?: boolean;
  publicationId?: string;
  /** 新清单只在官网副本及主镜像就绪后发布；旧客户端可忽略此扩展字段。 */
  delivery?: SideloadDelivery;
  versionCode: number;   // 与 app.json5 同数轴；预览版沿用上一正式版编号
  versionName: string;   // 发行身份，如 "1.0.6-pre1"，也是同 code 比较依据
  tag: string;           // git tag，如 "v1.0.0-beta.1"
  url: string;           // 下载/发布页（前往下载时浏览器打开）
  notes: string;         // 更新说明（多行纯文本，老客户端唯一可读的字段）
  mandatory: boolean;    // 是否强制更新（弹窗改为单按钮）

  schema: number;                   // 线上结构版本；老清单缺省 0
  date: string;                     // 发布日期 YYYY-MM-DD，缺省 ''
  sizeBytes: number;                // HAP 体积，缺省 0（不展示）
  changelogUrl: string;             // 网页版完整更新日志，缺省 ''
  notesEntries: UpdateNoteEntry[];  // 结构化条目，缺省 []（此时 UI 应回退解析 notes）
}

/** 检查结果。ok=网络+解析成功；hasUpdate=有新版。 */
export interface UpdateCheckResult {
  ok: boolean;
  hasUpdate: boolean;
  current: number;                 // 设备已装 versionCode
  manifest: UpdateManifest | null;
  error: string;
}

export class UpdateChecker {
  /** 一次 BMS 读取同时绑定版本名及版本码；失败、缺字段与异常版本均不作为 Skill 安装身份。 */
  static installedIdentity(): InstalledUpdateIdentity | undefined {
    try {
      const info=bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      if (typeof info.versionName !== 'string' || !info.versionName.trim() || !Number.isSafeInteger(info.versionCode) || info.versionCode<=0) return undefined;
      return {name:info.versionName,code:info.versionCode};
    } catch (_) { return undefined; }
  }
  /** 红点延后绑定资产身份，镜像健康变化不制造新版本提示。 */
  static targetKey(manifest: UpdateManifest, product: string): string {
    if (product === 'desktop' && manifest.installerSha256) {
      return manifest.tag + ':' + manifest.versionCode + ':' + manifest.installerSha256;
    }
    const name=GitHubUpdateAssetResolver.assetProduct(product);
    const asset=Array.isArray(manifest.delivery?.assets) ? manifest.delivery?.assets.find((value): boolean => value.product===name) : undefined;
    return manifest.tag+':'+manifest.versionCode+':'+(asset?.sha256 ?? '');
  }
  /** 启动自动检查的节流间隔（ms）。同一设备 24 小时内最多自动查一次，避免每次启动都联网。 */
  static readonly AUTO_CHECK_INTERVAL_MS: number = 24 * 60 * 60 * 1000;

  /**
   * wall-clock 间隔是否已满。时间回拨或损坏值按“已满”处理，避免更新检查被永久压制。
   */
  private static autoCheckIntervalElapsed_(nowMs: number, sinceMs: number): boolean {
    if (!Number.isFinite(nowMs) || nowMs <= 0) return true;
    if (!Number.isFinite(sinceMs) || sinceMs <= 0) return true;
    if (nowMs < sinceMs) return true;
    return nowMs - sinceMs >= UpdateChecker.AUTO_CHECK_INTERVAL_MS;
  }

  /** 点击「稍后」后是否已经可以再次自动弹窗。 */
  static shouldShowAutoPrompt(nowMs: number, deferredAtMs: number): boolean {
    return UpdateChecker.autoCheckIntervalElapsed_(nowMs, deferredAtMs);
  }

  /** 红点沿用与联网候选相同的比较，升级后同 code 的旧预览缓存也会自然消失。 */
  static hasCachedUpdate(currentVersionCode: number, latestSeenVersionCode: number,
    currentName: string = '', latestName: string = '', channel: string = 'stable'): boolean {
    if (!AppUpdatePolicy.automaticAllowed(currentName)) return false;
    // 缓存保留 tag（去掉 v）；四段 beta 的标签不能误作真实 versionName。
    const tag='v'+latestName;
    const name=AppUpdatePolicy.nameForTag(tag) || latestName;
    const target=AppUpdatePolicy.revision(name)>0 ? AppUpdatePolicy.releaseKind(tag) : undefined;
    if (channel==='stable' && latestSeenVersionCode===currentVersionCode) return false;
    return AppUpdatePolicy.canInstall(currentVersionCode,currentName,latestSeenVersionCode,name,channel,false,
      UpdateChecker.installedKind(currentName),target);
  }

  /** 版本名必须读取实际安装包，不能使用可能滞后的展示常量作为同 code 安装证据。 */
  static currentVersionName(): string {
    try { const name=bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT).versionName; return typeof name==='string' ? name : ''; }
    catch (_) { return ''; }
  }

  /** 实际已安装发行决定自动检查资格，不读取可能残留的偏好或页面展示常量。 */
  static automaticAllowed(): boolean { return AppUpdatePolicy.automaticAllowed(UpdateChecker.currentVersionName()); }

  /** 推荐声明只用于下载前筛选；签名前会再从该HAP读取真实集合，不允许数字大小代替能力。 */
  static supportsHost(manifest: UpdateManifest, product: string, required: number): boolean {
    if(required===0) return true;
    return UpdateChecker.supportsHosts(manifest,product,[required]);
  }
  /** 同一用户选择可包含多个JDK要求；目标HAP必须明确支持整个集合，而不只支持第一个。 */
  static supportsHosts(manifest: UpdateManifest, product: string, required: number[]): boolean {
    if(!Array.isArray(required) || required.length>8 || required.some((value: number): boolean => !Number.isInteger(value) || value<1 || value>999)) return false;
    if(required.length===0)return true;
    if (manifest.installerSha256 && product === 'desktop') {
      const protocols = manifest.installerHostProtocols ?? [];
      return required.every((value: number): boolean => protocols.indexOf(value) >= 0);
    }
    try {const available=GitHubUpdateAssetResolver.fromDelivery(manifest,product).runtimeHostProtocols ?? [1];return required.every((value: number): boolean => available.indexOf(value)>=0);}
    catch (_) {return false;}
  }

  /** 真实系统版本与编译时声明须一致。现装包不使用用户订阅来推断发行阶段。 */
  static installedKind(name: string = UpdateChecker.currentVersionName()): string {
    if (AppUpdatePolicy.revision(name)>0) {
      return name===APP_VERSION ? AppUpdatePolicy.releaseKind(name,APP_RELEASE_KIND) : 'invalid';
    }
    return AppUpdatePolicy.releaseKind(name);
  }
  static selectedChannel(m: UpdateManifest): string { return m.selectedChannel ?? m.updateChannel ?? 'stable'; }
  static versionLabel(name: string, kind?: string): string {
    const stage=AppUpdatePolicy.releaseKind(name,kind);
    return name+(stage==='preview'?' · 测试版':stage==='stable'?' · 正式版':stage==='developer'?' · 开发版':'');
  }
  /** 同号转正式也显示阶段变化。 */
  static targetLabel(m: UpdateManifest): string { return UpdateChecker.versionLabel(m.versionName,m.releaseKind); }
  static currentLabel(): string {
    const name=UpdateChecker.currentVersionName() || APP_VERSION;
    return UpdateChecker.versionLabel(name,UpdateChecker.installedKind(name));
  }
  /** 四段号须同时绑定阶段、标签、流水差与安装码，旧清单仍按历史语法读取。 */
  static validRelease(m: UpdateManifest): boolean {
    if (!AppUpdatePolicy.validVersion(m.versionName) || !m.tag || m.tag!==AppUpdatePolicy.tagFor(m.versionName,m.releaseKind)) return false;
    const revision=AppUpdatePolicy.revision(m.versionName);
    if (revision===0) return true;
    const base=m.baseSerial ?? 0, serial=m.serial ?? 0;
    return (m.releaseKind==='stable' || m.releaseKind==='preview') && m.prerelease===(m.releaseKind==='preview') &&
      Number.isSafeInteger(base) && base>0 && Number.isSafeInteger(serial) && serial<=2147483647 &&
      serial-base===revision && m.versionCode===(m.prerelease?base:serial);
  }
  /** 页面、自动检查和手动包预检共享准入，防止 UI 仍只按数字过滤掉预览版。 */
  static canInstall(manifest: UpdateManifest, channel: string = 'stable', identity?: InstalledUpdateIdentity): boolean {
    return AppUpdatePolicy.canInstall(identity?.code ?? UpdateChecker.currentVersionCode(),identity?.name ?? UpdateChecker.currentVersionName(),
      manifest.versionCode,manifest.versionName,channel,false,
      UpdateChecker.installedKind(identity?.name ?? UpdateChecker.currentVersionName()),manifest.releaseKind);
  }

  /** 切回稳定版是显式候选操作，仍由用户点击安装，自动检查本身不会覆盖应用。 */
  static isStableReturn(manifest: UpdateManifest): boolean {
    return manifest.versionCode === UpdateChecker.currentVersionCode() && UpdateChecker.installedKind()==='preview' &&
      AppUpdatePolicy.releaseKind(manifest.versionName,manifest.releaseKind)==='stable' && AppUpdatePolicy.compare(manifest.versionName,UpdateChecker.currentVersionName()) < 0;
  }

  /**
   * 启动时是否应联网检查：
   * - 已知有新版且「稍后」未满 24h：不联网、不弹窗，缓存红点继续显示；
   * - 「稍后」已满 24h：即使上次检查较新，也刷新 manifest 后重新提示；
   * - 其它情况：按上次成功检查时间做 24h 节流。
   */
  static shouldRunAutoCheck(
    nowMs: number,
    lastCheckAtMs: number,
    deferredAtMs: number,
    hasCachedUpdate: boolean
  ): boolean {
    if (hasCachedUpdate && !UpdateChecker.shouldShowAutoPrompt(nowMs, deferredAtMs)) return false;
    if (hasCachedUpdate && deferredAtMs > 0) return true;
    return UpdateChecker.autoCheckIntervalElapsed_(nowMs, lastCheckAtMs);
  }

  /** 取设备已装 versionCode（同步）。失败返回 0（→ 任意线上版本都视为更新）。 */
  static currentVersionCode(): number {
    try {
      let info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      return info.versionCode;
    } catch (e) {
      AppLogger.warn(TAG, 'getBundleInfoForSelfSync failed', e as Object);
      return 0;
    }
  }

  /**
   * 解析 update.json。缺 versionCode（核心字段）→ null。其余字段缺失给默认值。
   *
   * 新字段一律「宽进」：类型不对 / 缺失 / schema 超前，都退化为默认值而**不是**解析失败
   * ——检查更新的可用性绝不能被展示层的新字段拖累。
   */
  static parseManifest(body: string): UpdateManifest | null {
    try {
      let o = JSON.parse(body) as Record<string, Object>;
      // 版本身份使用正整数；展示字段损坏不得影响这个核心事实。
      if (typeof o['versionCode'] !== 'number' || !Number.isSafeInteger(o['versionCode']) || Number(o['versionCode']) < 1) return null;
      if ((o['updateChannel'] !== undefined && o['updateChannel'] !== 'stable' && o['updateChannel'] !== 'preview') ||
        (o['prerelease'] !== undefined && typeof o['prerelease'] !== 'boolean')) return null;
      const from=o['upgradeFrom'] as string[] | undefined;
      if (from!==undefined && (!Array.isArray(from) || from.length>16 ||
        from.some((key: string): boolean=>typeof key!=='string'||key.length>128))) return null;
      let schema: number = typeof o['schema'] === 'number' ? o['schema'] as number : 0;
      return {
        releaseKind: typeof o['releaseKind']==='string' ? String(o['releaseKind']) : undefined,
        baseSerial: typeof o['baseSerial']==='number' ? Number(o['baseSerial']) : undefined,
        serial: typeof o['serial']==='number' ? Number(o['serial']) : undefined,
        upgradeFrom: from,
        updateChannel: typeof o['updateChannel'] === 'string' ? String(o['updateChannel']) : undefined,
        prerelease: typeof o['prerelease'] === 'boolean' ? o['prerelease'] as boolean : undefined,
        publicationId: typeof o['publicationId'] === 'string' ? String(o['publicationId']) : '',
        versionCode: o['versionCode'] as number,
        versionName: typeof o['versionName'] === 'string' ? o['versionName'] as string : '',
        tag: typeof o['tag'] === 'string' ? o['tag'] as string : '',
        url: typeof o['url'] === 'string' ? o['url'] as string : '',
        notes: typeof o['notes'] === 'string' ? o['notes'] as string : '',
        mandatory: o['mandatory'] === true,
        schema: schema,
        date: typeof o['date'] === 'string' ? o['date'] as string : '',
        sizeBytes: typeof o['sizeBytes'] === 'number' ? o['sizeBytes'] as number : 0,
        changelogUrl: typeof o['changelogUrl'] === 'string' ? o['changelogUrl'] as string : '',
        // schema 比本客户端支持的更新 → 结构可能已改口径，不冒险解析，交给 notes 兜底
        notesEntries: schema > 0 && schema <= SUPPORTED_MANIFEST_SCHEMA
          ? UpdateChecker.parseNoteEntries_(o['notesEntries'])
          : [],
        delivery: typeof o['delivery'] === 'object' && o['delivery'] !== null ? o['delivery'] as SideloadDelivery : undefined,
      };
    } catch (e) {
      AppLogger.warn(TAG, 'parseManifest failed', e as Object);
      return null;
    }
  }

  /** notesEntries 数组解析。非数组 / 元素残缺 → 跳过该元素，不抛异常。 */
  private static parseNoteEntries_(raw: Object | undefined): UpdateNoteEntry[] {
    let out: UpdateNoteEntry[] = [];
    if (raw === undefined || !Array.isArray(raw)) return out;
    let arr = raw as Object[];
    for (let item of arr) {
      // JSON 的 null 同样具有 object 类型，必须先排除再读属性；数组也不是展示条目。
      if (item === null || typeof item !== 'object' || Array.isArray(item)) continue;
      let e = item as Record<string, Object>;
      let text = typeof e['text'] === 'string' ? e['text'] as string : '';
      if (text.length === 0) continue;
      let type = typeof e['type'] === 'string' ? e['type'] as string : '';
      out.push({ type: normalizeNoteType(type), text: text });
    }
    return out;
  }

  /**
   * 取用于展示的结构化更新说明：优先 `notesEntries`，为空时**回退解析 `notes` 纯文本**。
   *
   * 回退分支不是可选项 —— update.json 一旦被回滚到老格式（或 schema 超前），新版 App
   * 只能拿到 notes，此时必须仍能渲染出条目，否则弹窗会变成空白。
   */
  static displayEntries(m: UpdateManifest): UpdateNoteEntry[] {
    if (m.notesEntries.length > 0) return m.notesEntries;
    return UpdateChecker.entriesFromNotes(m.notes, m.versionName);
  }

  /**
   * 把 notes 纯文本拆成条目：`- 修复：xxx` / `- 修复 xxx` → { type: 'fixed', text: 'xxx' }。
   * 首行若只是版本号则丢弃；识别不出分类的行归为 notice（规范要求"未知归 notice，不丢弃"）。
   */
  static entriesFromNotes(notes: string, versionName: string): UpdateNoteEntry[] {
    let out: UpdateNoteEntry[] = [];
    if (notes.length === 0) return out;
    let lines = notes.split('\n');
    for (let i = 0; i < lines.length; i++) {
      let line = lines[i].trim();
      if (line.length === 0) continue;
      // 首行通常是 "1.0.2" / "1.0.2 紧急修复"，不作为条目
      if (i === 0 && versionName.length > 0 && line.indexOf(versionName) === 0) continue;
      if (line.startsWith('- ') || line.startsWith('· ') || line.startsWith('• ')) line = line.substring(2).trim();
      if (line.length === 0) continue;
      let type = 'notice';
      let text = line;
      let sep = line.indexOf('：');
      if (sep < 0) sep = line.indexOf(':');
      if (sep > 0 && sep <= 6) {
        let head = line.substring(0, sep).trim();
        let mapped = normalizeNoteType(head);
        if (mapped.length > 0 && mapped !== 'notice') {
          type = mapped;
          text = line.substring(sep + 1).trim();
        } else if (head === '提醒' || head === '注意') {
          type = 'notice';
          text = line.substring(sep + 1).trim();
        }
      }
      if (text.length > 0) out.push({ type: type, text: text });
    }
    return out;
  }

  /** 只根据已验证的版本与摘要生成官网链接，服务端返回的任意 URL 都不直接交给浏览器。 */
  static desktopDownloadPage(channel: string, target?: UpdateManifest): string {
    const origin = 'https://amcl.lovedhy.cn/download';
    const query = '?product=desktop&format=app&channel=' + AppUpdatePolicy.channel(target?.updateChannel ?? channel);
    if (!target) return origin + query;
    if (UpdateChecker.selectedChannel(target) !== channel || !target.installerSha256 ||
      !/^[0-9a-f]{64}$/.test(target.installerSha256) || !AppUpdatePolicy.validVersion(target.versionName) ||
      !UpdateChecker.validRelease(target)) return '';
    return origin + '/' + target.tag + query + '&sha256=' + target.installerSha256;
  }

  /** 仅信任独立的直装推荐；缺失、撤回或格式不符时不回退到自签 HAP、旧静态清单或其他通道。 */
  static parseDesktopInstaller(body: string, channel: string): UpdateManifest | null {
    const m = UpdateChecker.parseManifest(body);
    if (!m || m.schema !== 1 || m.delivery !== undefined || m.updateChannel !== channel ||
      !UpdateChecker.validRelease(m) ||
      (AppUpdatePolicy.revision(m.versionName)===0 && !/^[0-9]+\.[0-9]+\.[0-9]+(-pre[1-9][0-9]*)?$/.test(m.versionName)) ||
      !AppUpdatePolicy.accepts(m.tag, m.updateChannel, m.prerelease, channel) ||
      m.prerelease !== AppUpdatePolicy.prerelease(m.versionName,m.releaseKind) ||
      !/^[0-9a-f]{64}$/.test(m.publicationId ?? '') || !Number.isSafeInteger(m.sizeBytes) ||
      m.sizeBytes <= 0 || m.sizeBytes > 2147483648) return null;
    try {
      const payload = JSON.parse(body) as Record<string, Object>;
      const asset = payload['installer'] as Record<string, Object>;
      if (!asset || asset['distributionType'] !== 'developer_id' || asset['product'] !== 'desktop' ||
        asset['bundleName'] !== 'com.amcl.launcher' || asset['name'] !== 'amcl-' + m.tag + '-desktop.app' ||
        asset['sizeBytes'] !== m.sizeBytes || typeof asset['sha256'] !== 'string' ||
        !/^[0-9a-f]{64}$/.test(asset['sha256'] as string)) return null;
      const hosts = asset['runtimeHostProtocols'] as number[];
      if (!Array.isArray(hosts) || hosts.length === 0 || hosts.length > 8 ||
        hosts.some((host: number, index: number): boolean =>
          !Number.isSafeInteger(host) || host < 1 || host > 999 || hosts.indexOf(host) !== index)) return null;
      m.installerSha256 = asset['sha256'] as string;
      m.installerHostProtocols = hosts.slice();
      m.url = UpdateChecker.desktopDownloadPage(channel, m);
      // 下载及系统确认由本人完成，不把普通电脑包推荐升级成强制安装策略。
      m.mandatory = false;
      return m.url ? m : null;
    } catch (_) { return null; }
  }

  /**
   * 读取当前产品和订阅通道的推荐，再与实际安装版本比较。
   * 正式检查优先官网当前头；只有官网不可用或元数据无效才回退发布者静态快照。
   * 不能在多个源中取最高版本：发布者可以撤回或降低推荐，静态镜像也可能暂时滞后。
   * 显式注入源只在给定列表中读取，避免诊断会话失败后混入真正的生产候选。
   */
  static async checkForUpdate(urls: string[] = UPDATE_MANIFEST_URLS, product: string = 'sideload', channel: string = 'stable',
    developerExit: boolean = false): Promise<UpdateCheckResult> {
    const result=await UpdateChecker.readChannel(urls,product,channel,developerExit);
    const m=result.manifest;
    if (!result.ok || !m || channel!=='preview' || m.releaseKind!=='preview' || m.versionCode<=result.current) return result;
    // 跨轮直升必须逐一获准。缺证时重新读取正式头，不能将第三方探针或任意静态快照当正式推荐。
    const name=UpdateChecker.currentVersionName();
    const source=AppUpdatePolicy.tagFor(name,UpdateChecker.installedKind(name));
    const format=DistributionPolicy.isDesktopInstaller()?'desktop-app':GitHubUpdateAssetResolver.assetProduct(product);
    if (source && m.upgradeFrom?.includes(format+':'+source+':'+result.current)) return result;
    if (urls!==UPDATE_MANIFEST_URLS) {
      result.manifest=null; result.hasUpdate=false; result.ok=false; result.error='尚无适用的跨版本更新依据';
      return result;
    }
    const stable=await UpdateChecker.readChannel(urls,product,'stable',developerExit);
    if (stable.manifest && stable.manifest.versionCode>=m.versionCode && stable.hasUpdate) {
      // 保留真实正式通道的发布编号与下载凭据，只在本地将这次检查归入原订阅。
      stable.manifest.selectedChannel='preview';
      return stable;
    }
    stable.ok=false;stable.manifest=null;stable.hasUpdate=false;
    stable.error=stable.error || '需要先更新到适用的正式版，请稍后重试';
    return stable;
  }

  /** 每个通道独立核对官网推荐及备用来源，不以最高版本抢占已撤回的目标。 */
  private static async readChannel(urls: string[], product: string, channel: string,
    developerExit: boolean = false): Promise<UpdateCheckResult> {
    let current = UpdateChecker.currentVersionCode();
    let result: UpdateCheckResult = { ok: false, hasUpdate: false, current: current, manifest: null, error: '' };

    if (!DistributionPolicy.allowSideloadUpdates()) {
      if (product !== 'desktop' || !DistributionPolicy.isDesktopInstaller()) {
        result.error = '此渠道使用应用市场更新'; return result;
      }
      if (channel !== 'stable' && channel !== 'preview') { result.error = '更新通道无效'; return result; }
      try {
        const url = 'https://amcl.lovedhy.cn/api/packages/installer?channel=' + channel + '&versionFormat=4';
        const raw = await DownloadManager.instance().fetchText(url, [], 15, 8191);
        const m = UpdateChecker.parseDesktopInstaller(raw, channel);
        if (!m) { result.error = '电脑直装版的更新信息校验失败'; return result; }
        result.ok = true;
        result.manifest = m;
        result.hasUpdate = UpdateChecker.canInstall(m, channel);
      } catch (error) {
        const status = (error as DownloadFailure).detail?.httpStatus;
        result.error = status === 404 ? '当前通道尚无已发布的电脑直装包' : '暂时无法核实电脑直装版更新，请稍后重试';
      }
      return result;
    }
    // developerExit 只由软件更新页的明确离开动作传入；默认入口连请求也不发出。
    if (!UpdateChecker.automaticAllowed() && !developerExit) {
      result.error = '开发者版已暂停应用更新检查，请在软件更新页选择返回正式版或转入预览版'; return result;
    }
    if (urls.length === 0) {
      result.error = '未配置更新源';
      return result;
    }
    // 调用方保留自己的来源/通道代次快照；本方法只返回结果，不触碰偏好、红点、
    // 弹窗或安装执行权。各次 await 返回后，是否仍消费结果继续由原调用方判定。
    channel = AppUpdatePolicy.channel(channel);
    // 新交付入口独立于旧App的镜像硬条件；官网仍是当前推荐头，GitHub只在网络故障时回退。
    const officialUrl = 'https://amcl.lovedhy.cn/api/packages/manifest?product=' + GitHubUpdateAssetResolver.assetProduct(product) + '&channel=' + channel + '&deliveryProtocol=2&versionFormat=4';
    const production = urls.length === UPDATE_MANIFEST_URLS.length && urls.every((url: string, index: number): boolean => url === UPDATE_MANIFEST_URLS[index]);
    const candidates: string[] = production ? [officialUrl].concat(AppUpdatePolicy.urls(product,channel)) : urls.slice();
    // 老 update.json 只作稳定通道的末级兼容入口，预览检查不能退回稳定推荐。
    if (production && channel === 'stable') for (const url of UPDATE_MANIFEST_URLS) candidates.push(url);
    let m: UpdateManifest | null = null;
    let lastError = '';
    for (const source of candidates) {
      const currentHead = production && source === officialUrl;
      try {
        // 每个入口单独请求并解析；不能由网络层首个 HTTP 200 把 HTML/坏 JSON
        // 当成后续入口的成功结果。15 秒和 8191 字节限制继续下传 Native。
        const body = await DownloadManager.instance().fetchText(source, [], 15, 8191);
        const parsed = UpdateChecker.parseManifest(body);
        if (parsed === null || !UpdateChecker.validRelease(parsed) ||
          !AppUpdatePolicy.accepts(parsed.tag,parsed.updateChannel,parsed.prerelease,channel)) {
          lastError = '更新信息解析失败';
          continue;
        }
        // 当前头明确“没有更新”时不去静态源挑更高版本，兼容旧稳定清单尚无收据。
        // 静态快照则无论是否可更新都要求完整收据，缺收据的旧版不能再截断后源。
        if (!currentHead || UpdateChecker.canInstall(parsed,channel)) {
          try { GitHubUpdateAssetResolver.fromDelivery(parsed, product); }
          catch (_) {
            lastError = '新版本资源正在同步，准备完成后会提示更新';
            if (currentHead) {
              // 官网已经给出合法当前推荐，但目标未就绪或收据损坏。不能用静态
              // 旧头绕过这次决定；无 manifest 保证调用方不写入可更新缓存或红点。
              result.ok = true;
              result.error = lastError;
              return result;
            }
            continue;
          }
        }
        m = parsed;
        break;
      } catch (error) {
        // fetchText 只对 Native 失败补充 detail；其他普通 Error 没有该字段。
        // 404/409 是官网明确尚无就绪推荐，区别于超时、5xx或非法响应正文；此时
        // 不能复活可能已经撤回的静态推荐，也不能把“没有推荐”写成成功检查时间。
        const detail = (error as DownloadFailure).detail;
        if (currentHead && detail !== undefined && detail.kind === 'HttpStatus' &&
          (detail.httpStatus === 404 || detail.httpStatus === 409)) {
          result.error = '当前通道尚无已就绪的更新推荐';
          return result;
        }
        lastError = '网络请求失败：' + formatError(error);
      }
    }
    if (!m) {
      result.error = lastError || '更新信息解析失败';
      return result;
    }
    result.ok = true;
    result.manifest = m;
    result.hasUpdate = UpdateChecker.canInstall(m,channel);
    AppLogger.info(TAG, `checkForUpdate: current=${current} latest=${m.versionCode} hasUpdate=${result.hasUpdate ? 'yes' : 'no'}`);
    return result;
  }

  /** 本地 HAP 只凭包内版本定位官方历史收据，安装前仍匹配完整摘要及产品身份。 */
  static async publishedVersion(tag: string, product: string, channel: string): Promise<UpdateManifest> {
    if(!AppUpdatePolicy.nameForTag(tag)) throw new Error('安装包版本格式不受支持');
    const name=GitHubUpdateAssetResolver.assetProduct(product);
    const body=await DownloadManager.instance().fetchText('https://amcl.lovedhy.cn/api/packages/manifest?product='+name+'&channel='+AppUpdatePolicy.channel(channel)+'&tag='+encodeURIComponent(tag)+'&deliveryProtocol=2&versionFormat=4',[],15,8191);
    const manifest=UpdateChecker.parseManifest(body);
    if(manifest===null || manifest.tag!==tag || !UpdateChecker.validRelease(manifest) || !AppUpdatePolicy.accepts(tag,manifest.updateChannel,manifest.prerelease,channel)) throw new Error('此版本不属于当前通道，或尚无官方发布记录');
    GitHubUpdateAssetResolver.fromDelivery(manifest,product);
    return manifest;
  }
}
export interface InstalledUpdateIdentity { name:string; code:number; }
