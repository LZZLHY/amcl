/** 生产消息规则、消息存储、前台服务与页面方法。系统文件、网络、时钟和 SDK 能力在内存隔离。 */
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { makePureEtsLoader } from './lib/load-pure-ets.mjs';
import { loadActionComponent } from './lib/unified-actions-fixture.mjs';
import { verifySkillCases } from './lib/skill-business-check.mjs';
const base='entry/src/main/ets/announcements/';
const {AppUpdatePolicy}=makePureEtsLoader()('update/src/main/ets/AppUpdatePolicy.ets');
const rules=makePureEtsLoader({update:{AppUpdatePolicy}})(base+'MessageRules.ets');
const {DAY_MS,MessageRule,MessageFeed,MessageUsage,LocalAudience,UpgradeRule}=rules;
// 真实高度判断只给正文设置上限。窗口缩小后不得继续用平板的全高预算。
const Frame=loadActionComponent(base+'AnnouncementCard.ets','AnnouncementCard',{methods:['bodyLimit_']});
const frame=new Frame();
for(const [h,top,bottom,limit] of [[900,20,15,358],[340,18,12,130],[280,0,0,100],[150,12,24,1],[NaN,-10,NaN,358]]){
  Object.assign(frame,{windowHeight_:h,topSafe_:top,bottomSafe_:bottom});
  assert.equal(frame.bodyLimit_(),limit);
}
const id='1e9ff527-6c50-4021-aeee-c5a056065e1f', now=1800000000000;
const item=Object.assign(new MessageRule(),{id,title:'社区邀请',body:'支持 AMCL',theme:'star',category:'support',action:'github',style:'dialog',
  minOpens:5,minGames:1,limit:3,intervalHours:720,intervalOpens:10,start:now-DAY_MS});
const feed=Object.assign(new MessageFeed(),{sequence:1,items:[item]});
const parse=r=>rules.parseMessages(JSON.stringify({...feed,items:[r]}),false);
assert.equal(parse(item).items[0].id,id);
for(const patch of [{action:'pages/SoftwareUpdatePage'},{category:'official'},{image:'https://other.invalid/x'},{minOpens:-1},{limit:1000},{testOnly:true},{body:'\0'}])
  assert.throws(()=>parse({...item,...patch}));
assert.throws(()=>rules.parseMessages(JSON.stringify({...feed,items:[item,item]}),false));
const a=Object.assign(new LocalAudience(),{product:'sideload',device:'phone',version:'1.0.8',code:100,channel:'stable',api:22});
// 旧客户端不认识的新动作不得混入普通消息。触发时从本机生成内容，不信任远端按钮、链接和玩家姓名。
const loginId='69d874d0-d08b-4586-bf8b-037b135b083a';
const special=Object.assign(new MessageRule(),{id:loginId,action:'microsoftLogin',style:'dialog',priority:3,
  dismissible:false,title:'ignored title',body:'https://example.invalid',primary:'ignored',value:'12',start:now-DAY_MS});
