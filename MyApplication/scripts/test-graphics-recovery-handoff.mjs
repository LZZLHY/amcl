/**
 * 父子真实运行所有者。只替换图形、时钟、文件操作与进程边界，保留真实读取、策略和退出次序。
 * 覆盖无前端、迟到、重复、错误关联和正常重试，关闭观测时不得丢失故障。
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import compiler from './lib/ets-compiler.mjs';
import {createHash} from 'node:crypto';
import {makePureEtsLoader} from './lib/load-pure-ets.mjs';

/** 按方法边界抽取原文，任何方法改名或边界缺失均显式失败，避免执行手抄的控制流。 */
function methods(file, names, dependencies) {
  const source = fs.readFileSync(new URL('../' + file, import.meta.url), 'utf8').replaceAll('\r\n', '\n');
  const bodies = names.map(name => {
    const match = new RegExp('  private (?:async )?' + name + '\\(').exec(source); assert.ok(match, name);
    const end = source.indexOf('\n  }', match.index); assert.ok(end > match.index);
    return source.slice(match.index, end + 4);
  });
  const js = compiler.transpileModule('class Probe {\n' + bodies.join('\n') + '\n}\nmodule.exports=Probe;',
    { compilerOptions: { target: compiler.ScriptTarget.ES2020 } }).outputText;
  const module = { exports: {} };
  new Function('module', ...Object.keys(dependencies), js)(module, ...Object.values(dependencies));
  return module.exports;
}
// 继续用页面真实的玩家、实例、内存、槽位和配置快照核验，不能只测试预先给出的真假值。
function stampWindow(){
 const player={id:'player-a',uuid:'anonymous-account'};
 const Probe=methods('entry/src/main/ets/pages/Index.ets',['graphicsLaunchStamp_','assertGraphicsRetry_','launchScopeKey_'],{
  getAccountManager:()=>({getSelectedId:()=>player.id,getSelectedForLaunch:()=>player}),
  resolveInstanceGameDir:(_root,_version,isolated)=>isolated?'/mc/world':'/mc',
  GraphicsRecoveryStore:{preferenceHash:text=>createHash('sha256').update(text).digest('hex')},
  ProductInputProfile:{selection:()=>({isolatedGameProcess:p.isolated})}
 });
 const p=new Probe();
 Object.assign(p,{mcRoot:()=>'/mc',mcVersion:'26.2',graphicsPreferenceStamp_:()=>p.settings,selectedJdkVersion:'auto',settings:'auto',
  isolated:true,versionIsolation:true,jdk:'25',slot:'25:1',xmx:2048,getJdkManager_:()=>({installedSlotIdentity:()=>p.slot}),
  getLaunchCoordinator_:()=>({resolveJdk:()=>p.jdk}),getPrefManager_:()=>({resolveLaunch:()=>({xmx:p.xmx,jdkVersion:''})}),
  preLaunchGameDir:'/mc/world',preLaunchJdkVersion:'25',preLaunchXmx:2048
 });
 return {p,player};
}

const runtime='entry/src/main/ets/runtime/';
const registry=makePureEtsLoader()('launch/src/main/ets/GraphicsProfileRegistry.ets');
const ticket={id:'01234567-89ab-cdef-0123-456789abcdef',parentPid:21,childPid:22,activityId:100,rootActivityId:100,
  createdAt:1000,attempt:0,version:'26.2',mcDir:'/mc',gameDir:'/mc/world',jdk:'25',xmx:2048,
  preferenceStamp:'launch-123',retryProfile:''};
const initial={id:ticket.id,parentPid:21,childPid:22,activityId:100,createdAt:1200,automatic:true,
  profile:'nativegl',nextProfile:'mobileglues',stage:'render',code:'initial-window-create-failed',presentCount:0};
