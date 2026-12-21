/** 消息服务只访问固定官网端点。私有策略公钥与应用签名、JDK 目录签名相互独立。 */
import { http } from '@kit.NetworkKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { updateManager } from '@kit.AppGalleryKit';
import { pushService } from '@kit.PushKit';
import { notificationManager } from '@kit.NotificationKit';
import { AMCL_WEB_BASE } from 'commons';
import { ProductBuildProfile } from 'entry/ProductBuildProfile';
import { PolicyFeed, parsePolicies } from './MessageRules';

const PUBLIC_SPKI: string = 'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEE7Wh8xumgH0Bt8ASDp3EHhkGVMGJRd8prckubHs3qNjbPPEZHs9+cZMDVvQinAk2kVFLutBR6lWoOVb6LTyCGA==';
const BASE: string = AMCL_WEB_BASE + '/api/announcements/v1';
interface SignedPolicy { payload: string; signature: string; }
interface Subscription { enabled: boolean; secret: string; token: string; }
interface Interaction { id: string; event: string; }
export interface DownloadedFeed { body: string; etag: string; unchanged: boolean; }

/** 已发布策略直接验证服务端签发的原始 UTF-8，禁止重新序列化后判断。 */
export async function authenticatedPolicy(raw: string, test: boolean): Promise<PolicyFeed> {
  if (raw.length > 150000) throw new Error('更新策略过大');
  const envelope = JSON.parse(raw) as SignedPolicy;
  if (typeof envelope.payload !== 'string' || typeof envelope.signature !== 'string' || envelope.signature.length > 120) throw new Error('更新策略签名缺失');
  const codec = new util.Base64Helper();
  const generator = cryptoFramework.createAsyKeyGenerator('ECC256');
  const pair = await generator.convertKey({data:codec.decodeSync(PUBLIC_SPKI)},null);
  const verifier = cryptoFramework.createVerify('ECC256|SHA256');
  await verifier.init(pair.pubKey);
  if (!await verifier.verify({ data:new util.TextEncoder().encodeInto(envelope.payload) },
    { data:codec.decodeSync(envelope.signature) })) throw new Error('更新策略签名无效');
  return parsePolicies(envelope.payload,test,Date.now());
}
export function illustration(hash: string): string {
  return new RegExp('^[0-9a-f]{64}$').test(hash) ? BASE+'/images/'+hash : '';
}
export async function downloadFeed(policy: boolean,test: boolean,etag: string): Promise<DownloadedFeed> {
  const request=http.createHttp();
  const headers: Record<string,string> = { 'Accept':'application/json' };
  if (etag && !policy) headers['If-None-Match']=etag;
  try {
    const options: http.HttpRequestOptions = { method:http.RequestMethod.GET,header:headers,usingCache:false,
      expectDataType:http.HttpDataType.STRING,connectTimeout:4500,readTimeout:6500,maxLimit:480000 };
    if (deviceInfo.sdkApiVersion >= 23) options.maxRedirects=0;
    const result = await request.request(BASE+(policy?'/policies':'')+(test?'?test=1':''),options);
    if (result.responseCode===304 && etag && !policy) return {body:'',etag:etag,unchanged:true};
    if (result.responseCode!==200 || typeof result.result!=='string') throw new Error('消息服务暂不可用');
    const map=result.header as Record<string,string>;
    const candidate=map['etag'] ?? map['ETag'] ?? '';
    return {body:result.result,etag:typeof candidate==='string' && new RegExp('^"[0-9a-f]{64}"$').test(candidate)?candidate:'',unchanged:false};
  } finally { request.destroy(); }
}
async function send(path: string, content: string): Promise<void> {
  const request=http.createHttp();
  try {
    const options:http.HttpRequestOptions={method:http.RequestMethod.POST,header:{'Content-Type':'application/json'},
      extraData:content,usingCache:false,expectDataType:http.HttpDataType.STRING,connectTimeout:5000,readTimeout:6000,maxLimit:16384};
    if (deviceInfo.sdkApiVersion>=23) options.maxRedirects=0;
    const response=await request.request(BASE+path,options);
    if(response.responseCode!==204) throw new Error('消息服务未确认操作');
  } finally { request.destroy(); }
}
/** 仅在用户明确选择匿名反馈后调用，不传随机种子、账号、版本或行为计数。 */
export async function eventReport(id: string,event: string): Promise<void> {
  const item: Interaction={id:id,event:event};
  await send('/events',JSON.stringify(item));
}
/** 授权只发生在设置页主动开启时。令牌只在内存中使用；停订可单独依靠撤销凭据。 */
export async function subscribe(context: common.UIAbilityContext,secret: string,enabled: boolean,interactive: boolean): Promise<void> {
  let token:string='';
  if (enabled) {
    if (!notificationManager.isNotificationEnabledSync() && interactive) await notificationManager.requestEnableNotification(context);
    if (!notificationManager.isNotificationEnabledSync()) throw new Error('系统通知未获授权');
    token=await pushService.getToken();
    if (!token) throw new Error('无法取得推送资格');
  }
  const input: Subscription={enabled:enabled,secret:secret,token:token};
  await send('/subscription',JSON.stringify(input));
}
/** 已安装版本与应用市场实际可用安装码共同判断。只有用户点击后才打开官方升级界面。 */
export async function marketUpgrade(context: common.UIAbilityContext,minimum: number,show: boolean): Promise<boolean> {
  if (!ProductBuildProfile.storeChannel || !AppStorage.get<boolean>('appInForeground')) return false;
  const result=await updateManager.checkAppUpdate(context);
  if (result.updateAvailable!==updateManager.UpdateAvailableCode.LATER_VERSION_EXIST || (result.versionCode ?? 0)<minimum) return false;
  if (!AppStorage.get<boolean>('appInForeground'))return false;
  if (show) await updateManager.showUpdateDialog(context);
  return true;
}