const addSpecial=(items,test=false)=>rules.parseMessages(JSON.stringify({...feed,test,items:[],loginReminders:items}),test);
assert.throws(()=>parse(special));assert.throws(()=>addSpecial([special,special]));
for (const bad of [{value:'0'},{value:'31'},{value:2},{value:'7.5'},{value:' 7'},{value:'07'},{action:'copy'},{push:true},
  {id:rules.LOGIN_REMINDER_ID},{style:'toast'},{priority:1},{delay:301},{testOnly:true},{limit:2},{image:'f'.repeat(64)}])
  assert.throws(()=>addSpecial([{...special,...bad}]));
{
  const seen=new MessageUsage();
  const first=new Date(2026,11,30,21,0,0).getTime();
  seen.loginFirstAt=first;rules.recordOpen(seen,a.version,first);
  const local=(kind='microsoft',time=first,body=feed,ok=true)=>rules.loginReminder(body,a,seen,kind,time,ok);
  assert.equal(local(''),null);assert.equal(local('current'),null);
  assert.match(local().body,/2027 年 1 月 6 日/);assert.match(local().bodyEn,/2027-01-06/);
  assert.match(local('retired').body,/备份/);assert.equal(local('choose').primary,'选择账号');
  assert.match(local('unreadable').body,/旧数据/);
  assert.match(local('microsoft',first+7*DAY_MS).body,/现在仍可登录/);
  assert.equal(local('microsoft',first-1),null);
  const remote=(patch={},fresh=true)=>local('microsoft',now,addSpecial([{...special,...patch}]),fresh);
  assert.equal(remote().value,'12');assert.equal(remote().primary,'重新登录');assert.doesNotMatch(remote().body,/example/);
  assert.equal(remote({device:'tablet'}),null);assert.equal(remote({end:now}),null);
  assert.equal(remote({channel:'preview'}),null);assert.equal(remote({language:'en'}),null);
  assert.equal(remote({},false),null);assert.equal(local('microsoft',now,addSpecial([])),null);
  assert.equal(local('microsoft',now,feed,false).value,'7');
  assert.equal(rules.canPresent(local(),a,seen,feed.settings,first),true);
  seen.options.inboxOnly=true;assert.equal(rules.canPresent(local(),a,seen,feed.settings,first),false);seen.options.inboxOnly=false;
  rules.displayed(seen,local(),first);
  assert.equal(rules.canPresent(remote(),a,seen,feed.settings,now),false,'调长建议时间不重复弹窗');
  assert.equal(rules.qualified(remote(),a,seen,feed.settings,now),true);
  seen.options.official=false;assert.equal(local(),null);
}
const u=Object.assign(new MessageUsage(),{seed:'local-only'});
const eligible=(t,r=item)=>rules.canPresent(r,a,u,feed.settings,t);
for(let i=1;i<=5;i++)rules.recordOpen(u,a.version,now-1);
assert.equal(eligible(now),false);
u.games=1;rules.recordOpen(u,a.version,now);assert.equal(eligible(now),true);
assert.equal(eligible(now,{...item,device:'tablet'}),false);
assert.equal(eligible(now,{...item,channel:'preview'}),false);
assert.equal(eligible(now,{...item,newOnly:true}),false);
assert.equal(eligible(now,{...item,minCampaignOpens:3}),false);
assert.equal(eligible(now,{...item,minFinishes:1}),false);
assert.equal(eligible(now,{...item,maxApi:20}),false);
assert.equal(eligible(now,{...item,language:'en'}),false);
assert.equal(eligible(now,{...item,end:now}),false);
assert.equal(rules.cohort(u.seed,id),rules.cohort(u.seed,id));
assert.equal(eligible(now,{...item,rollout:rules.cohort(u.seed,id)}),false);
assert.equal(eligible(now,{...item,rollout:rules.cohort(u.seed,id)+1}),true);
rules.displayed(u,item,now);
for(let i=0;i<9;i++)rules.recordOpen(u,a.version,now);
assert.equal(eligible(now+31*DAY_MS),false);
rules.recordOpen(u,'1.0.9-pre1',now);
assert.equal(u.versionOpens,1);assert.equal(eligible(now+29*DAY_MS),false);assert.equal(eligible(now+30*DAY_MS),true);
u.options.inboxOnly=true;assert.equal(eligible(now+30*DAY_MS),false);u.options.inboxOnly=false;
rules.getReceipt(u,item).muted=true;assert.equal(eligible(now+31*DAY_MS,{...item,title:'仅修字'}),false);
const p=Object.assign(new UpgradeRule(),{id,product:'sideload',channel:'stable',title:'升级提醒',body:'修复',start:now-1,end:now+DAY_MS,
  level:'deadline',minimum:'1.0.9',targetCode:101,targetName:'1.0.9',consequence:'暂停新游戏',deadline:now+20,publication:'a'.repeat(64),sha:'b'.repeat(64)});
const policy={schema:1,scope:'amcl.update.v1',test:false,sequence:5,items:[p],issued:now,expires:now+1800000};
assert.equal(rules.parsePolicies(JSON.stringify(policy),false,now).sequence,5);
assert.throws(()=>rules.parsePolicies(JSON.stringify(policy),false,now+1800000));
assert.throws(()=>rules.parsePolicies(JSON.stringify({...policy,expires:now+1800001}),false,now));
assert.ok(rules.needsUpgrade(p,a,u.seed,now));assert.ok(!rules.needsUpgrade(p,{...a,version:'1.0.9'},u.seed,now));
assert.ok(!rules.needsUpgrade(p,{...a,version:'1.0.9-dev1'},u.seed,now));
assert.ok(!rules.mandatoryAt(p,now));assert.ok(rules.mandatoryAt(p,now+20));assert.ok(!rules.mandatoryAt(p,p.end));
assert.ok(rules.needsUpgrade({...p,channel:'preview',minimum:'1.0.9-pre10',targetName:'1.0.9-pre10',targetCode:100},
  {...a,version:'1.0.9-pre2',channel:'preview'},u.seed,now));