const turn=async()=>{for(let n=0;n<14;n++)await Promise.resolve()};
const original=Date.now,originalTimer=globalThis.setTimeout;
let cases=0;
try {
 for(const what of ['account','isolation','jdk','slot','memory','jvm','explicit','process']){
   const {p,player}=stampWindow();
   const retry={launchStamp:p.graphicsLaunchStamp_('/mc/world','25',2048)};
   assert.match(retry.launchStamp,/^[0-9a-f]{64}$/);assert.doesNotThrow(()=>p.assertGraphicsRetry_(retry));
   if(what==='account')player.uuid='new';
   if(what==='isolation')p.versionIsolation=false;
   if(what==='jdk')p.jdk='17';
   if(what==='slot')p.slot='25:2';
   if(what==='memory')p.xmx=4096;
   if(what==='jvm'||what==='explicit')p.settings=what;
   if(what==='process')p.isolated=false;
   assert.throws(()=>p.assertGraphicsRetry_(retry),/手动重新启动/);cases++;
 }
 for(const mode of ['normal','delayed','alive','busy','unknown','new-id','user-cancel','other-account','different-jdk',
   'different-memory','different-version','different-slot','wrong-admission','changed-ticket','changed-failure','conflicting-success',
   'pending-denied','no-claim','old-frontend','history-only','late-success','late-progress','bad-child','old-auxiliary']){
  let now=1500,waits=0,dispatches=0,claims=0,learned=0,live=true,changed=false,admitted=true;
  let failure={...initial},currentTicket={...ticket},outcome;
  if(mode==='old-auxiliary')failure.code='window-create-failed';
  if(mode==='bad-child')failure.childPid=21;
  if(mode==='conflicting-success'||mode==='history-only')outcome={...initial,presentCount:417,status:'presented',stage:'',code:''};
  if(mode==='history-only')failure=undefined;
  Date.now=()=>now;
  const imports={
   launch:registry,commons:{AppLogger:{warn(){}},LOG_DOMAIN_LAUNCH:1},'@kit.AbilityKit':{},
   './GameRunAdmission':{GameRunAdmission:{isAllowed:()=>mode!=='pending-denied',assertToken:(_,token)=>{
     if(!admitted||token!=='original')throw Error('admission changed');
   }}},
   './GraphicsRecoveryStore':{GraphicsRecoveryStore:{ticket:()=>({...currentTicket}),failure:()=>failure?{...failure}:undefined,
    claim:()=>{if(mode==='no-claim'||claims)return false;claims++;return true}}},
   './GraphicsHistoryStore':{GraphicsHistoryStore:{outcome:()=>outcome?{...outcome}:undefined,learn:()=>{learned++;return true}}},
   'libentry.so':{default:{desktopProcessId:()=>21,desktopGameProcessState:()=>mode==='unknown'?-1:mode==='busy'?1:0,
      desktopProcessAlive:()=>mode==='alive'||(mode!=='normal'&&waits<2)?1:0}}
  };
  const {GraphicsRecoveryOwner}=makePureEtsLoader(imports)(runtime+'GraphicsRecoveryOwner.ets');
  const owner=new GraphicsRecoveryOwner(),context={filesDir:'/mock'};
  owner.replace(ticket.id,'original');
  globalThis.setTimeout=fn=>{
   ++waits;now+=100;
   switch(mode){
    case 'new-id':owner.replace('new','replace');break;
    case 'user-cancel':owner.replace('','');break;
    case 'old-frontend':if (waits===1)live=false;break;
    case 'wrong-admission':admitted=false;break;
    case 'changed-ticket':currentTicket={...ticket,xmx:1050};break;
    case 'changed-failure':failure={...initial,childPid:23};break;
    case 'late-progress':failure={...initial,presentCount:51};break;
    case 'late-success':outcome={...initial,presentCount:417,status:'presented',stage:'',code:''};break;
    default:changed=mode.startsWith('different-')||mode==='other-account';
   }
   fn();return 0;
  };
  const view={current:()=>live,launchStamp:t=>changed?'replaced':t.preferenceStamp,rejected(){},dispatch:async(t,retry,admission)=>{
    assert.equal(t.id,ticket.id);assert.equal(admission,'original');assert.equal(retry.attempt,1);
    assert.equal(retry.rootActivityId,ticket.rootActivityId);assert.equal(retry.profile,'mobileglues');
    assert.equal(retry.launchStamp,ticket.preferenceStamp);dispatches++;
  }};
  if(mode==='wrong-admission')await assert.rejects(owner.wake(context,view), /admission/);
  else {
    await Promise.all([owner.wake(context,view),owner.wake(context,view)]);
    // 新发起的另一次请求拥有另一份授权，此处只复查原尝试。
    if(!['history-only','new-id'].includes(mode))await owner.wake(context,view);
  }
  const expected=mode==='normal'||mode==='delayed';
  assert.equal(dispatches,+expected,mode);assert.equal(claims,+expected,mode);
  if(['late-progress','late-success','conflicting-success','unknown','alive','busy'].includes(mode))assert.equal(learned,0,mode);
  if(mode==='history-only')assert.ok(learned>0);
  if(mode==='old-frontend'){live=true;await owner.wake(context,view);assert.equal(dispatches,1)}
  cases++;
 }
 globalThis.setTimeout=originalTimer;
 for(const mode of ['normal','save-failed','late-progress','already-presented','failure-had-progress','manual-stop',
   'old-pid','other-profile','same-window-auxiliary','new-sequence','new-generation','malformed','unknown-on-final',
   'history-conflict','diagnostic-only','user-selection','missing-ticket','wrong-activity','late-logger','already-stopped',
   'rejected-admission','no-final-action','maintenance-metrics','history-quiet','history-legacy','history-unqualified']){
   let now=10000,save,live=true,saves=0,exits=0,reads=0,reports=[],history=[],notes=[],logs=[],faultReads=0;
   Date.now=()=>now;
   let saved=new Promise(resolve=>{save=resolve;});
   const sample={schemaVersion:1,pid:22,profile:'nativegl',provider:'GLFW',presentCount:0,
     failureSequence:1,failureStage:initial.code,failureCode:0x3003,failurePresentCount:0,surfaceGeneration:7,samplesEnabled:false};
   const attempt={...ticket};const eligible={activityId:100,filesDir:'/mock',profile:'nativegl',automatic:true,
     isolated:true,next:'mobileglues',historyScope:'scope',ticket:attempt};
   if(mode==='old-pid')sample.pid=23;
   if(mode==='other-profile')sample.profile='changed';
   if(mode==='same-window-auxiliary')sample.failureStage='auxiliary-window-create-failed';
   if(mode==='already-presented')sample.presentCount=417;
   if(mode==='failure-had-progress')sample.failurePresentCount=400;
   if(mode==='diagnostic-only')attempt.diagnosticInjected=true;
   if(mode==='user-selection')eligible.automatic=false;
   if(mode==='missing-ticket')eligible.ticket=undefined;
   if(mode==='wrong-activity')attempt.activityId++;
   const load=makePureEtsLoader({
    launch:{...registry,saveGraphicsRuntimeFailure:async()=>{saves++;return saved}},
    commons:{AppLogger:{flush(){}},LOG_DOMAIN_LAUNCH:1,ActivityLogger:class{
      info(t,m){logs.push(m)}warn(){if(mode==='late-logger')throw Error('logger')}
    }},
    'libentry.so':{default:{desktopProcessId:()=>22,mcGetGraphicsRuntimeFailure:()=>{
      faultReads++;return mode==='malformed'||mode==='unknown-on-final'&&faultReads>1?'':JSON.stringify(sample)
    },mcGetGraphicsRuntimeState:()=>{reads++;return JSON.stringify(sample)}}},
    './GraphicsRecoveryStore':{GraphicsRecoveryStore:{report:(d,x)=>reports.push(x)}},
    './GraphicsHistoryStore':{GraphicsHistoryStore:{report:(d,x)=>history.push(x),outcome:()=>mode==='history-conflict'?{...initial,status:'presented',presentCount:417}:undefined}}
   });
   const {GameGraphicsSession}=load(runtime+'GameGraphicsSession.ets');
   const session=new GameGraphicsSession(eligible,()=>live,t=>notes.push(t),()=>{exits++;});
   if(mode==='rejected-admission'){
    assert.equal(session.transferAdmission('other','admission','native_gl_missing',false),false);
    assert.equal(session.transferAdmission('nativegl','admission','native_gl_missing',false),true);
    assert.equal(session.transferAdmission('nativegl','admission','native_gl_missing',false),false);
    assert.equal(reports.length,1);cases++;continue;
   }
   session.start();attempt.activityId=999; // 生产者不得借用原页面后来修改的对象。
   if(['maintenance-metrics','history-quiet','history-legacy','history-unqualified'].includes(mode)){
    sample.failureSequence=0;sample.failureStage='';sample.failureCode=0;sample.presentCount=421;
    if(mode==='maintenance-metrics')sample.samplesEnabled=true;
    if(mode==='history-legacy')delete sample.samplesEnabled;
    if(mode==='history-unqualified')sample.qualifiedPresentCount=2;
    session.maintain();now+=4999;session.maintain();assert.equal(reads,1);
    now+=5001;session.maintain();assert.equal(reads,2);
    if(mode==='history-unqualified')assert.equal(history.length,0);
    else assert.equal(history.length,1);
    now+=10000;session.maintain();await session.close();
    if(mode==='maintenance-metrics'){assert.equal(reads,4);assert.ok(logs.some(l=>l.startsWith('graphics_frame_stats')))}
    if(['history-quiet','history-legacy'].includes(mode)){
     assert.equal(reads,2);assert.equal(logs.filter(l=>l.startsWith('graphics_frame_stats')).length,0);
    }
    cases++;continue;
   }
   if(mode==='already-stopped')live=false;
   session.maintain();session.maintain();
   if(['other-profile','old-pid','malformed','already-stopped'].includes(mode)){
     assert.equal(saves,0,mode);assert.equal(exits,0);cases++;continue;
   }
   assert.equal(saves,1);assert.equal(notes.length,1);assert.equal(exits+reports.length,0);
   if(mode==='late-progress')sample.presentCount=51;
   if(mode==='manual-stop')session.close();
   if(mode==='new-sequence')sample.failureSequence=2;
   if(mode==='new-generation')sample.surfaceGeneration++;
   if(mode==='no-final-action')live=false;
   save(mode!=='save-failed');await turn();
   if(mode==='save-failed'){session.maintain();await turn();assert.equal(saves,2)}
   const expected=['normal','diagnostic-only','late-logger'].includes(mode);
   assert.equal(reports.length,+expected,mode);assert.equal(exits,+expected,mode);
   assert.equal(history.length,+(expected&&mode!=='diagnostic-only'),mode);
   if(expected)assert.equal(reports[0].activityId,100);
   await session.close();assert.equal(exits,+expected);
   cases++;
 }
}finally{Date.now=original;globalThis.setTimeout=originalTimer}
console.log('PASS graphics recovery ownership, delayed evidence, one-shot dispatch, terminal snapshots, quiet sampling: '+cases);

