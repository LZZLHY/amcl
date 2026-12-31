/**
 * 启动器进程唯一的消息所有者。先合并缓存，再独立刷新内容和更新策略。
 * 持久计数与消息列表分开，清空列表、重新编辑或切换页面均不能重置频控。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { i18n } from '@kit.LocalizationKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { DeviceProfile, AtomicFileWriter } from 'commons';
import { ProductBuildProfile } from 'entry/ProductBuildProfile';
import { PreferenceManager, GameStorage } from 'feature_system';
import { UpdateChecker } from 'update';
import { AppMessage, AppMessageActionType, AppMessageKind, getAppMessageStore } from '../components/AppMessageStore';
import { refreshUnreadCount } from '../components/AppNotifier';
import { MessageLifecycle } from './MessageLifecycle';
import { downloadFeed, eventReport, subscribe } from './AnnouncementTransport';
import { UpgradePolicy } from './UpgradePolicy';
import { MessageFeed, MessageOptions, MessageUsage, MessageRule, LocalAudience, MessageReceipt, qualified, canPresent, displayed,
  getReceipt, parseMessages, titleOf, bodyOf, recordOpen, MESSAGE_PREFIX, DAY_MS, loginReminder, LOGIN_REMINDER_ID } from './MessageRules';

class MessageCache {
  etag: string = '';
  at: number = 0;
  body: string = '';
}
class SubscriptionState {
  secret: string = '';
  cancelPending: boolean = false;
  // 新版预提交的开通事务。旧记录的 cancelPending 仍按旧版退订含义处理。
  enabling?: boolean;
}
export class AnnouncementService {
  private static owner: AnnouncementService | undefined = undefined;
  static shared(): AnnouncementService {
    if (!AnnouncementService.owner) AnnouncementService.owner=new AnnouncementService();
    return AnnouncementService.owner;
  }
  readonly upgrade:UpgradePolicy=new UpgradePolicy();
  private context?:common.UIAbilityContext;
  // 升级策略只依赖产品和已确认的渠道。提醒记录损坏时不以默认选项代替用户选择。
  private policyContext?:common.UIAbilityContext;
  private pref?:PreferenceManager;
  private usage:MessageUsage=new MessageUsage();
  private cache:MessageCache=new MessageCache();
  private feed:MessageFeed=new MessageFeed();
  private sub:SubscriptionState=new SubscriptionState();
  private networkRound:number=0;
  private refreshJob:Promise<void>|null=null;
  private projected:Promise<void>=Promise.resolve();
  private silent:boolean=true;
  private attempt:number=0;
  private syncedToken:boolean=false;
  private updatingPush:boolean=false;
  private snoozed:boolean=false;
  private presentId:string='';
  private settingsRevision:number=0;
  private paused:boolean=false;
  private freshInstall:boolean=false;
  private loginKind_:string='';
  /** 主页传入本地迁移类别，不向清单、回执、订阅或日志传递账号状态。 */
  syncLoginReminder(kind:string):void {
    const changed=this.loginKind_!==kind;
    this.loginKind_=kind;
    if(!this.context)return;
    const first=this.recordLoginStart_();
    if(changed||first)this.project().catch(()=>{});
  }
  private recordLoginStart_():boolean {
    if(!this.loginKind_||!this.context||MessageLifecycle.suppressed())return false;
    const now=Date.now(),at=this.usage.loginFirstAt??0;
    if(Number.isSafeInteger(at)&&at>0&&at<=now)return false;
    this.usage.loginFirstAt=now;
    try{this.save();}catch(_){this.usage.loginFirstAt=at;return false;}
    return true;
  }
  /** 展示、入箱和详情使用同一份即时规则。登录完成立即失效，不需要等下一轮网络刷新。 */
  private activeMessages_(now:number):MessageRule[]{
    if(!this.context)return [];
    const usable=this.usable();
    const items=usable?this.feed.items.slice():[];
    const hint=loginReminder(this.feed,this.audience,this.usage,this.loginKind_,now,usable);
    if(hint)items.push(hint);
    return items;
  }
  private audience:LocalAudience=new LocalAudience();
  private updateAudience():void {
    const a=new LocalAudience();
    a.product=ProductBuildProfile.storeChannel?'store':ProductBuildProfile.product==='desktop'?'desktop':'sideload';
    a.test=ProductBuildProfile.product==='default';
    a.version=UpdateChecker.currentVersionName();a.releaseKind=UpdateChecker.installedKind(a.version);a.code=UpdateChecker.currentVersionCode();
    a.channel=ProductBuildProfile.storeChannel?'stable':this.pref?.appUpdateChannel ?? 'stable';
    a.device=DeviceProfile.isPhone()?'phone':DeviceProfile.isTablet()?'tablet':'desktop';
    a.api=deviceInfo.sdkApiVersion;
    a.language=i18n.System.getSystemLanguage().toLowerCase().startsWith('en')?'en':'zh';
    this.audience=a;
    MessageLifecycle.currentChannel(a.channel);
  }
  /** 该判据必须在启动目录创建前读取，旧用户缺少历史时保守地不展示新手专属消息。 */
  beforeStorage(ctx:common.UIAbilityContext):void {
    if(this.context)return;
    this.freshInstall=GameStorage.isFreshInstall(ctx);
  }
  initialize(ctx:common.UIAbilityContext):void {
    if(this.context)return;
    this.pref=new PreferenceManager(ctx);
    this.updateAudience();
    if (!this.policyContext) { this.upgrade.initialize(ctx); this.policyContext=ctx; }
    const file=ctx.filesDir+'/amcl-message-usage.json';
    if(fs.accessSync(file)){
      const u=JSON.parse(fs.readTextSync(file)) as MessageUsage;
      if(typeof u.seed!=='string' || !u.seed || !u.options || !Array.isArray(u.receipts) || !Array.isArray(u.dialogs) || !Array.isArray(u.finishIds) ||
        !Number.isSafeInteger(u.opens) || u.opens<0) throw new Error('本机提醒记录不可读');
      this.usage=u;
    }else{
      this.usage.seed=util.generateRandomUUID();
      this.usage.newInstall=this.freshInstall;
      AtomicFileWriter.write(file,JSON.stringify(this.usage));
    }
    try{
      const cache=JSON.parse(fs.readTextSync(ctx.filesDir+'/amcl-message-feed.json')) as MessageCache;
      const parsed=parseMessages(cache.body,this.audience.test);
      if(Number.isSafeInteger(cache.at)&&typeof cache.etag==='string'){this.feed=parsed;this.cache=cache;}
    }catch(_){ /* 缓存不可用时重新拉取整份。 */ }
    try {
      const state=JSON.parse(fs.readTextSync(ctx.filesDir+'/amcl-message-subscription.json')) as SubscriptionState;
      if(typeof state.secret==='string'&&typeof state.cancelPending==='boolean')this.sub=state;
    }catch(_){ /* 没有订阅凭据时不自动订阅。 */ }
    // 开通请求先持久化撤销凭据。偏好成功落盘是提交点，中断后按已确认的选择收敛。
    if (this.sub.enabling === true && this.usage.options.system && this.sub.secret) {
      this.sub.cancelPending = false;
    } else if (this.sub.cancelPending || !this.sub.secret) {
      this.usage.options.system = false;
    }
    this.context=ctx;
  }
  private save():void {
    if(!this.context)throw new Error('提醒尚未就绪');
    AtomicFileWriter.write(this.context.filesDir+'/amcl-message-usage.json',JSON.stringify(this.usage));
  }
  private saveSub():void {
    if(!this.context)throw new Error('提醒尚未就绪');
    AtomicFileWriter.write(this.context.filesDir+'/amcl-message-subscription.json',JSON.stringify(this.sub));
  }
  options():MessageOptions { return JSON.parse(JSON.stringify(this.usage.options)) as MessageOptions; }
  english():boolean{return this.audience.language==='en';}
  allows():boolean {
    return !!this.context && (!ProductBuildProfile.storeChannel || this.pref?.privacyAgreed===true && this.usage.options.storeService);
  }
  pushAvailable():boolean{return this.allows()&&this.feed.pushReady&&!ProductBuildProfile.storeChannel&&!this.audience.test;}
  private online():boolean {
    return this.allows()&&!this.paused&&AppStorage.get<boolean>('appInForeground')===true;
  }
  /** 设置保存失败不会把新值发布给 UI。停订先留下可重试的撤销任务。 */
  async configure(next:MessageOptions):Promise<void>{
    if(!this.context||this.updatingPush) throw new Error('提醒正在更新，请稍后再试');
    if(next.system&&!this.usage.options.system&&(!next.official||next.inboxOnly||ProductBuildProfile.storeChannel))throw new Error('请先启用官方公告并关闭仅入箱');
    if(!next.official || next.inboxOnly || ProductBuildProfile.storeChannel)next.system=false;
    const old=this.usage.options;
    this.updatingPush=true;
    try{
      if (next.system && !old.system) {
        if (!this.pushAvailable() || !this.online()) throw new Error('当前产品或服务暂未开通系统通知');
        if (!this.sub.secret) this.sub.secret = util.generateRandomUUID() + '-' + util.generateRandomUUID();
        this.sub.enabling = true;
        this.sub.cancelPending = true;
        this.saveSub();
        await subscribe(this.context, this.sub.secret, true, true);
      }
      this.usage.options = next;
      try { this.save(); } catch (error) {
        this.usage.options = old;
        // 未确认开通时保留原撤销凭据，按关闭意图补偿；失败由下一轮前台刷新重试。
        if (next.system && !old.system) await this.cancelPush().catch(() => {});
        throw error as Error;
      }
      if (next.system && !old.system) {
        // 首次写入和已提交的偏好已足以恢复。完成标记写失败也不能反向撤销已确认的订阅。
        this.sub.cancelPending = false;
        this.sub.enabling = false;
        this.syncedToken = true;
        try { this.saveSub(); } catch (_) { /* 下次启动会按已提交状态续订。 */ }
      } else if (!next.system && this.sub.secret) {
        this.sub.enabling = false;
        this.sub.cancelPending = true;
        // 偏好中的关闭意图已落盘。中断后即使未写回标记，也会根据该意图重试。
        this.syncedToken = false;
      }
      this.settingsRevision++;this.networkRound++;
      if(!this.allows())this.upgrade.disable(this.context);
      await this.project();
      if(this.sub.cancelPending)await this.cancelPush();
      if(this.allows() && old.storeService!==next.storeService)await this.refresh(true);
    }finally{this.updatingPush=false;}
  }
  private async cancelPush():Promise<void>{
    if(!this.sub.secret)return;
    await subscribe(this.context!,this.sub.secret,false,false);
    const old = this.sub;
    this.sub = new SubscriptionState();
    this.syncedToken = false;
    try { this.saveSub(); } catch (error) { this.sub = old; throw error as Error; }
  }
  private async renewPush():Promise<void>{
    if(!this.context||this.updatingPush||(this.syncedToken&&!this.sub.cancelPending)||!this.sub.secret||!this.online())return;
    this.updatingPush=true;
    try{
      if (!this.usage.options.system) await this.cancelPush();
      else if (this.pushAvailable()) {
        await subscribe(this.context, this.sub.secret, true, false);
        if (this.sub.enabling) { this.sub.enabling = false; this.sub.cancelPending = false; this.saveSub(); }
        this.syncedToken = true;
      }
    }finally{this.updatingPush=false;}
  }
  /** 只在真实可交互首页消费冷启动或长后台返回，init 重试不会增加次数。 */
  enter(ctx:common.UIAbilityContext,game:boolean):boolean {
    this.paused=game;
    try {
      this.initialize(ctx);this.updateAudience();
      const fresh=MessageLifecycle.consume(Date.now(),this.feed.settings.returnMinutes,game);
      if(fresh){
        recordOpen(this.usage,this.audience.version,Date.now());
        this.snoozed=false;this.presentId='';
      }
      this.silent=MessageLifecycle.suppressed();
      this.recordLoginStart_();
      const games=MessageLifecycle.gameCount(ctx).count;
      if(fresh||this.usage.games!==games){this.usage.games=games;this.save();}
      if(!game)this.refresh(false).catch(()=>{});
      return fresh;
    } catch (_) {
      // 不能确认消息偏好时暂停内容、统计和订阅，首页仍保留重试计时器和签名撤回检查。
      this.context=undefined;
      this.networkRound++;
      if(!game)this.policyOnly_().catch(()=>{});
      return false;
    }
  }
  private async policyOnly_():Promise<void>{
    const ctx=this.policyContext;
    if(!ctx || ProductBuildProfile.storeChannel || !this.pref)return;
    this.updateAudience();
    const a=this.audience;
    const current=():boolean=>!this.context && !this.paused && AppStorage.get<boolean>('appInForeground')===true &&
      this.pref?.appUpdateChannel===a.channel;
    // 没有已持久化的分流种子，只接受适用全量规则，不重新抽取分组。
    if(current())await this.upgrade.refresh(ctx,a,'',false,current);
  }
  setPaused(value:boolean):void{this.paused=value;}
  /** 只消费账本确认成功的会话，按活动去重，不从退出码猜测成功。 */
  finish(ctx:common.UIAbilityContext,id:number):void{
    this.initialize(ctx);
    if(!Number.isSafeInteger(id)||id<=0||this.usage.finishIds.includes(id))return;
    this.usage.finishes++;this.usage.finishIds.push(id);
    this.usage.finishIds=this.usage.finishIds.slice(-256);this.save();
  }
  private usable():boolean{
    const age=Date.now()-this.cache.at;
    return this.allows() && age>=0 && age<DAY_MS && this.feed.settings.enabled;
  }
  async refresh(force:boolean):Promise<void> {
    if (!this.context && this.policyContext) {
      try { this.initialize(this.policyContext); } catch (_) { await this.policyOnly_(); }
    }
    if(!this.context) {
      if(force)throw new Error('本机提醒记录不可用');
      return;
    }
    this.updateAudience();
    const a=this.audience, now=Date.now();
    const settings=this.settingsRevision;
    const channel=a.channel;
    const current=():boolean=>this.online()&&this.settingsRevision===settings &&
      (ProductBuildProfile.storeChannel||this.pref?.appUpdateChannel===channel);
    // 先启动独立策略检查。即使铃铛记录损坏、读取超时，也能收到签名撤回。
    const upgrade=this.online()?this.upgrade.refresh(this.context,a,this.usage.seed,force,current).catch(()=>{}):Promise.resolve();
    await this.project();
    if(!current()){
      if(force)throw new Error('当前无法刷新官方消息');
      return;
    }
    if(this.refreshJob){await this.refreshJob;await upgrade;return;}
    if(!force && (now>=this.cache.at && now-this.cache.at<this.feed.settings.refreshMinutes*60000 ||
      now>=this.attempt&&now-this.attempt<60000)){
      this.renewPush().catch(()=>{});await upgrade;return;
    }
    this.attempt=now;
    const round=++this.networkRound;
    const next=this.pull(round,a,current);
    this.refreshJob=next;
    try{await next;}finally{
      if(this.refreshJob===next)this.refreshJob=null;
      this.renewPush().catch(()=>{});
      await upgrade;
    }
  }
  private async pull(round:number,a:LocalAudience,current:()=>boolean):Promise<void>{
    const reply=await downloadFeed(false,a.test,this.cache.etag);
    if(!current()||round!==this.networkRound||!this.context)throw new Error('本次刷新已取消');
    const raw=reply.unchanged?this.cache.body:reply.body;
    const feed=parseMessages(raw,a.test);
    if(feed.sequence<this.feed.sequence)throw new Error('消息清单已经过期');
    const cache:MessageCache={etag:reply.etag,at:Date.now(),body:raw};
    AtomicFileWriter.write(this.context.filesDir+'/amcl-message-feed.json',JSON.stringify(cache));
    this.feed=feed;this.cache=cache;
    await this.project();
  }
  /** 投影串行化，不能用上一次列表的读状态覆盖正在发生的标读和清空。 */
  private project():Promise<void>{
    const job=this.projected.then(async():Promise<void>=>{
      if(!this.context)return;
      const store=getAppMessageStore();await store.init(this.context);
      const now=Date.now(),en=this.english();
      const items:AppMessage[]=[];const first:string[]=[];
      const before=JSON.stringify(this.usage.receipts);
      const previous=store.list();
      // 隐藏或暂停的消息恢复时保留读状态，清空过的消息保持永久抑制。
      for(const saved of previous){
        if(saved.action.type!==AppMessageActionType.OPEN_ANNOUNCEMENT)continue;
        const known=this.usage.receipts.find((v:MessageReceipt):boolean=>v.id===saved.action.payload);
        if(known)known.read=saved.read;
      }
      const activeItems=this.activeMessages_(now);
      {
        for(const r of activeItems){
          if(!qualified(r,this.audience,this.usage,this.feed.settings,now) || (!r.keep&&!this.usage.options.inboxOnly))continue;
          const receipt=getReceipt(this.usage,r);
          const entry:AppMessage={id:MESSAGE_PREFIX+r.id,kind:AppMessageKind.INFO,title:titleOf(r,en),body:bodyOf(r,en),
            createdAt:now,read:receipt.read===true,action:{type:AppMessageActionType.OPEN_ANNOUNCEMENT,payload:r.id}};
          items.push(entry);
          if(!receipt.delivered||receipt.hidden)first.push(entry.id);
        }
      }
      await store.reconcileAnnouncements(items,first);
      for(const receipt of this.usage.receipts){
        const current=items.some((m:AppMessage):boolean=>m.action.payload===receipt.id);
        if(!current&&previous.some((m:AppMessage):boolean=>m.action.type===AppMessageActionType.OPEN_ANNOUNCEMENT&&m.action.payload===receipt.id))
          receipt.hidden=true;
      }
      for(const r of activeItems){
        if(!first.includes(MESSAGE_PREFIX+r.id))continue;
        const receipt=getReceipt(this.usage,r);
        if(!receipt.delivered&&r.style==='inbox')displayed(this.usage,r,now);
        receipt.delivered=true;receipt.hidden=false;
      }
      this.usage.receipts=this.usage.receipts.filter((v:MessageReceipt):boolean=>v.muted||v.cleared||!v.until||now<v.until+90*DAY_MS);
      if(before!==JSON.stringify(this.usage.receipts))this.save();
      refreshUnreadCount();
      AppStorage.setOrCreate<number>('amclRemoteMessagesRevision',(AppStorage.get<number>('amclRemoteMessagesRevision')??0)+1);
    });
    this.projected=job.catch(()=>{});return job;
  }
  find(id:string):MessageRule|null {
    const r=this.activeMessages_(Date.now()).find((item:MessageRule):boolean=>item.id===id);
    return r&&qualified(r,this.audience,this.usage,this.feed.settings,Date.now())?r:null;
  }
  /** ArkUI 可为 @State 生成代理，比较完整的本地快照，不依赖 JS 引用恰好相同。 */
  same(r:MessageRule):boolean {
    const live=this.find(r.id);
    return live!==null && (live===r||JSON.stringify(live)===JSON.stringify(r));
  }
  next():MessageRule|null{
    if(this.silent||this.paused||this.snoozed||this.presentId)return null;
    const now=Date.now();
    const items=this.activeMessages_(now).filter((r:MessageRule):boolean=>canPresent(r,this.audience,this.usage,this.feed.settings,now));
    items.sort((a:MessageRule,b:MessageRule):number=>b.priority-a.priority||b.start-a.start||a.id.localeCompare(b.id));
    return items.length ? items[0] : null;
  }
  suppress():void { this.snoozed=true; }
  /** 自动弹窗仅在真实显示回调中扣减次数，查看历史消息不扣。 */
  visible(r:MessageRule):boolean{
    if(this.presentId===r.id)return this.same(r);
    if(this.next()?.id!==r.id||!this.same(r))return false;
    this.presentId=r.id;this.snoozed=true;
    displayed(this.usage,r,Date.now());this.save();this.report(r,'shown');
    return true;
  }
  /** 已入箱只代表送到本机。玩家实际打开详情时才允许反馈一次展示，排除后台收件。 */
  readDetail(r:MessageRule):void{
    if(!this.same(r))return;
    const receipt=getReceipt(this.usage,r);
    if(!receipt.detailSeen){
      receipt.detailSeen=true;this.save();
      if(r.style==='inbox'||receipt.shown===0)this.report(r,'shown');
    }
  }
  private report(r:MessageRule,event:string):void {
    if(r.id===LOGIN_REMINDER_ID)return;
    if(this.usage.options.statistics&&this.online()&&!this.audience.test&&!ProductBuildProfile.storeChannel)eventReport(r.id,event).catch(()=>{});
  }
  async act(r:MessageRule,action:string):Promise<void>{
    if(!this.same(r))return;
    const receipt=getReceipt(this.usage,r);
    if(action==='dismiss'||action==='primary'&&r.stopOnAction)receipt.muted=true;
    if(action==='primary')this.report(r,'action');
    this.save();
    if(action==='dismiss'||action==='primary'){
      await getAppMessageStore().markRead(MESSAGE_PREFIX+r.id);refreshUnreadCount();
    }
  }
  cleared(list:AppMessage[]):void{
    for(const item of list){
      const receipt=this.usage.receipts.find((v:MessageReceipt):boolean=>item.id===MESSAGE_PREFIX+v.id);
      if(receipt){receipt.cleared=true;receipt.hidden=false;}
    }
    this.save();
  }
}