// 相同数字的两类受众分别匹配，策略携带实际目标阶段。
const fourAudience={...a,version:'1.0.11.60',releaseKind:'preview'};
const fourRule={...p,release:'preview',minimum:'1.0.12.1',targetCode:160,targetName:'1.0.12.1',targetKind:'stable'};
assert(rules.matches(fourRule,fourAudience,u.seed,now));
assert(!rules.matches(fourRule,{...fourAudience,releaseKind:'stable'},u.seed,now));
assert(rules.needsUpgrade(fourRule,fourAudience,u.seed,now));
assert.throws(()=>rules.parsePolicies(JSON.stringify({...policy,items:[{...fourRule,targetKind:undefined}]}),false,now));
// 官网和 App 共用的跨系列排序样本。稳定版与开发者安装等其他准入不在消息端重写。
for (const [from,to,sign] of [['1.0.8-dev1','1.0.9-pre1',-1],['1.0.10-dev1','1.0.9-pre2',1],
  ['1.0.8-pre1','1.0.9-dev1',-1],['1.0.9-dev1','1.0.9-pre2',0],['1.0.9-pre2','1.0.9-pre10',-1],['1.0.8','1.0.9-pre1',-1]]) {
  assert.equal(Math.sign(AppUpdatePolicy.compare(from,to)),sign);
}

const files=new Map(),ctx={filesDir:'/private'},profile={product:'sideload',storeChannel:false};
let failWrite=false,version='1.0.8', inbox='',network=true,delivered=feed;
const kv=new Map([['appInForeground',true]]);
const oldStorage=globalThis.AppStorage;
globalThis.AppStorage={get:k=>kv.get(k),setOrCreate:(k,v)=>kv.set(k,v)};
const commons={AtomicFileWriter:{write(file,text){if(failWrite)throw Error('read-only');files.set(file,text);}},
  DeviceProfile:{isPhone:()=>true,isTablet:()=>false},AppLogger:{warn(){},info(){}},LOG_DOMAIN_UI:0};
const io={accessSync:f=>files.has(f),readTextSync:f=>{if(!files.has(f))throw Error('ENOENT');return files.get(f);}};
const deps={'@kit.CoreFileKit':{fileIo:io},'@kit.AbilityKit':{bundleManager:{BundleFlag:{GET_BUNDLE_INFO_DEFAULT:0},
  getBundleInfoForSelfSync:()=>({versionCode:100,versionName:version})}},commons,'entry/ProductBuildProfile':{ProductBuildProfile:profile}};
const lifecycle=makePureEtsLoader(deps)(base+'MessageLifecycle.ets');
const life=lifecycle.MessageLifecycle;
life.created({parameters:{amclReturnFromGame:true}},false);assert.equal(life.consume(now,30,false),false);
life.left(now);assert.equal(life.consume(now+60000,30,false),false);
life.left(now);assert.equal(life.consume(now+1800000,30,false),true);
life.left(now);life.internalReturn();assert.equal(life.consume(now+2000000,30,false),false);
life.recordGame(ctx,44);life.recordGame(ctx,44);assert.equal(life.gameCount(ctx).count,1);
const present=Date.now(),decision={id,product:'sideload',version,code:100,channel:'stable',issued:present,expires:present+60000,from:present-50};
life.publish(ctx,decision,'stable');assert.throws(()=>life.assertStart(ctx));
const child=makePureEtsLoader(deps)(base+'MessageLifecycle.ets').MessageLifecycle;
assert.throws(()=>child.assertStart(ctx));version='1.0.9';child.assertStart(ctx);version='1.0.8';
life.publish(ctx,null,'stable');child.assertStart(ctx);
const messages=makePureEtsLoader({'@kit.ArkData':{preferences:{getPreferences:async()=>({get:async()=>inbox,put:async(k,v)=>{inbox=v;},flush:async()=>{}})}},commons})('entry/src/main/ets/components/AppMessageStore.ets');
const store=messages.getAppMessageStore();await store.init(ctx);
const update={AppUpdatePolicy,UpdateChecker:{currentVersionName:()=>version,installedKind:name=>AppUpdatePolicy.releaseKind(name),currentVersionCode:()=>100,
  targetKey:m=>m.tag+':'+m.versionCode+':'+m.delivery.assets[0].sha256,
  checkForUpdate:async()=>({ok:true,hasUpdate:true,manifest:target})}};