// 模拟领取与第二局实际派发之间中断。读真实票据及首页诊断方法，不能让诊断重新授权重试。
{
  const base='entry/src/main/ets/runtime/',testNow=Date.now();
  const ticket={id:'01234567-89ab-cdef-0123-456789abcdef',parentPid:21,childPid:22,activityId:100,rootActivityId:100,
   createdAt:testNow-200,attempt:0,version:'26.2',mcDir:'/mc',gameDir:'/mc/world',jdk:'25',xmx:2048,
   preferenceStamp:'launch-123',retryProfile:''};
  const failure={id:ticket.id,parentPid:21,childPid:22,activityId:100,createdAt:testNow-100,automatic:true,
   profile:'nativegl',nextProfile:'mobileglues',stage:'render',code:'initial-window-create-failed',presentCount:0};
  const folder='/simulation/graphics-recovery',files=new Map(),read=k=>{if(!files.has(k))throw new Error('absent');return files.get(k)};
  const mock={mkdirSync:()=>{},accessSync:k=>k===folder||files.has(k),
   listFileSync:k=>[...files.keys()].map(x=>x.slice(k.length+1)),statSync:k=>({size:read(k).length}),readTextSync:k=>read(k),
   renameSync:(a,b)=>{assert(!files.has(b));files.set(b,read(a));files.delete(a)}};
  const pure=makePureEtsLoader(),registry=pure('launch/src/main/ets/GraphicsProfileRegistry.ets');
  const load=makePureEtsLoader({launch:registry,'@kit.CoreFileKit':{fileIo:mock},'@kit.AbilityKit':{},'@kit.CryptoArchitectureKit':{},
   commons:{AppLogger:{warn(){}},LOG_DOMAIN_LAUNCH:1,stringToUtf8:s=>new TextEncoder().encode(s),writeEvidenceTextAtomic:(k,v)=>{files.set(k,v)}},
   './GameRunAdmission':{GameRunAdmission:{isAllowed:()=>true,assertToken:(_,token)=>assert.equal(token,'approved')}},
   'libentry.so':{default:{desktopProcessId:()=>21,desktopGameProcessState:()=>0,desktopProcessAlive:()=>0}}});
  const {GraphicsRecoveryStore}=load(base+'GraphicsRecoveryStore.ets');
  const {GraphicsHistoryStore}=load(base+'GraphicsHistoryStore.ets');
  const {GraphicsRecoveryOwner}=load(base+'GraphicsRecoveryOwner.ets');
  const Report=methods('entry/src/main/ets/pages/Index.ets',['graphicsAttempts_'],{fs:mock,GraphicsRecoveryStore,GraphicsHistoryStore});
  const report=new Report();report.context={filesDir:'/simulation'};report.mcRoot=()=>'/mc';
  const readout=()=>report.graphicsAttempts_(100).attempts[0];
  const context=report.context,dir=context.filesDir;
  GraphicsRecoveryStore.create(dir,ticket);
  const pending=readout();
  GraphicsRecoveryStore.report(dir,failure);const before=readout();
  const owner=new GraphicsRecoveryOwner();owner.replace(ticket.id,'approved');
  let started=0;
  const view={current:()=>true,launchStamp:t=>t.preferenceStamp,rejected:()=>assert.fail('unexpected denial'),dispatch:async()=>{started++;throw Error('simulation-interrupted')}};
  await assert.rejects(owner.wake(context,view),/simulation-interrupted/);
  const after=readout();
  assert.ok(files.has(folder+'/'+ticket.id+'.claimed.json'));assert(!files.has(folder+'/'+ticket.id+'.failure.json'));
  await owner.wake(context,view);
  const restarted=new GraphicsRecoveryOwner();restarted.replace(ticket.id,'approved');await restarted.wake(context,view);
  assert.equal(started,1);assert.equal(GraphicsRecoveryStore.claim(dir,ticket.id),false);
  assert.equal(before.failureCode,'initial-window-create-failed');assert.notEqual(after.outcome,'presented');
  assert.equal(pending.retryClaimed,false);
  assert.equal(before.retryClaimed,false);
  assert.equal(after.retryClaimed,true);
  assert.equal(after.outcome,'unknown');
  assert.equal(after.failureCode,before.failureCode);
  assert.equal(after.stage,'render');
  const claimedPath=folder+'/'+ticket.id+'.claimed.json';
  const liveClaim=JSON.parse(read(claimedPath));
  files.set(claimedPath,JSON.stringify({...liveClaim,activityId:101}));
  assert.equal(readout().retryClaimed,false);
  assert.equal(readout().failureCode,'');
  files.set(claimedPath,'{');
  assert.equal(readout().retryClaimed,false);
  console.log('PASS retained claim, interrupted dispatch, exactly-once and unrelated claim isolation');
}
