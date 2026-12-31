/** default 专用的官网试用凭证。授权码不持久化、不作路径或查询参数，公开推荐与手选包没有此权限。 */
import { http } from '@kit.NetworkKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import testNapi from 'libentry.so';
import { ProductBuildProfile } from 'entry/ProductBuildProfile';
import { AppUpdatePolicy, SideloadUpdateAsset, UpdateManifest, UpdateChecker } from 'update';
import { parseAppRuntimeRequirements } from 'commons';
import { SideloadDownloadSource } from './SideloadMirrorTypes';

interface TrialBaseline { tag: string; versionName: string; versionCode: number; }
interface TrialAudit {
  releaseKind?: string; product: string; packagedProduct: string; bundleName: string; versionName: string; versionCode: number;
  minApi: number; deviceTypes: string[]; abi: string; sourceRevision: string; runtimeHostProtocols: number[];
  runtimePlanProtocol: number; runtimeRequiredCapabilities?: string[]; runtimeRequiredMajors?: number[];
}
interface TrialReply {
  schema: number; kind: string; id: string; sha256: string; sizeBytes: number; ticket: string; validForMs: number;
  audit: TrialAudit; baseStable: TrialBaseline;
}
interface TrialRequest { protocol: number; product: string; versionName: string; versionCode: number; }

/** 票据只能保留在协调器拥有的该次选择中，不与 asset、manifest 或日志共用对象。 */
export class PrivateUpdateTrial {
  readonly asset: SideloadUpdateAsset;
  readonly manifest: UpdateManifest;
  private ticket: string;
  private deadline: number;
  private constructor(asset: SideloadUpdateAsset, ticket: string, deadline: number) {
    this.asset = asset; this.ticket = ticket; this.deadline = deadline;
    this.manifest = { tag: asset.tag, releaseKind:'preview', versionName: asset.versionName, versionCode: asset.versionCode,
      sizeBytes: asset.sizeBytes, url: '', schema: 1, date: '', notes: '', notesEntries: [], mandatory: false,
      changelogUrl: '', updateChannel: 'preview', prerelease: true };
  }

  static available(): boolean {
    return ProductBuildProfile.product === 'default' && !ProductBuildProfile.storeChannel;
  }

  /** 凭证只允许进入官网固定 POST。平台错误、响应正文和 Header 禁止进入错误消息与重试记录。 */
  static async redeem(code: string): Promise<PrivateUpdateTrial> {
    if (!PrivateUpdateTrial.available()) throw new Error('此产品不支持定向测试');
    const normalized = code.trim().replace(new RegExp('[ -]', 'g'), '').toUpperCase();
    if (!/^[0-9A-F]{32}$/.test(normalized)) throw new Error('请输入完整的 32 位授权码');
    const before = UpdateChecker.installedIdentity();
    if (!before || (!/^[0-9]+\.[0-9]+\.[0-9]+-pre[1-9][0-9]*$/.test(before.name) &&
      !(AppUpdatePolicy.revision(before.name)>0 && UpdateChecker.installedKind(before.name)==='preview'))) throw new Error('请使用维护者提供的 default 预览包');
    const input: TrialRequest = { protocol: 1, product: 'default', versionName: before.name, versionCode: before.code };
    const client = http.createHttp();
    const began = testNapi.downloadSteadyTime();
    let reply: http.HttpResponse;
    try {
      const options: http.HttpRequestOptions = { method: http.RequestMethod.POST, usingCache: false,
        header: { 'Content-Type': 'application/json', 'Authorization': 'Bearer ' + normalized },
        extraData: JSON.stringify(input), expectDataType: http.HttpDataType.STRING, maxLimit: 32768,
        connectTimeout: 12000, readTimeout: 15000 };
      if (deviceInfo.sdkApiVersion >= 23) options.maxRedirects = 0;
      reply = await client.request('https://amcl.lovedhy.cn/api/packages/trials/redeem', options);
    } catch (_) {
      throw new Error('官网暂时无法连接，请稍后再验证');
    } finally { client.destroy(); }
    if (reply.responseCode === 429) throw new Error('验证过于频繁，请稍后再试');
    if (reply.responseCode !== 200 || typeof reply.result !== 'string') throw new Error('授权码无效、已过期或不适用于当前版本');
    try {
      return PrivateUpdateTrial.parse(reply.result, before.name, before.code, began);
    } catch (_) { throw new Error('无法核实测试包，未开始安装。请联系提供授权码的维护者'); }
  }