const target={versionName:p.targetName,versionCode:p.targetCode,publicationId:p.publication,tag:'v1.0.9',updateChannel:'stable',delivery:{ready:true,assets:[{sha256:p.sha}]}};
let serverPolicy={...policy,issued:present,expires:present+800000,items:[]};
let subscriptions=0;
const transport={downloadFeed:async isPolicy=>{if(!network)throw Error('offline');return {body:JSON.stringify(isPolicy?serverPolicy:delivered),etag:'',unchanged:false};},
  authenticatedPolicy:async body=>rules.parsePolicies(body,false,Date.now()),eventReport:async()=>{},subscribe:async()=>{subscriptions++;}};
const modules={...deps,update,'./AnnouncementTransport':transport,'./MessageRules':rules,'./MessageLifecycle':lifecycle};
const upgrades=makePureEtsLoader(modules)(base+'UpgradePolicy.ets');
assert.ok(upgrades.matchesTarget(p,target,a.product));assert.ok(!upgrades.matchesTarget(p,{...target,publicationId:'new'},a.product));
const prod=makePureEtsLoader({...modules,'./UpgradePolicy':upgrades,'../components/AppMessageStore':messages,'../components/AppNotifier':{refreshUnreadCount(){}},
  '@kit.ArkTS':{util:{generateRandomUUID:()=>crypto.randomUUID()}},'@kit.LocalizationKit':{i18n:{System:{getSystemLanguage:()=> 'zh-CN'}}},
  '@kit.BasicServicesKit':{deviceInfo:{sdkApiVersion:22}},feature_system:{PreferenceManager:class{appUpdateChannel='stable';privacyAgreed=true;},GameStorage:{isFreshInstall:()=>false}}})(base+'AnnouncementService.ets');
const service=prod.AnnouncementService.shared();service.initialize(ctx);
const component=loadActionComponent('entry/src/main/ets/components/MessageCenterContent.ets','MessageCenterContent',{
  methods:['skillAction_','observeOptions_','readOptions_','changeOption_','service_','manualRefresh_','refresh_','unreadCount_'],
  dependencies:{'../announcements/AnnouncementService':prod,'entry/ProductBuildProfile':deps['entry/ProductBuildProfile'],
    './AppMessageStore':messages,'@kit.PerformanceAnalysisKit':{hilog:commons.AppLogger}},globals:{TAG:'test'}});
