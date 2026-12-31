/** 执行真实通道策略、偏好及导入/恢复协调器；平台文件与账号替身均受现有沙箱夹具约束。 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { fileURLToPath } from 'node:url';
import compiler from './lib/ets-compiler.mjs';
import { fixture,record,settle,target,payload } from './lib/sideload-coordinator-fixture.mjs';
const root=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..');
function load(file,dependencies={}) {
  const exports={};const js=compiler.transpileModule(fs.readFileSync(path.join(root,file),'utf8'),{compilerOptions:{module:compiler.ModuleKind.CommonJS,target:compiler.ScriptTarget.ES2020}}).outputText;
  vm.runInNewContext(js,{exports,require:name=>{if(!(name in dependencies))throw Error('Unmocked '+name);return dependencies[name];},console,Map,Date,Number,RegExp,JSON,Promise});return exports;
}
const {AppUpdatePolicy:policy}=load('update/src/main/ets/AppUpdatePolicy.ets');
assert.equal(policy.accepts('v2.0.0',undefined,undefined,'stable'),true);
assert.equal(policy.accepts('v2.0.0-beta.1',undefined,undefined,'stable'),false);
assert.equal(policy.accepts('v2.0.0-beta.1','preview',true,'preview'),true);
assert.equal(policy.accepts('v2.0.0-beta.1','stable',false,'stable'),false);
assert.equal(policy.accepts('v2.0.0',undefined,false,'preview'),false);
assert.equal(policy.accepts('v2.0.0','preview',false,'preview'),true);
assert(policy.urls('desktop','preview').every(url=>url.includes('/desktop/preview.json')));
// 用户指定的新命名按数字排序；旧历史可读，歧义/非法编号不进入同 code 安装。
assert.equal(policy.accepts('v1.0.6-pre1','preview',true,'preview'),true);
assert.equal(policy.accepts('v1.0.6-pre1','stable',false,'stable'),false);
assert(policy.compare('1.0.6-pre10','1.0.6-pre2')>0);
assert(policy.compare('1.0.6','1.0.6-pre10')>0);
for(const name of ['1.0.6-pre0','1.0.6-pre01','1.0.6-pre-1','1.0.6-pre9007199254740992'])assert.equal(policy.validVersion(name),false);
for(const [from,to,channel,allowed] of [
 ['1.0.5','1.0.6-pre1','preview',true],['1.0.6-pre1','1.0.6-pre2','preview',true],
 ['1.0.6-pre2','1.0.6-pre1','preview',false],['1.0.6-pre2','1.0.5','stable',true],
 ['1.0.6-pre2','1.0.5','preview',false],['1.0.5','1.0.6','stable',false],
 ['1.0.6-pre1','1.0.6-pre1','preview',false]])assert.equal(policy.canInstall(100,from,100,to,channel),allowed);
assert.equal(policy.canInstall(101,'1.0.6-pre1',100,'1.0.5','stable'),false);

// 使用真实PreferenceManager方法，只替代平台Preferences对象。
const values=new Map(),store={getSync:(key,fallback)=>values.has(key)?values.get(key):fallback,putSync:(key,value)=>values.set(key,value),flush:()=>Promise.resolve()};
// 每个签名渠道都使用独立的真实进程策略，共享同一个持久偏好替身，模拟签名迁移的边界。
function loadPreferences(distributionType) {
 const {DistributionChannel,DistributionPolicy}=load('commons/src/main/ets/common/DistributionPolicy.ets');
 DistributionPolicy.configure(DistributionChannel.Sideload,distributionType);
 return load('feature_system/src/main/ets/PreferenceManager.ets',{commons:{DistributionPolicy,ProcessPreferences:{open:()=>store,isGameProcess:()=>false}},'@kit.PerformanceAnalysisKit':{hilog:{warn(){}}}});
}
const {PreferenceManager}=loadPreferences('none');
const preferences=new PreferenceManager({preferencesDir:'/fixture'});
assert.equal(preferences.appUpdateChannel,'stable');preferences.jdkChannel='preview';assert.equal(preferences.appUpdateChannel,'stable');
preferences.rememberAppUpdate('sideload','stable',10,'v10:a');preferences.deferAppUpdate('sideload','stable','v10:a');
assert(preferences.appUpdateDeferredAt('sideload','stable')>0);
assert.equal(preferences.appUpdateLatestSeen('sideload','preview'),0);assert.equal(preferences.appUpdateLatestSeen('desktop','stable'),0);
preferences.rememberAppUpdate('desktop','stable',15,'v15:desktop-hap');
preferences.deferAppUpdate('desktop','stable','v15:desktop-hap');
const directPrefs=new (loadPreferences('developer_id').PreferenceManager)({preferencesDir:'/fixture'});
assert.equal(directPrefs.appUpdateLatestSeen('desktop','stable'),0);
assert.equal(directPrefs.appUpdateDeferredAt('desktop','stable'),0);
directPrefs.rememberAppUpdate('desktop','stable',21,'v21:desktop-app');
assert.equal(preferences.appUpdateLatestSeen('desktop','stable'),15);
assert.equal(directPrefs.appUpdateLatestSeen('desktop','stable'),21);
preferences.rememberAppUpdate('sideload','stable',11,'v11:b');assert.equal(preferences.appUpdateDeferredAt('sideload','stable'),0);
preferences.deferAppUpdate('sideload','stable','v10:a');assert.equal(preferences.appUpdateDeferredAt('sideload','stable'),0);
await preferences.selectAppUpdateChannel('preview');preferences.rememberAppUpdate('sideload','preview',20,'beta');await preferences.selectAppUpdateChannel('stable');
assert.equal(preferences.appUpdateLatestSeen('sideload','stable'),11);assert.equal(preferences.appUpdateLatestSeen('sideload','preview'),20);
console.log('PASS App channels: legacy stable, explicit preview, stable convergence, product/cache/deferred identity isolation');

// 使用真实选择与丢弃入口。冷恢复只回收可证明归属的孤儿，原选择器文件始终只读。
{
  const f = await fixture();
  const root = '/sandbox/sideload-update/imports';
  const picked = '/sandbox/picked-original.hap';
  fs.writeFileSync(f.mapped(picked),'unsigned candidate fixture');
  const ready = await f.coordinator.preparePickedPackage(picked,'stable');
  const live = root+'/'+ready.token;
  const proof = JSON.parse(f.kitfs.readTextSync(live+'/import-owner.json'));
  assert.equal(proof.pid,101); assert.equal(proof.token,ready.token); assert.equal(proof.sha256,target.sha256);
  const dirs = new Map();
  for (const [index, kind] of ['partial','complete','alive','unknown','extra','unowned','foreign','linked'].entries()) {
    const token = String(index+1).repeat(32), dir = root+'/'+token;
    dirs.set(kind,dir); f.kitfs.mkdirSync(dir);
    const marker = { ...proof, token, pid:kind==='alive'?102:kind==='unknown'?103:95 };
    if (kind==='partial') marker.sha256='';
    if (kind==='foreign') marker.token='f'.repeat(32);
    if (kind!=='unowned') fs.writeFileSync(f.mapped(dir+'/import-owner.json'),JSON.stringify(marker));
    fs.writeFileSync(f.mapped(dir+'/candidate.hap'),'partial candidate');
    if (kind==='extra') fs.writeFileSync(f.mapped(dir+'/unknown.bin'),'not ours');
  }
  const lstat = f.kitfs.lstatSync;
  f.kitfs.lstatSync = file => file===dirs.get('linked') ? { isDirectory:()=>true,isSymbolicLink:()=>true } : lstat(file);
  f.coordinator.cleanupOrphanImports_();
  for (const [kind,dir] of dirs) assert.equal(f.kitfs.accessSync(dir+'/candidate.hap'),
    !['partial','complete'].includes(kind),kind);
  assert(f.kitfs.accessSync(live+'/candidate.hap'));
  f.coordinator.discardPreparedPackage('f'.repeat(32)); assert(f.kitfs.accessSync(live));
  f.coordinator.discardPreparedPackage(ready.token); assert(!f.kitfs.accessSync(live));
  assert.equal(f.kitfs.readTextSync(picked),'unsigned candidate fixture');
}
{
  const journal = record('failed');
  const f = await fixture({journal});
  const token = '8'.repeat(32), dir = '/sandbox/sideload-update/imports/'+token;
  f.kitfs.mkdirSync(dir,true);
  fs.writeFileSync(f.mapped(dir+'/import-owner.json'),JSON.stringify({schema:1,token,pid:95,sha256:journal.asset.sha256}));
  fs.writeFileSync(f.mapped(dir+'/candidate.hap'),'pending');
  f.coordinator.cleanupOrphanImports_();
  assert(f.kitfs.accessSync(dir+'/candidate.hap'),'仍有可恢复同目标事务时保留导入副本');
}
console.log('PASS manual import ownership, interrupted copy, live and unknown PID, active transaction, rejection and discard');
for(const tamper of [false,true]) {
  const f=await fixture();const picked='/sandbox/picked.hap';fs.writeFileSync(f.mapped(picked),'unsigned candidate fixture');
  const prepared=await f.coordinator.preparePickedPackage(picked,'stable');
  assert.equal(f.counters.download,0);assert.equal(f.counters.sign,0);assert.equal(f.counters.dispatch,0);
  if(tamper)fs.writeFileSync(f.mapped('/sandbox/sideload-update/imports/'+prepared.token+'/candidate.hap'),'bad candidate');
  const {SideloadUpdateViewModel:ViewModel}=f.load('entry/src/main/ets/sideload/SideloadUpdateViewModel.ets');
  const ui=new ViewModel();ui.initialize(f.context,{manifest:prepared.manifest,importToken:prepared.token,autoStart:true});
  f.coordinator.setAbilityForeground(true);ui.onForeground();ui.onShown();await settle();
  assert.equal(f.counters.download,0);
  assert.equal(f.counters.dispatch,tamper?0:1);assert.equal(f.counters.sign,tamper?0:1);
  if(tamper)assert.equal(ui.phase,'failed');ui.dispose();f.coordinator.setAbilityForeground(false);
}
{
  const f=await fixture();fs.writeFileSync(f.mapped('/sandbox/wrong.hap'),'different unsigned bytes');
  await assert.rejects(f.coordinator.preparePickedPackage('/sandbox/wrong.hap','stable'),/摘要/);
  assert.equal(f.counters.sign,0);assert.equal(f.counters.dispatch,0);
}
console.log('PASS manual import: same installation owner without download; bad bytes and post-check corruption never sign/install');
{
  const f=await fixture({journal:record('installing')});f.coordinator.setAbilityForeground(true);
  await new Promise(resolve=>setTimeout(resolve,1150));
  assert(f.counters.observe>0);assert.equal(f.counters.revoke,0);assert.equal(f.counters.dispatch,0);
  f.coordinator.setAbilityForeground(false);const count=f.counters.observe;
  await new Promise(resolve=>setTimeout(resolve,30));assert.equal(f.counters.observe,count);
}
console.log('PASS automatic recovery: pending results are observed without revoke or repeat install; background stops scheduling');

/** 同 code 的真实协调器回归：下载、签名和派发次数不变；旧进程即使载荷/nonce匹配也不能成功。 */
for(const [before,next,channel] of [['1.0.5','1.0.6-pre1','preview'],['1.0.6-pre1','1.0.6-pre2','preview'],['1.0.6-pre2','1.0.5','stable']]) {
 const tag='v'+next,name='amcl-'+tag+'-sideload-unsigned.hap';
 const asset={...target,tag,versionName:next,versionCode:100,name,url:'https://github.com/LZZLHY/amcl/releases/download/'+tag+'/'+name,
  websiteUrl:'https://amcl.lovedhy.cn/api/packages/files/'+target.sha256+'/'+name,mirrors:[{provider:'miawa',projectId:'amcl',ready:true,filePath:'amcl/'+tag+'/'+name}]};
 const candidate={...asset,updateChannel:channel,prerelease:next.includes('-'),delivery:{schema:1,ready:true,assets:[asset]}};
 const f=await fixture({candidate});f.environment.version=100;f.environment.versionName=before;
 const {UpdateChecker}=f.load('update/src/main/ets/UpdateChecker.ets');
 const checked=await UpdateChecker.checkForUpdate(['https://fixture.invalid/manifest'],'sideload',channel);
 assert.equal(checked.hasUpdate,true);assert.equal(UpdateChecker.hasCachedUpdate(100,100,before,next,channel),channel==='preview','手动返回正式版不应产生自动更新红点');
 const ui=f.render();await settle();assert.equal(f.counters.dispatch,1);assert.equal(f.counters.sign,1);assert.equal(f.counters.download,1);
 const task=f.coordinator.state();assert.equal(task.sameVersionTest,false);assert.equal(task.beforeVersionName,before);
 f.environment.payload=payload;
 f.setObservation({kind:'bms-success',safeToRelease:true,bmSubmitted:true,code:0,message:'trusted fixture terminal',installId:task.installId,nonce:task.restartNonce});
 f.coordinator.recover(task.installId,task.restartNonce);await settle();
 assert.notEqual(f.coordinator.state().installedIdentityVerified,true);assert.equal(f.kitfs.accessSync('/sandbox/sideload-update/install-fence.json'),true);
 f.environment.versionName=next;f.coordinator.recover();await settle();
 assert.equal(f.coordinator.state().phase,'verified');assert.equal(f.kitfs.accessSync('/sandbox/sideload-update/install-fence.json'),false);
 assert.equal(f.counters.dispatch,1);assert.equal(UpdateChecker.hasCachedUpdate(100,100,next,next,channel),false);ui.dispose();
}
console.log('PASS equal code: stable→pre1→pre2 and preview→stable use production admission; old versionName never confirms installation');
// 使用真实协调器验证同码测试前进、同号转正式和关闭测试后的返回，不能仅凭数字名相同就确认接收。
for(const [from,fromKind,code,next,kind,targetCode,channel] of [
 ['1.0.10','stable',1001400,'1.0.11.60','preview',1001400,'preview'],
 ['1.0.11.60','preview',1001400,'1.0.11.60','stable',1001460,'preview'],
 ['1.0.12.35','preview',1001460,'1.0.11.60','stable',1001460,'stable']]){
 const tag='v'+next+(kind==='preview'?'-beta':''),name='amcl-'+tag+'-sideload-unsigned.hap';
 const audit={versionCode:targetCode,versionName:next,releaseKind:kind,product:'sideload'};
 const asset={...target,...audit,tag,name,audit,mirrors:[],url:'https://github.com/LZZLHY/amcl/releases/download/'+tag+'/'+name,
   websiteUrl:'https://amcl.lovedhy.cn/api/packages/files/'+target.sha256+'/'+name};
 const candidate={...asset,serial:1001460,baseSerial:1001400,updateChannel:channel,prerelease:kind==='preview',
    delivery:{schema:1,protocol:2,ready:true,assets:[asset]}};
 const f=await fixture({candidate,initialEnvironment:{versionName:from,version:code,releaseKind:fromKind}});
 const {UpdateChecker}=f.load('update/src/main/ets/UpdateChecker.ets');
 assert.equal((await UpdateChecker.checkForUpdate(['https://fixture.invalid/manifest'],'sideload',channel)).hasUpdate,true);
 const ui=f.render();await settle();
 assert.equal(f.counters.dispatch,1);assert.equal(f.counters.sign,1);assert.equal(f.counters.download,1);
 const task=f.coordinator.state();assert.equal(task.beforeReleaseKind,fromKind);assert.equal(task.asset.releaseKind,kind);
 Object.assign(f.environment,{version:targetCode,versionName:next,payload,releaseKind:kind==='stable'?'preview':'stable'});
 f.setObservation({kind:'bms-success',safeToRelease:true,bmSubmitted:true,code:0,message:'trusted fixture terminal',installId:task.installId,nonce:task.restartNonce});
 f.coordinator.recover(task.installId,task.restartNonce);await settle();
 assert.notEqual(f.coordinator.state().installedIdentityVerified,true,'同号但错误阶段的进程不可确认');
 f.environment.releaseKind=kind;f.coordinator.recover();await settle();
 assert.equal(f.coordinator.state().phase,'verified');assert.equal(f.counters.dispatch,1);ui.dispose();
}
console.log('PASS four-part production coordinator: preview, same-name promotion, safe stable return, wrong stage cannot confirm');
// 同一正式入口长期运行开发者人工发行回归，避免仅手动执行一次后失去构建接线。
await import('./test-app-update-release-kinds.mjs');