  /** 只收同安装编号且版本严格前进的 default 包。服务器返回的地址一律不使用。 */
  private static parse(body: string, name: string, code: number, began: number): PrivateUpdateTrial {
    const v = JSON.parse(body) as TrialReply;
    const a = v.audit, b = v.baseStable;
    if (!PrivateUpdateTrial.available() || v.schema !== 1 || v.kind !== 'default-update-trial' ||
      typeof v.id !== 'string' || !/^[a-f0-9]{32}$/.test(v.id) ||
      typeof v.ticket !== 'string' || !/^[a-f0-9]{64}$/.test(v.ticket) ||
      !Number.isSafeInteger(v.validForMs) || v.validForMs < 5000 || v.validForMs > 1200000 ||
      typeof v.sha256 !== 'string' || !/^[a-f0-9]{64}$/.test(v.sha256) ||
      !Number.isSafeInteger(v.sizeBytes) || v.sizeBytes <= 0 || v.sizeBytes > 2147483648 ||
      !a || a.product !== 'default' || a.packagedProduct !== 'default' || a.bundleName !== 'com.amcl.launcher' ||
      typeof a.sourceRevision !== 'string' || !/^[a-f0-9]{40}$/.test(a.sourceRevision) ||
      a.abi !== 'arm64-v8a' || !Number.isInteger(a.minApi) || a.minApi < 1 || a.minApi > deviceInfo.sdkApiVersion ||
      !Array.isArray(a.deviceTypes) || !a.deviceTypes.includes(deviceInfo.deviceType) ||
      !b || b.tag !== 'v' + b.versionName || b.versionCode !== code || a.versionCode !== code ||
      (!/^[0-9]+\.[0-9]+\.[0-9]+-pre[1-9][0-9]*$/.test(a.versionName) &&
        !(AppUpdatePolicy.revision(a.versionName)>0 && a.releaseKind==='preview')) ||
      !AppUpdatePolicy.validBaseline(a.versionName, code, b.versionName, b.versionCode,'preview') ||
      !AppUpdatePolicy.canInstall(code, name, a.versionCode, a.versionName, 'preview',false,'preview','preview') ||
      !Number.isInteger(a.runtimePlanProtocol) || a.runtimePlanProtocol < 0 || a.runtimePlanProtocol > 2 ||
      !Array.isArray(a.runtimeHostProtocols) || a.runtimeHostProtocols.length < 1 || a.runtimeHostProtocols.length > 8 ||
      a.runtimeHostProtocols.some((n: number, i: number): boolean => !Number.isInteger(n) || n < 1 || n > 999 || a.runtimeHostProtocols.indexOf(n) !== i)) {
      throw new Error('测试原件信息不完整');
    }
    const required = parseAppRuntimeRequirements(a.runtimeRequiredCapabilities, a.runtimeRequiredMajors);
    const asset: SideloadUpdateAsset = { product: 'sideload', tag: AppUpdatePolicy.tagFor(a.versionName,'preview'), versionName: a.versionName,
      versionCode: code, sourceRevision: a.sourceRevision, source: 'private-trial', releaseKind: 'preview', artifactId: v.id,
      baseStable: { tag: b.tag, versionCode: b.versionCode, versionName: b.versionName },
      name: 'amcl-v' + a.versionName + '-default-unsigned.hap', sizeBytes: v.sizeBytes, sha256: v.sha256,
      url: 'https://amcl.lovedhy.cn/api/packages/trials/file/' + v.sha256, legacyUniversal: false,
      runtimePlanProtocol: a.runtimePlanProtocol, runtimeHostProtocols: a.runtimeHostProtocols.slice(),
      runtimeRequiredCapabilities: required.runtimeRequiredCapabilities, runtimeRequiredMajors: required.runtimeRequiredMajors };
    return new PrivateUpdateTrial(asset, v.ticket, began + v.validForMs);
  }

  /** 统一下载器只接收本轮票据，禁止镜像、重定向及跨原件使用。重启后重新向官网兑换。 */
  source(asset: SideloadUpdateAsset): SideloadDownloadSource {
    const remaining = Math.floor(this.deadline - testNapi.downloadSteadyTime());
    if (!PrivateUpdateTrial.available() || remaining <= 0 || remaining > 1200000 || !this.ticket ||
      asset.artifactId !== this.asset.artifactId || asset.sha256 !== this.asset.sha256 || asset.url !== this.asset.url ||
      asset.source !== 'private-trial' || asset.sizeBytes !== this.asset.sizeBytes) throw new Error('测试授权已失效，请重新输入授权码');
    return { label: 'AMCL 官网测试包', url: this.asset.url, token: this.ticket,
      authorizedPolicy: { singleUse: false, maxHttpAttempts: 4, validForNewRequestMs: remaining, maxBytes: this.asset.sizeBytes } };
  }

  close(): void { this.ticket = ''; this.deadline = 0; }
}