const page=Object.assign(new component(),{context:ctx,loaded:true,loadingError:'',savingOptions_:false});
const call=(method,args={})=>page.skillAction_(method,args);
const initial=await call('readMessagePreferences');
assert.equal(initial.official,true);assert.equal(initial.statistics,false);
const disabled=await call('setMessagePreference',{key:'support',enabled:false});
assert.equal(disabled.support,false);
assert.equal(JSON.parse(files.get('/private/amcl-message-usage.json')).options.support,false);
const denied=await call('setMessagePreference',{key:'system',enabled:true});
assert.equal(denied.state,'needsUser');assert.equal(subscriptions,0);
failWrite=true;
assert.equal((await call('setMessagePreference',{key:'support',enabled:true})).state,'failed');
assert.equal((await call('readMessagePreferences')).support,false);failWrite=false;
const old=page.observeOptions_;page.observeOptions_=()=>{throw Error('closed');};
const failRead=await call('readMessagePreferences');page.observeOptions_=old;
verifySkillCases('readMessagePreferences',initial,failRead,'L107');
verifySkillCases('setMessagePreference',disabled,denied,'L107');
const clock=Date.now();
delivered={...feed,items:[{...item,category:'official',theme:'notice',action:'close',minOpens:1,minGames:0,style:'inbox',limit:1,start:clock-1000}]};
life.left(clock-2000000);service.enter(ctx,false);
const refreshed=await call('refreshOfficialMessages');assert.equal(refreshed.state,'ready');assert.equal(refreshed.unread,1);
await store.markRead('remote-'+id);await service.refresh(true);assert.equal(store.unreadCount(),0);
const oldFeed=delivered;
delivered={...oldFeed,items:[],sequence:2};await service.refresh(true);assert.equal(store.size(),0);
delivered={...oldFeed,sequence:3};await service.refresh(true);
assert.equal(store.size(),1);assert.equal(store.unreadCount(),0);
assert.ok(service.same({...delivered.items[0]}));assert.ok(!service.same({...delivered.items[0],title:'old'}));
service.setPaused(true);assert.equal((await call('refreshOfficialMessages')).state,'failed');
service.setPaused(false);
const original=store.list();await store.clear();service.cleared(original);
await service.refresh(true);assert.equal(store.size(),0);
delivered={...oldFeed,items:[],sequence:4};await service.refresh(true);
delivered={...oldFeed,sequence:5};await service.refresh(true);assert.equal(store.size(),0);
network=false;const offline=await call('refreshOfficialMessages');assert.equal(offline.state,'failed');
verifySkillCases('refreshOfficialMessages',refreshed,offline,'L107');
network=true;serverPolicy={...serverPolicy,sequence:40,items:[{...p,start:clock-1,end:clock+DAY_MS,level:'required'}]};
await service.refresh(true);assert.throws(()=>child.assertStart(ctx));
// 撤回与普通消息读取相互独立，列表存储故障不影响解除游戏限制。
const normalInit=store.init.bind(store);
store.init=async()=>{throw Error('synthetic inbox fault');};
serverPolicy={...serverPolicy,sequence:41,items:[]};await assert.rejects(service.refresh(true),/inbox fault/);
await new Promise(resolve=>setImmediate(resolve));child.assertStart(ctx);store.init=normalInit;
await service.refresh(true);child.assertStart(ctx);
serverPolicy={...serverPolicy,sequence:40,items:[p]};await service.refresh(true);child.assertStart(ctx);
// 使用首页实际调度方法和共享弹窗席位。仅替换系统时钟、等待器、窗口和 UI 控制器。
const presenter=makePureEtsLoader()('entry/src/main/ets/components/UpdatePromptPresenter.ets');
const pending=[],hooks=[],timers=new Map();let tick=Date.now(),seq=0,game=false;
const Home=loadActionComponent('entry/src/main/ets/pages/Index.ets','Index',{
  methods:['readyForNotice_','idleForNotice_','versionActionBlock_','remoteStop_','remoteLater_','remoteStep_',
    'openRemote_','releaseRemote_','closeRemote_','openUpgradeRequirement_'],
  dependencies:{'../announcements/MessageRules':rules,'../runtime/GameSessionHost':{existingGameSessionHost:()=>({isRunning:()=>game})},
    '../announcements/AnnouncementCard':{AnnouncementCard:options=>options},'../components/UpdatePromptPresenter':presenter,
    'entry/ProductBuildProfile':deps['entry/ProductBuildProfile'],update,'feature_core':{isTerminalState:s=>s==='complete'}},
  globals:{AppStorage:globalThis.AppStorage,DialogAlignment:{Center:0},Date:{now:()=>tick},
    setTimeout:(f,delay)=>{timers.set(++seq,{f,delay});return seq;},clearTimeout:k=>timers.delete(k),
    CustomDialogController:class{constructor(options){this.options=options;}open(){hooks.push(this.options);}close(){this.options.onDidDisappear?.();}}}
});
kv.set('amclHostPageVisible',true);
const home=Object.assign(new Home(),{startupAlive_:true,startupFinished_:true,startupRouteVisible_:true,launcherWorkForeground_:true,
  launcherWorkVisible_:true,launcherInitializationComplete_:true,announcements_:service,remoteTimer_:-1,remoteOwner_:'official',
  remoteDialog_:null,remoteDisplayed_:null,remoteDecision_:null,remoteBanner_:null,remoteRefreshAt_:tick+60000,
  updateDialogCtrl_:null,currentTab:0,theme:{},registry:{listAll:()=>pending},gameLaunchedThisSession:false});
