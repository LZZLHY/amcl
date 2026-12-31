/** 更新要求独立于内容投递。服务端签名、确切在架原件和当前安装资格缺一不可。 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { AtomicFileWriter } from 'commons';
import { ProductBuildProfile } from 'entry/ProductBuildProfile';
import { UpdateChecker, UpdateManifest } from 'update';
import { LocalAudience, UpgradeRule, PolicyFeed, needsUpgrade, mandatoryAt } from './MessageRules';
import { MessageLifecycle, VerifiedLaunchLimit } from './MessageLifecycle';
import { authenticatedPolicy, downloadFeed, marketUpgrade } from './AnnouncementTransport';

interface SavedPolicy { raw: string; sequence: number; issued: number; }
export class UpgradeDecision {
  rule: UpgradeRule = new UpgradeRule();
  manifest: UpdateManifest | null = null;
  expires: number = 0;
  channel: string = '';
  required(now: number): boolean { return now < this.expires && mandatoryAt(this.rule,now); }
}
/** 紧急策略不能跳过产品、签名和交付约束，亦不能把发布后的新头挪给旧策略。 */
export function matchesTarget(r: UpgradeRule,m: UpdateManifest,product: string): boolean {
  return r.publication === m.publicationId && r.targetName === m.versionName && r.targetCode === m.versionCode && r.targetKind===m.releaseKind &&
    r.channel === m.updateChannel && m.delivery?.ready === true &&
    UpdateChecker.targetKey(m,product) === m.tag+':'+m.versionCode+':'+r.sha;
}
export class UpgradePolicy {
  private saved: SavedPolicy = {raw:'',sequence:0,issued:0};
  private decision: UpgradeDecision | null = null;
  private round: number = 0;
  private next: number = 0;
  private current: string = '';
  private alert: string = '';
  private alertLevel: boolean = false;
  /** 升级要求发出后再次调整范围时，必须允许一条新的明确说明。 */
  private lastRule:string='';

  initialize(ctx: common.UIAbilityContext): void {
    try {
      const cache=JSON.parse(fs.readTextSync(ctx.filesDir+'/amcl-message-policy.json')) as SavedPolicy;
      if (Number.isSafeInteger(cache.sequence) && Number.isSafeInteger(cache.issued) && typeof cache.raw === 'string') this.saved=cache;
    } catch (_) { /* 首次安装没有缓存。 */ }
  }
  active(now: number): UpgradeDecision | null {
    const d=this.decision;
    return d && now < d.expires && now < d.rule.end && now >= d.rule.start ? d : null;
  }
  /** 同一策略续签时不打断玩家阅读，摘要、目标和范围发生变化才撤去旧提示。 */
  stillCurrent(d:UpgradeDecision,now:number):boolean {
    const current=this.active(now);
    return current!==null && d.channel===current.channel && JSON.stringify(d.rule)===JSON.stringify(current.rule);
  }
  shouldAlert(now: number): boolean {
    const d=this.active(now);
    return d !== null && d.rule.level!=='normal' && (this.alert!==d.rule.id || !this.alertLevel && d.required(now));
  }
  acknowledge(d: UpgradeDecision): void { this.alert=d.rule.id; this.alertLevel=d.required(Date.now()); }
  disable(ctx: common.UIAbilityContext): void {
    this.round++; this.decision=null; this.current=''; this.next=0;this.lastRule='';this.alert='';this.alertLevel=false;
    MessageLifecycle.publish(ctx,null,'');
  }
  async refresh(ctx: common.UIAbilityContext,a: LocalAudience,seed: string,force: boolean,authorized: () => boolean): Promise<void> {
    const now=Date.now();
    MessageLifecycle.currentChannel(a.channel);
    const identity=a.product+'/'+a.channel+'/'+a.version;
    if (identity!==this.current) {
      if(this.current) {this.disable(ctx);MessageLifecycle.currentChannel(a.channel);}
      this.current=identity;this.next=0;
    }
    if(!force && this.next>now && this.next-now<=300000)return;
    const round=++this.round;
    this.next=now+60000;
    let feed:PolicyFeed;
    let raw:string;
    try {
      raw=(await downloadFeed(true,a.test,'')).body;
      feed=await authenticatedPolicy(raw,a.test);
      if (feed.sequence<this.saved.sequence || feed.sequence===this.saved.sequence && feed.issued<this.saved.issued) return;
    } catch (_) {
      // 短期已确认限制在本地自然失效，网络错误不能签发或延长任何限制。
      if(!this.saved.raw || this.decision!==null)return;
      try { raw=this.saved.raw;feed=await authenticatedPolicy(raw,a.test); } catch (_) { return; }
    }
    if(round!==this.round||!authorized())return;
    const saved: SavedPolicy={raw:raw,sequence:feed.sequence,issued:feed.issued};
    AtomicFileWriter.write(ctx.filesDir+'/amcl-message-policy.json',JSON.stringify(saved));
    this.saved=saved;
    this.next=Date.now()+300000;
    // 提醒存储故障时没有可信的分流种子。不能按空串分组，也不能据此签发局部限制。
    const rule=feed.items.find((r: UpgradeRule):boolean=>(seed.length>0 || r.rollout===100) && needsUpgrade(r,a,seed,Date.now()));
    if(!rule) {
      this.decision=null;this.alert='';this.alertLevel=false;this.lastRule='';
      MessageLifecycle.publish(ctx,null,a.channel);
      return;
    }
    // 已确认的撤回、降级或目标替换应先解除旧限制，即使新包的网络检查随后失败。
    // 跨进程恢复时 lastRule 为空。连尚未到截止时间的决定一起比对，不能等旧目标生效才发现换代。
    const previous = MessageLifecycle.limit(ctx, true);
    const identityOfRule = JSON.stringify(rule);
    const changed = this.lastRule !== '' && this.lastRule !== identityOfRule;
    if (changed || (previous !== null && (previous.ruleIdentity !== identityOfRule ||
      (rule.level !== 'required' && rule.level !== 'deadline')))) {
      MessageLifecycle.publish(ctx, null, a.channel);
      this.decision = null;
      this.alert = '';
      this.alertLevel = false;
    }
    this.lastRule = identityOfRule;
    const d=new UpgradeDecision();
    d.rule=rule;d.expires=Math.min(rule.end,feed.expires);d.channel=a.channel;
    if (a.product==='store') {
      if(!await marketUpgrade(ctx,rule.storeCode,false)) {
        if(round===this.round&&authorized()) { this.decision=null;MessageLifecycle.publish(ctx,null,a.channel); }
        return;
      }
    } else {
      const result=await UpdateChecker.checkForUpdate(undefined,ProductBuildProfile.product,a.channel);
      if(round!==this.round||!authorized())return;
      if(!result.ok) return;
      if(!result.hasUpdate || !result.manifest || !matchesTarget(rule,result.manifest,a.product)) {
        this.decision=null;MessageLifecycle.publish(ctx,null,a.channel);return;
      }
      d.manifest=result.manifest;
    }
    if(round!==this.round||!authorized()||Date.now()>=d.expires)return;
    const from=rule.level==='required'?rule.start:rule.deadline;
    const gate:VerifiedLaunchLimit = { product:ProductBuildProfile.product,version:a.version,code:a.code,channel:a.channel,
      issued:feed.issued,expires:d.expires,from:from,id:rule.id,title:rule.title,ruleIdentity:identityOfRule };
    MessageLifecycle.publish(ctx,rule.level==='required'||rule.level==='deadline'?gate:null,a.channel);
    this.decision=d;
  }
}