const invite={...oldFeed.items[0],id:crypto.randomUUID(),style:'dialog',delay:3,limit:3,intervalHours:24};
delivered={...oldFeed,items:[invite],sequence:6,pushReady:true};await service.refresh(true);
const history=()=>JSON.parse(files.get('/private/amcl-message-usage.json')).receipts.find(r=>r.id===invite.id);
assert.equal(history().shown,0);
for(const busy of ['showPrivacy','showAccountListSheet','showMcErrorSheet','recoveringSessions_','showPreLaunchSheet','showMessages_','showTasksSheet','toastVisible','versionScanPending_']){
 home[busy]=true;home.remoteStep_();assert.equal(hooks.length,0,busy);home[busy]=false;
}
pending.push({state:'running'});home.remoteStep_();assert.equal(home.remoteEligibleAt_,0);pending.length=0;
home.remoteStep_();assert.equal(home.remoteEligibleAt_,tick+3000);
tick+=2000;home.remoteStep_();assert.equal(hooks.length,0);
home.showAccountListSheet=true;home.remoteStep_();home.showAccountListSheet=false;
tick+=2000;home.remoteStep_();assert.equal(hooks.length,0,'授权返回后重新等待空闲');
tick+=3001;presenter.UpdatePromptPresenter.claim('updater');home.remoteStep_();assert.equal(hooks.length,0);
presenter.UpdatePromptPresenter.release('updater');home.remoteStep_();assert.equal(hooks.length,1);assert.equal(history().shown,0);
home.remoteStop_();hooks[0].onDidAppear();assert.equal(history().shown,0,'已离页的迟到出现回调不记账');
service.setPaused(false);home.remoteStep_();tick+=3000;home.remoteStep_();assert.equal(hooks.length,2);
hooks[1].onDidAppear();hooks[1].onDidAppear();assert.equal(history().shown,1,'同一实际出现只扣一次');
home.closeRemote_();home.remoteStep_();assert.equal(hooks.length,2);
game=true;home.remoteStep_();assert.equal(timers.size,0);assert.ok(!presenter.UpdatePromptPresenter.owns('official'));
game=false;service.setPaused(false);
const changed={...service.options(),system:true};await service.configure(changed);assert.equal(subscriptions,1);
await service.configure({...changed,inboxOnly:true});assert.equal(service.options().system,false);assert.equal(subscriptions,2);
assert.equal(service.options().statistics,false);assert.equal(service.options().inboxOnly,true);
const realCheck=update.UpdateChecker.checkForUpdate;
const blocking={...p,start:clock-1,end:clock+DAY_MS,level:'required'};
serverPolicy={...serverPolicy,sequence:42,items:[blocking]};await service.refresh(true);assert.throws(()=>child.assertStart(ctx));
update.UpdateChecker.checkForUpdate=async()=>({ok:false,hasUpdate:false});
serverPolicy={...serverPolicy,sequence:43,items:[{...blocking,level:'important'}]};await service.refresh(true);child.assertStart(ctx);
update.UpdateChecker.checkForUpdate=realCheck;
const boot=()=>{
  const reloaded=makePureEtsLoader(deps)(base+'MessageLifecycle.ets');
  const {UpgradePolicy}=makePureEtsLoader({...modules,'./MessageLifecycle':reloaded})(base+'UpgradePolicy.ets');
  const owner=new UpgradePolicy(); owner.initialize(ctx); return {owner,check:reloaded.MessageLifecycle};
};
// 复核两进程读回与规则发布后换目标的交错。
const auditResult=[];
const verifiedUpdate=update.UpdateChecker.checkForUpdate;
for (const scenario of ['same-process-change','restart-change','restart-withdraw','restart-important','restart-different-id','restart-change-network-ok']){
  files.delete('/private/amcl-message-policy.json');files.delete('/private/amcl-update-restriction.json');
  const before=boot();
  update.UpdateChecker.checkForUpdate=verifiedUpdate;
  serverPolicy={...serverPolicy,sequence:50,items:[blocking]};
  await before.owner.refresh(ctx,a,'local-only',true,()=>true);
  assert.ok(before.check.limit(ctx)); assert.ok(before.owner.active(Date.now()));
  const next=scenario==='same-process-change'?before:boot();
  const fresh={...blocking,publication:'c'.repeat(64),sha:'d'.repeat(64),targetCode:102,targetName:'1.0.10',minimum:'1.0.10'};
  if(scenario==='restart-different-id')fresh.id='119ff527-6c50-4021-aeee-c5a056065e1f';
  if(scenario==='restart-important')fresh.level='important';
  serverPolicy={...serverPolicy,sequence:51,items:scenario==='restart-withdraw'?[]:[fresh]};
  update.UpdateChecker.checkForUpdate=scenario==='restart-change-network-ok'?verifiedUpdate:async()=>({ok:false,hasUpdate:false});
  await next.owner.refresh(ctx,a,'local-only',true,()=>true);
  auditResult.push({scenario,acceptedSequence:JSON.parse(files.get('/private/amcl-message-policy.json')).sequence,
    blocked:!!next.check.limit(ctx),hasCurrentPrompt:!!next.owner.active(Date.now()),childBlocked:!!boot().check.limit(ctx)});
}
update.UpdateChecker.checkForUpdate=verifiedUpdate;
assert.ok(auditResult.every(row=>row.acceptedSequence===51&&!row.blocked&&!row.childBlocked&&!row.hasCurrentPrompt));
// 重启时尚未到期的旧限制也不能在换目标后重新生效。
files.clear();
const firstPolicy=boot();
const delayed={...blocking,level:'deadline',deadline:clock+600000};
serverPolicy={...serverPolicy,sequence:60,items:[delayed]};
await firstPolicy.owner.refresh(ctx,a,'local-only',true,()=>true);
assert.ok(firstPolicy.check.limit(ctx,true));assert.equal(firstPolicy.check.limit(ctx),null);
update.UpdateChecker.checkForUpdate=async()=>({ok:false,hasUpdate:false});
serverPolicy={...serverPolicy,sequence:61,items:[{...delayed,targetName:'1.0.10',targetCode:102,publication:'c'.repeat(64)}]};
await boot().owner.refresh(ctx,a,'local-only',true,()=>true);
assert.equal(boot().check.limit(ctx,true),null);
update.UpdateChecker.checkForUpdate=verifiedUpdate;

const recoveries=[];
const realWrite=commons.AtomicFileWriter.write,realSubscribe=transport.subscribe;
for(const fault of ['none','before-submit','after-submit']){
  files.clear();await store.clear();inbox='';let sequence=0,backend=false;const traffic=[];
  delivered={...feed,items:[],pushReady:true,sequence:94};serverPolicy={...serverPolicy,sequence:97,items:[]};
  const a1=new prod.AnnouncementService();a1.initialize(ctx);await a1.refresh(true);
  transport.subscribe=async(_ctx,_key,enabled)=>{traffic.push(enabled);backend=enabled;};
  commons.AtomicFileWriter.write=(path,t)=>{
    if(path.endsWith('amcl-message-subscription.json')){
      sequence++;
      if(sequence===(fault==='after-submit'?2:fault==='before-submit'?1:-1))throw Error('interrupted file write');
    }
    return realWrite(path,t);
  };
  let result='confirmed';
  try{await a1.configure({...a1.options(),system:true});}catch{result='failed';}
  commons.AtomicFileWriter.write=realWrite;
  const p1={display:a1.options().system,backend};
  const a2=new prod.AnnouncementService();a2.initialize(ctx);await a2.refresh(true);
  await new Promise(done=>setImmediate(done));
  const p2={display:a2.options().system,backend};
  const a3=new prod.AnnouncementService();a3.initialize(ctx);await a3.refresh(true);
  await new Promise(done=>setImmediate(done));
  recoveries.push({fault,result,beforeRestart:p1,afterRestart:p2,secondRestart:{display:a3.options().system,backend},traffic});
}
transport.subscribe=realSubscribe;
for (const row of recoveries) {
  const subscribed=row.fault!=='before-submit';
  assert.equal(row.result,subscribed?'confirmed':'failed');
  for(const state of [row.beforeRestart,row.afterRestart,row.secondRestart])
    assert.deepEqual(state,{display:subscribed,backend:subscribed},row.fault);
}
// 已保存退订后网络故障，重启只重试退订，不再次请求开通。
const quitting=new prod.AnnouncementService();quitting.initialize(ctx);
const enabledHistory=[];
transport.subscribe=async(_ctx,_key,enabled)=>{enabledHistory.push(enabled);throw Error('offline');};
await assert.rejects(quitting.configure({...quitting.options(),system:false}));
assert.equal(quitting.options().system,false);
transport.subscribe=async(_ctx,_key,enabled)=>{enabledHistory.push(enabled);};
const afterQuit=new prod.AnnouncementService();afterQuit.initialize(ctx);await afterQuit.refresh(true);
await new Promise(done=>setImmediate(done));
assert.equal(afterQuit.options().system,false);assert.deepEqual(enabledHistory,[false,false]);
transport.subscribe=realSubscribe;

// 提醒记录不可用时，让真实首页、策略服务和跨进程限制共同检验降级路径。
{
  const {downloadFeed}=transport;
  const usage=ctx.filesDir+'/amcl-message-usage.json';
  const {readTextSync}=io;
  const {write}=commons.AtomicFileWriter;
  kv.set('appInForeground',true);
  const Home=loadActionComponent('entry/src/main/ets/pages/Index.ets','Index',{methods:['remoteWake_','consumeLoginNotice_'],dependencies:{account:{getAccountManager:()=>({isReady:()=>false})}},globals:{AppStorage:globalThis.AppStorage}});
  for (const scenario of ['parse','read','create','store','paused','background','partial','withdrawn']) {
    files.clear();
    if(scenario!=='create')files.set(usage,'{');
    profile.storeChannel=scenario==='store';
    kv.set('appInForeground',scenario!=='background');
    let checks=0,content=0,scheduled=0;
    io.readTextSync=file=>{if(file===usage&&scenario==='read')throw Error('busy');return readTextSync(file);};
    commons.AtomicFileWriter.write=(file,text)=>{if(file===usage)throw Error('do not overwrite missing or corrupt history');return write(file,text);};
    const policy={...serverPolicy,issued:Date.now(),expires:Date.now()+600000,sequence:85,
      items:scenario==='withdrawn'?[]:[{...blocking,start:Date.now()-1,end:Date.now()+600000,rollout:scenario==='partial'?99:100}]};
    transport.downloadFeed=async isPolicy=>{
      if(isPolicy)checks++;else content++;
      return {body:JSON.stringify(policy),etag:'',unchanged:false};
    };
    const owner=new prod.AnnouncementService();
    const home=Object.assign(new Home(),{announcements_:owner,context:ctx,readyForNotice_:()=>true,remoteLater_:()=>scheduled++});
    if(scenario==='paused')owner.enter(ctx,true);
    else {home.remoteWake_();assert.equal(scheduled,1);}
    await new Promise(done=>setImmediate(done));
    const online=!['store','paused','background'].includes(scenario);
    assert.equal(checks,Number(online),scenario);assert.equal(content,0);
    assert.equal(!!owner.upgrade.active(Date.now()),online && !['partial','withdrawn'].includes(scenario),scenario);
    assert.equal(owner.allows(),false);
    await assert.rejects(owner.refresh(true));
    assert.equal(checks,Number(online),'重试仍受频率和前台限制');
    assert.equal(files.get(usage),scenario==='create'?undefined:'{');
  }
  profile.storeChannel=false;kv.set('appInForeground',true);
  transport.downloadFeed=downloadFeed;io.readTextSync=readTextSync;commons.AtomicFileWriter.write=write;
}
// 实际服务经历本地首开、后台调整天数、重启、稍后、主动重登和登录成功。无账号状态上报。
{
  files.clear();await store.clear();inbox='';network=true;
  const current=Date.now(), event=transport.eventReport, events=[];
  transport.eventReport=async(...args)=>events.push(args);
  const usage=ctx.filesDir+'/amcl-message-usage.json';
  const login=new prod.AnnouncementService();
  delivered={...feed,items:[],sequence:330};life.left(current-2*3600000);
  login.syncLoginReminder('microsoft');assert.equal(login.enter(ctx,false),true);
  await login.refresh(true);
  const first=JSON.parse(files.get(usage)).loginFirstAt;
  assert.ok(first>=current&&first<=Date.now());assert.equal(store.size(),1);
  assert.equal(login.next().value,'7');
  const sent={...special,start:current-3000,value:'11'};
  delivered={...delivered,sequence:331,loginReminders:[sent]};await login.refresh(true);
  assert.equal(store.size(),1);const live=login.next();
  assert.equal(live.value,'11');assert.equal(live.id,rules.LOGIN_REMINDER_ID);
  assert.equal(JSON.parse(files.get(usage)).loginFirstAt,first);
  await login.configure({...login.options(),statistics:true});
  assert.equal(login.visible(live),true);await login.act(live,'later');login.readDetail(live);
  const restart=new prod.AnnouncementService();life.left(Date.now()-2*3600000);
  restart.syncLoginReminder('microsoft');restart.enter(ctx,false);await restart.refresh(true);
  assert.equal(restart.next(),null);assert.equal(store.size(),1);assert.ok(restart.same(live));
  assert.equal(JSON.parse(files.get(usage)).loginFirstAt,first);
  delivered={...delivered,sequence:332,loginReminders:[]};await restart.refresh(true);
  assert.equal(store.size(),0);assert.equal(restart.same(live),false);
  delivered={...delivered,sequence:333,loginReminders:[sent]};await restart.refresh(true);
  assert.equal(store.size(),1);assert.equal(restart.next(),null);
  const Choice=loadActionComponent('entry/src/main/ets/components/MessageCenterContent.ets','MessageCenterContent',{
    methods:['detailAction_'],dependencies:{'./AppMessageStore':messages,'../announcements/AnnouncementCard':{takeAction:()=>assert.fail('登录不应执行外部跳转')}},globals:{AppStorage:globalThis.AppStorage}});
  let chosen=0;
  const detail=Object.assign(new Choice(),{panel:true,onLoginRequested:()=>chosen++,service_:()=>restart,closeDetail_:()=>{}});
  await detail.detailAction_(live,'primary');assert.equal(chosen,1);assert.ok(kv.get('amclPlayerLoginIntent')>=first);
  assert.equal(store.unreadCount(),0);assert.equal(events.length,0);
  restart.syncLoginReminder('');assert.equal(restart.find(live.id),null);await restart.refresh(true);assert.equal(store.size(),0);
  await detail.detailAction_(live,'primary');assert.equal(chosen,1);
  assert.equal(JSON.parse(files.get(usage)).loginFirstAt,first);transport.eventReport=event;
}
if(oldStorage===undefined)delete globalThis.AppStorage;else globalThis.AppStorage=oldStorage;
console.log('AMCL official messages: rules, real preference owner, lifecycle, update gate, withdrawal and cross-process reads passed');
