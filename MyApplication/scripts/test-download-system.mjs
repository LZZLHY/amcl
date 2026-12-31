/**
 * DS01–DS11 的生产边界回归。只替换平台/网络及安装阶段执行，不复制队列、
 * 下载计划、恢复记录、校验选择和页面消费算法。全部文件放在仓外宿主测试夹具。
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import vm from 'node:vm';
import {loader,root,ts,fileIo,productionPathPolicy} from './mod-install-test-runtime.mjs';
import {workspaceTempRoot,resolveWorkspacePath} from './lib/workspace-paths.mjs';
import {createHostTestScope} from './lib/host-test-lifecycle.mjs';
import {runDownloadManagerSessionRegression} from '../tests/download-system/manager-session.mjs';
import {runDownloadSourceLifecycleRegression} from '../tests/download-system/source-lifecycle.mjs';
import {runParallelInstallRegression} from '../tests/download-system/parallel-install.mjs';
import {runSharedOwnerReleaseRegression} from '../tests/download-system/shared-release.mjs';
import {runBusinessOwnerReleaseRegression} from '../tests/download-system/business-owner-release.mjs';
// 原始成功收据另存运行目录。收尾只回收这一轮亲建的虚拟游戏目录，失败保留现场。
const fixture=createHostTestScope('download-system-',{parent:workspaceTempRoot()}).directory;
const slash=p=>p.replaceAll('\\','/');
const mcRoot=slash(path.join(fixture,'mc')),filesRoot=slash(path.join(fixture,'files'));
fs.mkdirSync(mcRoot,{recursive:true});fs.mkdirSync(filesRoot,{recursive:true});
const hash=v=>crypto.createHash('sha1').update(v).digest('hex');
const turn=()=>new Promise(resolve=>setImmediate(resolve));
const deferred=()=>{let resolve,reject;const promise=new Promise((a,b)=>{resolve=a;reject=b;});return {promise,resolve,reject};};
const cases=[];const pass=name=>{cases.push(name);console.log('PASS: '+name);};
const log={info(){},warn(){},error(){},debug(){},flush(){}};
class ActivityLogger {constructor(id){this.value=id;}id(){return this.value;}info(){}warn(){}error(){}}
const {CancelledError}=loader({})('commons/src/main/ets/common/Errors.ets');
function remove(p){assert.ok(path.resolve(p).startsWith(path.resolve(fixture)+path.sep));fs.rmSync(p,{recursive:true,force:true});}
const io={...fileIo,fsyncSync(fd){if(!fs.fstatSync(fd).isDirectory())fs.fsyncSync(fd);}};
const common={AppLogger:log,ActivityLogger,CancelledError,LOG_DOMAIN_DOWNLOAD:0,LOG_DOMAIN_LAUNCH:0,
  LogTags:{SVC_DOWNLOAD_TASK:'DownloadTask',UTIL_DOWNLOADER:'McDownloader'},removeDirRecursive:remove,
  ensureDirSync:p=>fs.mkdirSync(p,{recursive:true}),isVersionInstalled:()=>false,
  writeVersionInstallCommit(){},removeVersionInstallCommit(){},
  basename:p=>path.posix.basename(p??''),formatSpeed:n=>String(n),formatError:e=>e.message,DiagnosticPolicy:{isDeveloperBuild:()=>false},
  BMCLAPI_BASE:'https://mirror.invalid',MOJANG_META:'https://meta.invalid',MOJANG_RESOURCES:'https://resources.invalid',MOJANG_LIBRARIES:'https://libraries.invalid'};
const policy={...productionPathPolicy(),isSafeHttpUrl:url=>/^https?:\/\//.test(url),isValidSha1:v=>typeof v==='string'&&/^[a-fA-F0-9]{40}$/.test(v),
  isValidJarFile:p=>{try{return fs.readFileSync(p).subarray(0,4).equals(Buffer.from('PK\x03\x04'));}catch{return false;}},
  computeFileSha1:async p=>hash(fs.readFileSync(p))};
let submitted=[];
const dm={purgeTask:()=>true,cancel:()=>true,isCaBundleInitialized:()=>true,
  async createAndWait(spec,progress){submitted.push(spec);const view={taskId:submitted.length,filesDone:spec.files.length,filesTotal:spec.files.length,
    currentFile:spec.files[0]?.localPath??'',bytesDone:1,bytesTotal:1,progress:1,speedBps:0,etaSeconds:0,failedFiles:[]};progress?.(view);return view;}};
class DormantDownloader {cancel(){}purgeNativeOwners(){return true;} getActiveTaskId(){return 0;} }
let starts=0;
let beforePhases;
class BoundaryRunner {getFailedPhase(){return '';}async run(){starts++;await beforePhases?.();}cancel(){}}
const phaseApi=loader({commons:common})('feature_core/src/main/ets/download/PhaseRunner.ets');
const extra={commons:common,'@kit.CoreFileKit':{fileIo:io},
  '../download/McDownloader':{McDownloader:DormantDownloader},'../modloader/ModLoaderManager':{ModLoaderManager:class {}},
  './DownloadManager':{DownloadManager:{instance:()=>dm}},'../modloader/MavenUtils':policy,
  './SourceProber':{ensureRanking:async()=>({bmclapiFirst:false}),shouldUseBmclapiFirst:()=>false,buildSortedUrls:(a,b)=>[b,a],
    useOrderedMcDownload:()=>false},
  '../version/McVersionManifest':{},
  '../version/MetadataCacheStore':{getMetadataCacheStore:()=>({get:()=>null})},'../version/MetadataCache':{},'./PhaseRunner':{...phaseApi,PhaseRunner:BoundaryRunner}};
for(const name of ['PreparePhase','ClientPhase','LibrariesPhase','AssetsPhase','ModloaderPhase','MergePhase'])extra['./phases/'+name]={[name]:class {}};
const load=loader(extra),U=load('feature_core/src/main/ets/download/UnifiedDownloadTask.ets');
const Registry=load('feature_core/src/main/ets/download/DownloadTaskRegistry.ets').DownloadTaskRegistry;
const McTask=load('feature_core/src/main/ets/version/McVersionTask.ets').McVersionTask;
const Lease=load('feature_core/src/main/ets/version/VersionInstallLease.ets');
const Sessions=load('feature_core/src/main/ets/version/McInstallSession.ets');

// 安装计划已确定的加载器在任何文件落盘前就应正确进入卡片与阶段名。
for (const [loader, label] of [['fabric','Fabric'],['forge','Forge'],['neoforge','NeoForge'],['quilt','Quilt']]) {
  const task = new McTask('26.2', loader, 'test-loader-version', '自定义显示名', mcRoot, filesRoot);
  assert.equal(task.view.activityLoaderType, loader);
  assert.equal(task.view.subtitle, label + ' test-loader-version');
  assert.equal(task.getTask().phaseDetails.find(detail => detail.phase === 'modloader').label, label + ' 安装');
}
pass('实例名称不影响四类加载器任务的副标题与安装阶段');
function adapter(id,gate){const view=new U.UnifiedTaskView();view.id=id;view.title=id;view.canCancel=true;
  return {view,async start(){await gate.promise;view.state=U.UnifiedTaskState.DONE;},async cancel(){},purgeNativeOwner:()=>true,dispose(){}};}

// 正在运行时连续取消，底层写入者只收到一次操作，卡片等待收口期间不可恢复或提前重用。
{
  const registry=new Registry(),started=deferred(),stopped=deferred(),waiter=deferred();
  const action=adapter('repeated-stop',waiter);let called=0;
  action.start=async()=>{action.view.state=U.UnifiedTaskState.DOWNLOADING;started.resolve();await waiter.promise;};
  action.cancel=async()=>{called++;await stopped.promise;action.view.state=U.UnifiedTaskState.ABORTED;waiter.resolve();};
  const pending=registry.enqueue(action);await started.promise;
  const stops=Array.from({length:20},()=>registry.cancel(action.view.id,false));
  await turn();assert.equal(called,1);assert.equal(action.view.cancelling,true);
  assert.equal(registry.isCancelling(action.view.id),true);
  stopped.resolve();await Promise.all(stops);await pending;
  assert.equal(called,1);assert.equal(registry.isCancelling(action.view.id),false);
  assert.equal(action.view.cancelling,false);
  pass('连续二十次取消只调用一次真实适配器，归还前不清除收尾标志');
}

// DS03：完整 Registry→McVersionTask→DownloadTask 路线；最后的下载阶段为受控执行边界。
let reg=new Registry();Registry._instance=reg;reg.maxConcurrent=1;let gate=deferred();
let blocked=reg.enqueue(adapter('blocker',gate));
const queued=new McTask('1.20.1',null,'','queued',mcRoot,filesRoot);
const waiting=reg.enqueue(queued).catch(e=>e);await reg.cancel(queued.view.id,false);await waiting;
assert.equal(queued.getTask().phase,'aborted');
const parentActivity=queued.view.startedAtMs;
const queuedRetry=reg.retry(queued.view.id);
assert.equal(queued.view.state,U.UnifiedTaskState.WAITING);
assert.equal(queued.view.startedAtMs,parentActivity);
let cancelledOwner, cancelledActivity;
await reg.cancel(queued.view.id,false,owner=>{cancelledOwner=owner;cancelledActivity=owner.view.startedAtMs;});
await queuedRetry;
assert.equal(cancelledOwner,queued);assert.ok(cancelledActivity>parentActivity);assert.equal(cancelledActivity,queued.view.startedAtMs);
gate.resolve();await blocked;await turn();
await reg.retry(queued.view.id);await turn();
assert.equal(starts,1);assert.equal(queued.view.state,U.UnifiedTaskState.DONE);assert.equal(reg.runningIds_.length,0);
pass('排队取消后重试真正执行并完成，无准备中空任务');

// 卡片也提供“继续”入口。取消后的新活动必须从 Registry 传到实际下载器，不能只改 UI 身份。
{
  const savedStarts=starts, blockedGate=deferred(), busy=reg.enqueue(adapter('resume-blocker',blockedGate));
  const resumable=new McTask('1.20.1',null,'','resume-cancelled',mcRoot,filesRoot);
  const waiting=reg.enqueue(resumable).catch(e=>e);
  await reg.cancel(resumable.view.id,false);await waiting;
  const cancelled=resumable.view.startedAtMs;
  blockedGate.resolve();await busy;
  await reg.resume(resumable.view.id);
  assert.equal(resumable.view.state,U.UnifiedTaskState.DONE);assert.equal(starts,savedStarts+1);
  assert.ok(resumable.view.startedAtMs>cancelled);assert.equal(resumable.view.parentActivityId,cancelled);
  assert.equal(resumable.getTask().downloader.activityId,resumable.view.startedAtMs);
}
pass('已取消的版本下载从继续入口创建关联活动，并给真实下载器换号');

// 生产页面的 Fabric API 伴随安装必须等父安装完成，不能把暂停时归还运行槽当作成功。
for (const outcome of ['resume', 'cancel', 'error', 'cancelDuringStop', 'cancelQueuedResume', 'resumeTwice']) {
  const Home = methodClass('entry/src/main/ets/pages/Index.ets', ['beginDownload'], {
    McVersionTask:McTask,UnifiedTaskState:U.UnifiedTaskState,versionInstallNameError:()=>'',AppLogger:log,TAG:'install-test',LOG_DOMAIN_DOWNLOAD:0,
  });
  const calls=[], home=new Home(), entered=deferred(), transfer=deferred();
  Object.assign(home,{registry:reg,context:{filesDir:filesRoot},mcRoot:()=>mcRoot,isMcDownloading_:()=>false,
    loaderAdmission_:()=>'',versionIsolation:true,
    enqueueFabricApiCompanion_(...args){calls.push(args);return {view:{id:'companion'},completion:Promise.resolve()};}});
  beforePhases=async()=>{entered.resolve();await transfer.promise;};
  const name='pause-'+outcome, operation=home.beginDownload('1.20.1','fabric','0.16',name,{id:'api'});
  const result=operation.completion.then(()=>'done',e=>e.message);
  const child=operation.companion.catch(()=>null);
  await entered.promise;
  const v=operation.adapter.view, original=v.startedAtMs;
  // 控制原生归还时机。已返回“取消”的传输仍可能占用文件，等待期间不得冒充已暂停。
  const native=operation.adapter.getTask().downloader, releasing=deferred();
  let canRelease=outcome!=='cancelDuringStop';
  native.purgeNativeOwners=()=>{releasing.resolve();return canRelease;};
  const pausing=reg.pause(v.id);
  transfer.reject(outcome==='error'?new Error('磁盘写入失败'):new CancelledError());
  if(outcome==='cancelDuringStop'){
    await releasing.promise;
    assert.equal(reg.runningIds_.length,1);assert.notEqual(v.state,'paused');
    const stopping=reg.cancel(v.id,false);canRelease=true;
    await stopping;await pausing;await turn();beforePhases=undefined;
    assert.equal(v.state,'aborted','明确取消优先于仍在收敛的暂停');
    assert.match(await result,/取消/);assert.equal(await child,null);assert.equal(calls.length,0);continue;
  }
  await pausing; await turn();beforePhases=undefined;
  assert.equal(calls.length,0);assert.equal(reg.runningIds_.length,0);
  if(outcome==='error'){
    assert.equal(v.state,'error');assert.match(await result,/磁盘写入失败/);assert.equal(await child,null);continue;
  }
  assert.equal(v.state,'paused','版本暂停不能被调度器覆盖成失败');
  assert.equal(v.canResume,true);assert.equal(v.canCancel,true);
  if(outcome==='cancel'){
    await reg.cancel(v.id,false);assert.equal(v.state,'aborted');
    assert.match(await result,/取消/);assert.equal(await child,null);assert.equal(calls.length,0);
    assert.doesNotMatch(home.statusMsg,/启动失败/,'用户取消不能覆盖为启动失败');
  }else if(outcome==='cancelQueuedResume'){
    const gate=deferred(),busy=reg.enqueue(adapter('busy-pause',gate));
    const continuing=reg.resume(v.id).catch(e=>e.message);assert.equal(v.state,'waiting');
    await reg.cancel(v.id,false);assert.match(await continuing,/取消/);
    gate.resolve();await busy;assert.match(await result,/取消/);assert.equal(await child,null);
    assert.equal(v.startedAtMs,original);assert.equal(calls.length,0);
  }else{
    if(outcome==='resumeTwice'){
      const enteredAgain=deferred(), held=deferred();
      beforePhases=async()=>{enteredAgain.resolve();await held.promise;};
      const again=reg.resume(v.id);await enteredAgain.promise;const hold=reg.pause(v.id);
      held.reject(new CancelledError());await hold;await again;beforePhases=undefined;
      assert.equal(v.state,'paused');assert.equal(v.startedAtMs,original);assert.equal(calls.length,0);
    }
    await reg.resume(v.id);assert.equal(await result,'done');assert.ok(await child);
    assert.equal(v.startedAtMs,original);assert.equal(v.state,'done');
    assert.equal(calls.length,1);assert.equal(calls[0].at(-1),original);
  }
  await turn();assert.equal(reg.listeners_.length,0,'已结束的安装不得遗留等待监听器');
}
pass('暂停后继续或取消保留真实状态，只有成功完成的原安装才派发一次 Fabric API');

// 从生产合并阶段的真实冲突，经原任务重试到完整迁库；单独替换网络与安装器准备阶段。
let probeFailure;
// OHOS 使用 bigint 文件号。Windows 上不同的 NTFS 文件号转为 Number 后可能相等；
// 真实重命名恢复与库存读取共用无损身份，时间和大小仍按各自的 SDK 类型提供。
function fileIdentityStat(p){
  const stat=fs.lstatSync(p,{bigint:true});
  return {ino:stat.ino,size:Number(stat.size),mtime:Number(stat.mtimeMs/1000n),mtimeNs:stat.mtimeNs,
    isFile:()=>stat.isFile(),isDirectory:()=>stat.isDirectory(),isSymbolicLink:()=>stat.isSymbolicLink()};
}
// 异步迁库与同步安装元数据使用相同的权限/缺失故障夹具。
const forgeIo={...io,async lstat(file){await turn();return forgeIo.lstatSync(file);},
  async fsync(fd){return io.fsyncSync(fd);},lstatSync(file){
  if(probeFailure?.file===file)throw Object.assign(new Error(probeFailure.message),{code:probeFailure.code});
  try{return fs.lstatSync(file);}catch(err){if(err.code==='ENOENT')err.code=13900002;throw err;}
}};
const disk=loader({'@kit.CoreFileKit':{fileIo:{...forgeIo,listFileSync(p){
  if(p===forgeDir) throw Object.assign(Error('版本子目录不可枚举'),{code:13900012});
  return fs.readdirSync(p);
}}}})('commons/src/main/ets/utils/FileUtils.ets');
// 真实目录和完整写入器。只模拟系统权限、目录 fsync 与 Preferences，跨进程恢复重新创建 manager。
{
  const dir=mcRoot+'/rename', roots=dir+'/versions';
  const raw=JSON.stringify({id:'A',mainClass:'demo.Main',custom:'原件'});
  const override=JSON.stringify({xmx:2576,jdkVersion:'',customJvmArgs:'-Ddemo=on',gameLanguage:''});
  const modes=['ordinary','short','write-error','no-progress','flush-error','restart-prepared','restart-published','collision','swapped','swapped-directory','swapped-jar','swapped-json'];
  for(const mode of modes){
    if(fs.existsSync(dir))remove(dir);fs.mkdirSync(roots+'/A/saves',{recursive:true});
    fs.writeFileSync(roots+'/A/A.jar',Buffer.alloc(1048599));
    fs.writeFileSync(roots+'/A/A.json',raw);fs.writeFileSync(roots+'/A/saves/demo','untouched');
    const values=new Map([['verLaunch.A',override],['mcVersion','A'],['versionOrder','["Y","A"]']]);
    let flushing=0, short=mode==='short', fail=mode==='write-error', writeCalls=0;
    const diskIo={...forgeIo,lstatSync(p){
      try{return fileIdentityStat(p);}catch(err){if(err.code==='ENOENT')err.code=13900002;throw err;}
    },
      mkdirSync:path=>fs.mkdirSync(path),rmdirSync:path=>fs.rmdirSync(path),
      openSync:(p,flags)=>fs.statSync(path.dirname(p)).isDirectory()&&flags===0?{fd:-2}:io.openSync(p,flags),
      fsyncSync:fd=>{if(fd!==-2)fs.fsyncSync(fd);},closeSync:f=>{if(f.fd!==-2)io.closeSync(f);},
      writeSync(fd,buf){writeCalls++;if(fail)throw Error('full');
        if(mode==='no-progress')return 0;
        if(short){short=false;return fs.writeSync(fd,new Uint8Array(buf).slice(0,5));}
        return io.writeSync(fd,buf);}};
    const prefs={getSync:(k,v)=>values.has(k)?values.get(k):v,putSync:(k,v)=>values.set(k,v),deleteSync:k=>values.delete(k),
      async flush(){if(++flushing===2 && mode==='flush-error')throw Error('disk failure');}};
    const ports={'@kit.CoreFileKit':{fileIo:diskIo},'@kit.ArkTS':{util:{generateRandomUUID:()=>crypto.randomUUID()}},
      commons:{ProcessPreferences:{open:()=>prefs,isGameProcess:()=>false},normalizeResolutionPreference:v=>v??0,JDK_AUTO:'auto'}};
    const files=loader(ports)('commons/src/main/ets/utils/FileUtils.ets');Object.assign(ports.commons,files);
    const create=()=>new (loader(ports)('feature_system/src/main/ets/PreferenceManager.ets').PreferenceManager)({preferencesDir:dir});
    const subject=create();let success=false;
    if(mode.startsWith('restart')||mode.startsWith('swapped')){
      const intent=files.prepareVersionRename(dir,'A','B');
      values.set('pendingVersionRename',JSON.stringify(intent));
      if(mode.startsWith('swapped-')){
        // 保持大小、修改时间和真实原件，换掉目录或其中一个文件，不能凭“同名且大小相同”认领。
        const source=roots+'/A';
        if(mode==='swapped-directory'){
          fs.renameSync(source,roots+'/other');fs.mkdirSync(source);
          for(const name of ['A.jar','A.json'])fs.linkSync(roots+'/other/'+name,source+'/'+name);
        }else{
          const path=source+'/A.'+mode.slice(8), stamp=new Date(1700000000000);
          fs.utimesSync(path,stamp,stamp);
          values.set('pendingVersionRename',JSON.stringify(files.prepareVersionRename(dir,'A','B')));
          fs.renameSync(path,path+'.preserved');fs.copyFileSync(path+'.preserved',path);fs.utimesSync(path,stamp,stamp);
          assert.equal(fs.statSync(path).size,fs.statSync(path+'.preserved').size);
          assert.equal(fs.statSync(path).mtimeMs,fs.statSync(path+'.preserved').mtimeMs);
          const current=diskIo.lstatSync(path),original=diskIo.lstatSync(path+'.preserved');
          assert.equal(typeof current.ino,'bigint');
          assert.notEqual(current.ino,original.ino);
        }
        await assert.rejects(create().recoverInstanceRename(dir),/目录已变化|元数据已改变|恢复原实例文件/);
        assert(values.has('pendingVersionRename'));assert.equal(values.get('mcVersion'),'A');
        assert.equal(fs.readFileSync(source+'/A.json','utf8'),raw);continue;
      }
      if(mode==='swapped'){
        fs.renameSync(roots+'/A',roots+'/other');fs.mkdirSync(roots+'/A');
        await assert.rejects(create().recoverInstanceRename(dir));
        assert.equal(fs.readFileSync(roots+'/other/A.json','utf8'),raw);continue;
      }
      if(mode==='restart-published'){assert.ok(files.renameVersion(dir,'A','B',intent).ok);success=true;}
      else fs.renameSync(roots+'/A/A.jar',roots+'/A/B.jar');
      await create().recoverInstanceRename(dir);
    }else{
      if(mode==='collision')fs.writeFileSync(roots+'/A/B.json','keep');
      const moved=subject.renameInstance(dir,'A','B',true,()=>true);
      success=mode==='ordinary'||mode==='short';
      if(success)await moved;else await assert.rejects(moved);
    }
    if(mode==='short')assert.ok(writeCalls>=2);
    if(mode==='collision')assert.equal(fs.readFileSync(roots+'/A/B.json','utf8'),'keep');
    const id=success?'B':'A',base=roots+'/'+id+'/';
    assert.equal(JSON.parse(fs.readFileSync(base+id+'.json','utf8')).id,id,mode);
    assert.ok(fs.existsSync(base+id+'.jar'));assert.equal(fs.readFileSync(base+'saves/demo','utf8'),'untouched');
    assert.equal(values.get('mcVersion'),id);assert.equal(values.get('verLaunch.'+id),override);
    assert.equal(values.has('verLaunch.'+(success?'A':'B')),false);assert.equal(values.has('pendingVersionRename'),false);
    assert.equal(values.get('versionOrder'),JSON.stringify(['Y',id]));
    if(success)assert.ok(!fs.existsSync(base+'A.json'));
  }
  remove(dir);
  pass('实例改名：短写、失败回滚、偏好归属、同名冲突、原件换代和跨进程收尾');
}
const merge=loader({...extra,'@kit.CoreFileKit':{fileIo:forgeIo},commons:{...common,writeTextFile:disk.writeTextFile},
  '../DownloadManager':{hashDownloadLibrary:async p=>hash(await fs.promises.readFile(p)),
    publishDownloadLibrary:async(src,dst)=>{await fs.promises.link(src,dst);await fs.promises.unlink(src);return true;}}})
  ('feature_core/src/main/ets/download/phases/MergePhase.ets').MergePhase;
const productionCommon={...common,isVersionInstalled:disk.isVersionInstalled,writeVersionInstallCommit:disk.writeVersionInstallCommit,
  removeVersionInstallCommit:disk.removeVersionInstallCommit};
const forgeLoad=loader({...extra,commons:productionCommon});
const forgeSessions=forgeLoad('feature_core/src/main/ets/version/McInstallSession.ets');
const ForgeTask=forgeLoad('feature_core/src/main/ets/version/McVersionTask.ets').McVersionTask;
const forgeName='forge-owned', forgeDir=mcRoot+'/versions/'+forgeName;
const forgeLib=mcRoot+'/libraries/owned-dependency.jar';
const singleForge=()=>new ForgeTask('1.20.1','forge','47.1.0',forgeName,mcRoot,filesRoot);
let forgeAttempt=singleForge();
const pending=forgeDir+'/'+Sessions.MC_INSTALL_PENDING,commit=forgeDir+'/.amcl-install-complete';
fs.writeFileSync(forgeLib,'conflict');
let forgeMerges=0;
beforePhases=async()=>{
  const state=forgeAttempt.getTask().flowState_;
  fs.mkdirSync(state.tempVersionDir,{recursive:true});
  fs.writeFileSync(state.tempJsonPath,'{"id":"1.20.1","mainClass":"fixture.Main","libraries":[]}');
  fs.writeFileSync(state.tempVersionDir+'/1.20.1.jar',Buffer.alloc(1048600));
  state.installSandboxDir=state.tempDir+'/installer';
  fs.mkdirSync(state.installSandboxDir+'/libraries',{recursive:true});
  fs.writeFileSync(state.installSandboxDir+'/libraries/owned-dependency.jar','expected');
  forgeMerges++;
  await new merge(state).run({},()=>{});
};
await assert.rejects(forgeAttempt.start(),/迁移目标与源文件内容不一致/);
assert.ok(fs.existsSync(forgeDir+'/'+forgeName+'.json') && fs.existsSync(forgeDir+'/'+forgeName+'.jar'));
assert.ok(fs.existsSync(pending));assert.equal(fs.existsSync(commit),false);
assert.equal(disk.isVersionInstalled(mcRoot,forgeName),false);
// 版本根可以列出、实例内已知文件可以读取，但玩家未授予实例子目录的枚举权限。
// OHOS Stat.ino 是 bigint，不能使用宿主默认 number 无意中绕过序列化故障。
const inventoryIo={...io,lstatSync:fileIdentityStat,listFile:async p=>{
  if(p===forgeDir) throw Object.assign(Error('版本子目录不可枚举'),{code:13900012});
  return fs.promises.readdir(p);
},lstat:async p=>forgeIo.lstatSync(p),stat:fs.promises.stat,readText:p=>fs.promises.readFile(p,'utf8')};
const {readLocalVersionInventory,installedTargetIdentity}=loader({...extra,commons:productionCommon,'@kit.CoreFileKit':{fileIo:inventoryIo}})
  ('feature_core/src/main/ets/version/LocalVersionInventory.ets');
const inventoryNow=()=>readLocalVersionInventory(mcRoot,()=>[]);
// 同一份真实库存用于资源目标。主文件超 1 MiB 也不能替代 JSON 与提交标记。
{
  const dir=mcRoot+'/versions/Broken';
  fs.mkdirSync(dir,{recursive:true});fs.writeFileSync(dir+'/Broken.jar',Buffer.alloc(1048599));
  assert.ok((await inventoryNow()).orphans.includes('Broken'));
  assert.equal(installedTargetIdentity(mcRoot,'Broken'),'');
  fs.writeFileSync(dir+'/Broken.json','{"id":"Broken","mainClass":"game.Main"}');
  const valid=installedTargetIdentity(mcRoot,'Broken');assert.ok(valid);
  fs.writeFileSync(dir+'/.amcl-mc-pending.json','{}');
  assert.equal(installedTargetIdentity(mcRoot,'Broken'),'');
  fs.unlinkSync(dir+'/.amcl-mc-pending.json');fs.renameSync(dir+'/Broken.json',dir+'/backup.json');
  fs.writeFileSync(dir+'/Broken.json','{"id":"Broken","mainClass":"game.Main"}');
  assert.notEqual(installedTargetIdentity(mcRoot,'Broken'),valid);
  remove(dir);pass('资源目标与首页一致，残留、未提交和改选后替换的文件均不能复用旧确认');
}
const partial=await inventoryNow();
assert.equal(partial.installed.includes(forgeName),false);assert.equal(partial.orphans.includes(forgeName),false);
const previousOwner=fs.readFileSync(pending,'utf8');
await assert.rejects(forgeAttempt.retry(),/迁移目标与源文件内容不一致/);
assert.equal(fs.readFileSync(pending,'utf8'),previousOwner);
assert.equal(forgeMerges,2);assert.equal(fs.existsSync(commit),false);
fs.unlinkSync(forgeLib);
const sandbox=forgeAttempt.getTask().tempDir+'/installer';
for(const [file,code] of [[sandbox+'/libraries',13900005],[sandbox+'/libraries',13900013],
  [mcRoot+'/libraries',13900013],[forgeLib,13900005]]){
  probeFailure={file,code,message:'injected storage/permission error'};
  await assert.rejects(forgeAttempt.retry(),/injected storage/);
  assert.equal(fs.existsSync(commit),false);assert.equal(fs.existsSync(forgeLib),false);assert.ok(fs.existsSync(pending));
}
probeFailure=undefined;
const boundary=mcRoot+'/forge-migration-types';
fs.mkdirSync(boundary+'/src',{recursive:true});fs.mkdirSync(boundary+'/dst',{recursive:true});
await merge.migrateSandboxLibraries(boundary+'/src',boundary+'/dst');
fs.writeFileSync(boundary+'/src/libraries','not a directory');
await assert.rejects(merge.migrateSandboxLibraries(boundary+'/src',boundary+'/dst'),/不是普通目录/);
fs.unlinkSync(boundary+'/src/libraries');fs.mkdirSync(boundary+'/src/libraries');
fs.writeFileSync(boundary+'/dst/libraries','keep');await assert.rejects(merge.migrateSandboxLibraries(boundary+'/src',boundary+'/dst'),/不是普通目录/);
assert.equal(fs.readFileSync(boundary+'/dst/libraries','utf8'),'keep');
await forgeAttempt.retry();assert.equal(forgeMerges,7);
assert.equal(fs.readFileSync(forgeLib,'utf8'),'expected');
assert.ok(disk.isVersionInstalled(mcRoot,forgeName));assert.equal(fs.existsSync(pending),false);
assert.ok(fs.existsSync(commit));assert.equal(forgeAttempt.view.state,U.UnifiedTaskState.DONE);
pass('Forge 库冲突、来源或目标权限与存储故障均保留 pending；首页不允许启动或清理，原任务成功迁库后才提交');

// 在成功收尾两次写盘间退出可按原身份收尾。真正的旧实例没有任何事务标记，仍可识别。
fs.writeFileSync(pending,previousOwner);
const cold=await inventoryNow();
assert.ok(cold.installed.includes(forgeName));
const probedVersions=[];
const historyIo={...io,lstatSync(p){if(p.startsWith(mcRoot+'/versions/'))probedVersions.push(p);return io.lstatSync(p);}};
const {listMcInstallRecovery:scanRecovery}=loader({...extra,commons:productionCommon,'@kit.CoreFileKit':{fileIo:historyIo}})
  ('feature_core/src/main/ets/version/McInstallSession.ets');
assert.equal(scanRecovery(filesRoot,mcRoot).some(record=>record.versionName===forgeName),false);
assert.equal(scanRecovery(filesRoot,mcRoot,'unrelated-version').length,0);
assert.deepEqual(probedVersions,[],'查询未完成计划或新建其他实例时，不应再探测历史已完成实例目录');
assert.ok(scanRecovery(filesRoot,mcRoot,forgeName).some(record=>record.id===JSON.parse(previousOwner).id));
assert.deepEqual(Array.from(cold.committedPending),[forgeName]);
forgeSessions.finishCommittedMcInstall(filesRoot,mcRoot,forgeName);
assert.equal(forgeMerges,7);
assert.equal(fs.existsSync(pending),false);
fs.writeFileSync(pending,JSON.stringify({id:'different-owner'}));
assert.equal(forgeSessions.listMcInstallRecovery(filesRoot,mcRoot,forgeName).some(record=>record.versionName===forgeName),false);
fs.unlinkSync(pending);fs.unlinkSync(commit);
assert.equal(disk.isVersionInstalled(mcRoot,forgeName),true);assert.ok((await inventoryNow()).installed.includes(forgeName));
await assert.rejects(singleForge().start(),/已存在/);assert.equal(forgeMerges,7);
beforePhases=undefined;
pass('提交后崩溃恢复只收尾本任务 pending；兼容旧实例并保留其他 owner');

// 原生回调只代表当前阶段。复现 assets 的 0 秒 ETA 被 Fabric 任务沿用的真机场景。
const fabricProgress=new McTask('26.3','fabric','0.20.1','fabric-progress',mcRoot,filesRoot);
const activeDownload=fabricProgress.getTask();
activeDownload.handlePhaseProgress({phase:'assets',progress:1,speedBps:226202,message:'游戏资源完成',
  bytesDone:485135675,bytesTotal:485135675,etaSeconds:0});
assert.equal(fabricProgress.view.bytesTotal,485135675);
assert.equal(fabricProgress.view.etaSeconds,0);
// 即使资源已报 100%，也只有阶段 Promise 成功才结束它，不能靠下一个分支的回调推断完成。
activeDownload.handlePhaseProgress({phase:'assets',status:'done',progress:0.8,phaseProgress:1,speedBps:0,message:'完成'});
activeDownload.handlePhaseProgress({phase:'modloader',progress:0.83,phaseProgress:0.33,speedBps:0,message:'Fabric 依赖下载',
  current:1,total:3});
assert.equal(activeDownload.phaseDetails.find(detail=>detail.phase==='assets').status,'done');
assert.equal(activeDownload.speed,'');
assert.equal(fabricProgress.view.bytesDone,0);
assert.equal(fabricProgress.view.bytesTotal,0);
assert.equal(fabricProgress.view.etaSeconds,-1);
activeDownload.handlePhaseProgress({phase:'assets',progress:1,speedBps:1,message:'迟到的资源进度',
  bytesDone:485135675,bytesTotal:485135675,etaSeconds:0});
assert.equal(activeDownload.phase,'modloader');
assert.equal(fabricProgress.view.bytesTotal,0);
assert.equal(fabricProgress.view.etaSeconds,-1);
pass('切换到加载器时清除旧阶段统计，迟到事件不会恢复虚假的 0 秒 ETA');

// DS08：另一 owner 的用户文件与 pending，即使收到清理请求也必须保留。
reg=new Registry();Registry._instance=reg;reg.maxConcurrent=1;gate=deferred();blocked=reg.enqueue(adapter('blocker',gate));
const foreignDir=mcRoot+'/versions/foreign';fs.mkdirSync(foreignDir+'/saves',{recursive:true});fs.writeFileSync(foreignDir+'/saves/user.dat','keep');
const release=Lease.claimVersionInstall(mcRoot,'foreign','another');
const foreign=new McTask('1.20.1',null,'','foreign',mcRoot,filesRoot);const foreignWaiting=reg.enqueue(foreign).catch(e=>e);
await reg.cancel(foreign.view.id,true);await foreignWaiting;await turn();
assert.equal(fs.readFileSync(foreignDir+'/saves/user.dat','utf8'),'keep');release();gate.resolve();await blocked;await turn();
pass('未取得目录归属的清理取消保留外来实例');

// DS07：两个等同一 stale owner 的请求，只允许第一项取得准入。
reg=new Registry();Registry._instance=reg;reg.maxConcurrent=3;let released=false;
const old=adapter('same',deferred());old.view.state=U.UnifiedTaskState.ERROR;old.purgeNativeOwner=()=>released;
reg.adapters_.set('same',old);reg.orderedIds_.push('same');const ga=deferred(),gb=deferred();
const a=adapter('same',ga),b=adapter('same',gb);let invoked=0;for(const ad of [a,b]){const start=ad.start;ad.start=async()=>{invoked++;return start();};}
const pa=reg.enqueue(a),pb=reg.enqueue(b);const denied=assert.rejects(pb,/等待|占用|进行中/);released=true;
await new Promise(r=>setTimeout(r,360));await denied;assert.equal(invoked,1);assert.equal(reg.listAll().length,1);assert.equal(reg.getAdapter('same'),a);
ga.resolve();await pa;await turn();pass('异步释放窗口的重复准入不覆盖新 owner');

/** 页面只提取原方法体；不复制或改写被审查的类型与活动分支。 */
function methodClass(relative,names,bindings={}){const source=fs.readFileSync(path.join(root,relative),'utf8');
  const body=names.map(name=>{const found=new RegExp('^  (?:private |public )?(?:static )?(?:async )?'+name+'\\(','m').exec(source);assert.ok(found,name);
    const ast=ts.createSourceFile('slice.ts','class Subject {\n'+source.slice(found.index),ts.ScriptTarget.Latest,true,ts.ScriptKind.TS);
    return ast.statements.find(ts.isClassDeclaration).members[0].getText(ast);}).join('\n');
  const exports={};vm.runInNewContext(ts.transpileModule('class Subject {\n'+body+'\n}\nexports.Subject=Subject;',
    {compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2021}}).outputText,{exports,console,...bindings});return exports.Subject;}
const Repair=load('feature_core/src/main/ets/version/RepairTask.ets').RepairTask;
const repair=new Repair('existing',mcRoot);repair.view.state=U.UnifiedTaskState.DONE;
const Detail=methodClass('entry/src/main/ets/components/TaskDetailView.ets',['mcAdapter_','mcPhaseList_'],{McVersionTask:McTask});
const detail=new Detail();Object.assign(detail,{view:repair.view,registry_:{getAdapter:()=>repair}});assert.equal(detail.mcPhaseList_().length,0);
const Index=methodClass('entry/src/main/ets/pages/Index.ets',['syncStatusFromRegistry_'],{...U,McVersionTask:McTask,RepairTask:Repair,ForgeRepairTask:class {},
  ActivityCategory:{JDK:'jdk',MODPACK:'modpack',REPAIR:'repair'},ActivityStatus:{SUCCESS:'success',FAILED:'failed',ABORTED:'aborted'}});
const index=new Index();Object.assign(index,{registry:{listAll:()=>[repair.view],getAdapter:()=>repair},registryTerminalProjection_:new Map(),scanVersions(){}});
assert.doesNotThrow(()=>index.syncStatusFromRegistry_());pass('修复 adapter 不进入普通 MC 专属详情或历史接口');
let repairs=0;Object.assign(index,{scanVersions(){repairs++;}});
index.registryTerminalProjection_.clear();repair.view.startedAtMs=101;index.syncStatusFromRegistry_();index.syncStatusFromRegistry_();
repair.view.startedAtMs=102;index.syncStatusFromRegistry_();assert.equal(repairs,2);
// 同名实例跨根完成不能污染当前选择，当前根成功仍需按原规则自动选中。
for(const same of [false,true]){
  const a=Object.create(McTask.prototype);a.view=new U.UnifiedTaskView();
  Object.assign(a.view,{category:U.TaskCategory.MC_VERSION,state:U.UnifiedTaskState.DONE,activityMcDir:'/A',title:'X',startedAtMs:80,id:'mc:X'});
  let writes=0,scans=0;
  const page=Object.assign(new Index(),{registryTerminalProjection_:new Map(),registry:{listAll:()=>[a.view],getAdapter:()=>a},
    mcVersion:'Y',mcRoot:()=>same?'/A':'/B',scanVersions(){scans++;},savePreferences(){writes++;}});
  page.syncStatusFromRegistry_();assert.equal(page.mcVersion,same?'X':'Y');assert.equal(writes,Number(same));assert.equal(scans,writes);
}
// 导出准备终态不是Minecraft安装成功，不能触发版本扫描或追加游戏下载历史。
const exportPrepare=new U.UnifiedTaskView();exportPrepare.id='export-prepare:owner';exportPrepare.category=U.TaskCategory.GAME_EXPORT;
exportPrepare.state=U.UnifiedTaskState.DONE;exportPrepare.startedAtMs=103;
const originalList=index.registry.listAll;index.registry.listAll=()=>[exportPrepare];
index.scanVersions=()=>{throw new Error('导出准备不得扫描安装结果');};
index.syncStatusFromRegistry_();assert.equal(repairs,2);index.registry.listAll=originalList;
pass('导出准备DONE不冒充游戏下载历史或版本安装');
// 执行统一面板真实恢复方法：导出只携固定源/任务身份，不能从旧卡片重用Picker目标URI。
let recoveryRoute,closed=0,store=false,restore=true,routeStatus='ok',taskOwner;
const appView=new U.UnifiedTaskView();
Object.assign(appView,{id:'app-update:'+'a'.repeat(64),category:U.TaskCategory.APP_UPDATE,parentActivityId:207,startedAtMs:208,canRecoverExternally:true});
const sourceExport={id:'103-export-owner',request:{mcRoot:'/mc',versionId:'source-ver'}};
let directInstalled=false;
const exchange={...U,isQueuedRetry:load('entry/src/main/ets/launcherskill/LibraryResult.ets').isQueuedRetry,DistributionPolicy:{isStore:()=>store,allowSideloadUpdates:()=>!store&&!directInstalled},getDownloadTaskRegistry:()=>({getAdapter:id=>taskOwner?.view.id===id?taskOwner:null}),
  getGameExportCoordinator:()=>({restoreTask:async()=>restore,getTask:()=>sourceExport})};
const TaskSheet=methodClass('entry/src/main/ets/components/DownloadTasksSheet.ets',['recoverTask_'],exchange);
const sheet=new TaskSheet();const nav={
  async pushUrl(value){if(routeStatus==='reject') throw Error('navigation rejected');recoveryRoute=value;},
  getState(){return {name:routeStatus==='changed'?'Index':recoveryRoute.url};},
  getParams(){return routeStatus==='wrongSource'?{}:recoveryRoute.params;}
};
Object.assign(sheet,{skillAlive_:true,registry_:exchange.getDownloadTaskRegistry(),onClose(){closed++;},getUIContext:()=>({getRouter:()=>nav})});
Object.assign(exportPrepare,{id:'export-prepare:'+sourceExport.id,exportTaskId:sourceExport.id,exportMcRoot:'/mc',exportVersionId:'source-ver',exportVersionIsolation:false,canRecoverExternally:true});
taskOwner={view:exportPrepare};
exportPrepare.exportMcRoot='';assert.equal((await sheet.recoverTask_(exportPrepare)).reason,'missingExportIdentity');assert.equal(closed,0);
exportPrepare.exportMcRoot='/mc';restore=false;assert.equal((await sheet.recoverTask_(exportPrepare)).reason,'originalExportUnavailable');assert.equal(closed,0);
restore=true;assert.equal((await sheet.recoverTask_(exportPrepare)).destinationReached,true);assert.equal(closed,1);assert.equal(recoveryRoute.url,'pages/GameExportPage');
assert.deepEqual(Object.keys(recoveryRoute.params).sort(),['mcRoot','taskId','versionId','versionIsolation']);
assert.equal(recoveryRoute.params.taskId,sourceExport.id);assert.equal(recoveryRoute.params.mcRoot,'/mc');
routeStatus='reject';assert.equal((await sheet.recoverTask_(exportPrepare)).state,'unknown');
taskOwner={view:appView};assert.equal((await sheet.recoverTask_(exportPrepare)).reason,'taskChanged');
assert.equal((await sheet.recoverTask_(appView)).state,'unknown');
routeStatus='changed';assert.equal((await sheet.recoverTask_(appView)).state,'unknown');
routeStatus='wrongSource';assert.equal((await sheet.recoverTask_(appView)).state,'unknown');
routeStatus='ok';assert.equal((await sheet.recoverTask_(appView)).destinationReached,true);assert.equal(recoveryRoute.url,'pages/SoftwareUpdatePage');
const RecoveryPage=methodClass('entry/src/main/ets/pages/SoftwareUpdatePage.ets',['bindRecoverySource_'],exchange);
const recoveryPage=new RecoveryPage();recoveryPage.bindRecoverySource_({...recoveryRoute.params,recoveryActivityId:999});
assert.equal(recoveryPage.checkRecoveryOnShow_,undefined);
recoveryPage.bindRecoverySource_(recoveryRoute.params);
assert.equal(recoveryPage.recoveryTaskId_,appView.id);assert.equal(recoveryPage.recoveryParent_,207);assert.equal(recoveryPage.checkRecoveryOnShow_,true);
store=true;assert.equal((await sheet.recoverTask_(appView)).state,'failed');store=false;
// 直装版与商店都不能从历史任务或带参数的旧路由继续自签安装。
directInstalled=true;
assert.equal((await sheet.recoverTask_(appView)).state,'failed');
const pcRecovery=new RecoveryPage();
pcRecovery.bindRecoverySource_(recoveryRoute.params);
assert.equal(pcRecovery.checkRecoveryOnShow_,undefined);
directInstalled=false;
pass('导出恢复和更新重查仅认原对象、活动与实际到达的目标页，残缺/拒绝/换代不签收');
// 标题抽取同时带上真实模组另存判据；只注入活动类别常量，仍执行生产分支。
const ExportHero=methodClass('entry/src/main/ets/components/TaskDetailView.ets',
  ['heroTitleText_','isHeroError_','isModFileSave_','exportPreparedCount_'],{...U,ActivityCategory:{RESOURCE_MANAGE:'resource_manage'}});
const exportHero=new ExportHero();assert.match(exportHero.heroTitleText_(exportPrepare),/电脑文件准备完成/);
assert(!exportHero.heroTitleText_(exportPrepare).includes('安装完成'));
Object.assign(exportPrepare,{filesDone:3,filesTotal:0});exportHero.view=exportPrepare;
assert.equal(exportHero.exportPreparedCount_(),'已校验 3 项');exportPrepare.filesDone=4;
assert.equal(exportHero.exportPreparedCount_(),'已校验 4 项');
const modFileSave=new U.UnifiedTaskView();Object.assign(modFileSave,{category:U.TaskCategory.MOD,
  activityCategory:'resource_manage',state:U.UnifiedTaskState.DONE,currentLabel:'文件已保存并核对'});
assert.equal(exportHero.heroTitleText_(modFileSave),'文件已保存并核对');
pass('统一任务详情只声明电脑文件准备完成，不声明安装或整包保存成功');
// Forge 修复显式委托同一 owner，生产 DownloadTask 不得将现有用户目录当作新安装残留。
const FullRepair=methodClass('feature_core/src/main/ets/version/ForgeRepairTask.ets',['runFullReinstall_'],
  {DownloadTask:load('feature_core/src/main/ets/download/DownloadTask.ets').DownloadTask,ModLoaderType:{FORGE:'forge'}});
const full=new FullRepair();Object.assign(full,{gameVersion_:'1.20.1',loaderVersion_:'47',versionName_:'repair-owned',
  mcDir_:mcRoot,filesDir_:filesRoot,repairOwner_:'repair-owner',view:new U.UnifiedTaskView(),notify_(){}});
fs.mkdirSync(mcRoot+'/versions/repair-owned',{recursive:true});fs.writeFileSync(mcRoot+'/versions/repair-owned/user.cfg','USER');
const repairRelease=Lease.claimVersionInstall(mcRoot,'repair-owned','repair-owner');
await full.runFullReinstall_();repairRelease();assert.equal(fs.readFileSync(mcRoot+'/versions/repair-owned/user.cfg','utf8'),'USER');
pass('修复每次重试单独结账，Forge 子流水线继承租约并保留用户目录');

// DS05/06：真实计划函数提交损坏库；索引必须核验正文，坏缓存可重新获取。
const Mc=load('feature_core/src/main/ets/download/McDownloader.ets').McDownloader;
// 跨入口的正式库、旧式资源、重命名 Forge 与修复对象回归。仅替换平台 I/O、网络和安装阶段。
const maven=loader({commons:common,'../download/DownloadManager':{},'../download/SourceProber':{},'./MavenSpecBuilder':{}})
  ('feature_core/src/main/ets/modloader/MavenUtils.ets');
const integrated=loader({...extra,'../modloader/MavenUtils':maven,'./MavenUtils':maven,
  '../download/DownloadManager':{DownloadManager:{instance:()=>dm}},
  '../download/SourceProber':extra['./SourceProber'],
  './SourceProber':{...extra['./SourceProber'],isOfficialMcSourceOnly:()=>false,selectMcSourceUrls:urls=>urls},
  '@kit.CoreFileKit':{fileIo:{...io,rmdirSync:fs.rmdirSync}}});
const RealMc=integrated('feature_core/src/main/ets/download/McDownloader.ets').McDownloader;
const Verifier=integrated('feature_core/src/main/ets/version/VersionFileVerifier.ets').VersionFileVerifier;
const Parser=integrated('feature_core/src/main/ets/version/VersionParser.ets').VersionParser;
const putLocal=(relative,data)=>{const file=mcRoot+'/'+relative;fs.mkdirSync(path.dirname(file),{recursive:true});fs.writeFileSync(file,data);return file;};
const ruleLib={name:'domain:ordinary:1',downloads:{artifact:{path:'domain/ordinary/1/ordinary-1.jar',sha1:hash('content'),size:7}}};
for(const [rules,expected] of [[undefined,true],[[],true],[[{action:'disallow',os:{name:'windows'}}],true],
  [[{action:'allow',os:{name:'linux'}}],true],[[{action:'allow',os:{name:'osx'}}],false],
  [[{action:'allow'},{action:'disallow',os:{name:'linux'}}],false],[[{action:'disallow'}],false]]){
  const version={id:'library-rules',libraries:[{...ruleLib,rules}]};
  putLocal('versions/library-rules/library-rules.json',JSON.stringify(version));
  assert.equal(RealMc.filterLibraries(version.libraries).length,Number(expected));
  assert.equal(Parser.parseData(version).libraries.length,Number(expected));
  assert.equal(Verifier.readMeta(mcRoot,version.id).libs.length,Number(expected));
}
pass('普通库在下载、启动和完整性校验中共享 Linux 规则');
const needsJar={id:'legacy',libraries:[{name:'domain:old:1'}]};
submitted=[];await new RealMc(mcRoot).downloadLibraries(needsJar,true);
assert.equal(submitted[0].files[0].check.requireJar,true);
const media=hash('audio');
for(const flag of ['virtual','map_to_resources','modern']){
  const id='asset-'+flag;
  const content=JSON.stringify({[flag]:true,objects:{'sound/music.ogg':{hash:media.toUpperCase(),size:5}}});
  putLocal('assets/indexes/'+id+'.json',content);
  submitted=[];await new RealMc(mcRoot).downloadAssets({id,libraries:[],assetIndex:{id,sha1:hash(content),size:content.length,url:'https://test.invalid/assets'}});
  const relative=flag==='modern'?'assets/objects/'+media.slice(0,2)+'/'+media:'assets/virtual/legacy/sound/music.ogg';
  assert.equal(submitted[0].files[0].localPath,mcRoot+'/'+relative);
  assert.equal(Verifier.checkAssets(mcRoot,id).missing,1);
  const actual=putLocal(relative,'audio');
  assert.equal(Verifier.checkAssets(mcRoot,id).missing,0);
  fs.writeFileSync(actual,'truncated');assert.equal(Verifier.checkAssets(mcRoot,id).missing,1);fs.unlinkSync(actual);
}
assert.equal(Verifier.assetPath(mcRoot,true,'../outside',media),'');
assert.equal(Verifier.checkAssets(mcRoot,'../unsafe').indexExists,false);
pass('旧版两种索引与现代布局的真实下载落点和预检相同，截断及越界拒绝');
const forgeUtils=integrated('feature_core/src/main/ets/modloader/ForgeInstallerUtils.ets');
const launch=loader({commons:common,'./JdkManager':{},feature_core:{VersionFileVerifier:Verifier,VersionParser:Parser,
  ExportVersionResolver:integrated('feature_core/src/main/ets/export/ExportVersionResolver.ets').ExportVersionResolver,
  safeBaseName:maven.safeBaseName,isNewForgeVersion:forgeUtils.isNewForgeVersion}})('launch/src/main/ets/LaunchCoordinator.ets').LaunchCoordinator;
const Full=integrated('feature_core/src/main/ets/version/ForgeRepairTask.ets').ForgeRepairTask;
const Factory=methodClass('entry/src/main/ets/pages/Index.ets',['enqueueVersionRepair_'],{LaunchCoordinator:launch,ForgeRepairTask:Full,RepairTask:Repair});
const factory=Object.assign(new Factory(),{registry:{enqueue:async()=>{}},context:{filesDir:filesRoot}});
const originalForge={clientVersion:'1.20.1',arguments:{game:['--fml.forgeVersion','47.2.0','--fml.mcVersion','1.20.1']}};
const generated='libraries/net/minecraftforge/forge/1.20.1-47.2.0/forge-1.20.1-47.2.0-client.jar';
const route=ver=>factory.enqueueVersionRepair_(ver,mcRoot).owner;
for(const ver of ['1.20.1-forge-47.2.0','MyPack']){
  putLocal('versions/'+ver+'/'+ver+'.json',JSON.stringify({...originalForge,id:ver}));
  assert(route(ver) instanceof Full);
}
putLocal(generated,Buffer.from([80,75,3,4]));
assert(route('MyPack') instanceof Full);
const completeJar=fs.readFileSync(path.join(root,'entry/src/main/resources/rawfile/amcl-fabric-compat.jar'));
putLocal(generated,completeJar);assert(route('MyPack') instanceof Repair);
putLocal('versions/MyPack/MyPack.json',JSON.stringify({...originalForge,inheritsFrom:'1.20.1'}));
assert(route('MyPack') instanceof Full);
putLocal('versions/1.20.1-forge-47.2.0/1.20.1-forge-47.2.0.json',JSON.stringify({clientVersion:'1.20.1',libraries:[{name:'net.fabricmc:fabric-loader:0.17.0'}]}));
assert(route('1.20.1-forge-47.2.0') instanceof Repair);
putLocal('versions/Legacy/Legacy.json',JSON.stringify({libraries:[{name:'net.minecraftforge:forge:1.8.9-11.15.1.2318'}]}));
assert(route('Legacy') instanceof Repair);
pass('真实安装元数据驱动深修复，标准名、改名、截断、完整恢复、旧 FML 和伪装名一致');
{
  const subject=route('MyPack'), preserve=mcRoot+'/versions/.amcl-repair-MyPack', dest=mcRoot+'/versions/MyPack';
  putLocal('versions/.amcl-repair-MyPack/saves/world.dat','old-world');
  putLocal('versions/MyPack/saves/world.dat','current-world');
  assert.throws(()=>subject.recoverStranded_(preserve,dest),/冲突/);
  assert.equal(fs.readFileSync(preserve+'/saves/world.dat','utf8'),'old-world');
  assert.equal(fs.readFileSync(dest+'/saves/world.dat','utf8'),'current-world');
  fs.renameSync(dest+'/saves',dest+'/other-saves');subject.recoverStranded_(preserve,dest);
  assert.equal(fs.readFileSync(dest+'/saves/world.dat','utf8'),'old-world');
}
// 保护任一存档失败时，不能启动安装器，已经移走的项目须在 finally 恢复。
{
  const name='Guarded',meta='versions/'+name+'/'+name+'.json';
  putLocal(meta,JSON.stringify(originalForge));
  putLocal('versions/'+name+'/saves/seed','world');putLocal('versions/'+name+'/mods/demo','mod');
  putLocal(generated,Buffer.from([80,75,3,4]));
  const rename=io.renameSync;let installations=0,protectedCount=0;
  const controlled=loader({...extra,'./MavenUtils':maven,'../modloader/MavenUtils':maven,
    '../download/DownloadManager':{},'../download/SourceProber':extra['./SourceProber'],
    '@kit.CoreFileKit':{fileIo:{...io,rmdirSync:fs.rmdirSync,renameSync(a,b){
      if(b.includes('.amcl-repair-Guarded/') && ++protectedCount===2)throw Error('backup refused');
      return rename(a,b);
    }}},'../download/DownloadTask':{DownloadTask:class{constructor(){installations++;}}}});
  const Rebuild=controlled('feature_core/src/main/ets/version/ForgeRepairTask.ets').ForgeRepairTask;
  const task=new Rebuild(name,'1.20.1','47.2.0',mcRoot,filesRoot);
  await task.start();
  assert.equal(protectedCount,2);assert.equal(installations,0);assert.equal(task.view.state,U.UnifiedTaskState.ERROR);
  assert.match(task.view.errorMessage,/backup refused/);
  assert.equal(fs.readFileSync(mcRoot+'/versions/'+name+'/saves/seed','utf8'),'world');
  assert.equal(fs.readFileSync(mcRoot+'/versions/'+name+'/mods/demo','utf8'),'mod');
  assert.equal(fs.readFileSync(mcRoot+'/'+meta,'utf8'),JSON.stringify(originalForge));
}
pass('Forge 修复遇到同名存档保留双方，冲突解除可再次恢复');
{
  const Sheet=methodClass('entry/src/main/ets/components/PreLaunchCheckSheet.ets',['startRepairFlow'],{...U,DownloadTaskRegistry:Registry});
  const registry=new Registry(),id='repair:MyPack',old=adapter(id,deferred()),nextGate=deferred(),next=adapter(id,nextGate);
  let reclaim=false,rechecked=0,polls=0;
  old.view.state=U.UnifiedTaskState.ABORTED;old.purgeNativeOwner=()=>reclaim;
  registry.adapters_.set(id,old);registry.orderedIds_.push(id);Registry._instance=registry;
  const subject=Object.assign(new Sheet(),{version:'MyPack',mcDir:mcRoot,aborted:false,runAll(){rechecked++;},
    onStartRepair:()=>({owner:next,completion:registry.enqueue(next)}),
    async sleep(){polls++;if(polls===1){assert.equal(registry.getAdapter(id),old);assert.equal(rechecked,0);reclaim=true;}
      else if(registry.getAdapter(id)===next)nextGate.resolve();
      await new Promise(resolve=>setTimeout(resolve,55));assert(polls<70);}});
  await subject.startRepairFlow();assert.equal(rechecked,1);assert.equal(subject.repairError,'');
  subject.onStartRepair=()=>({owner:adapter(id,deferred()),completion:Promise.reject(Error('占用'))});
  await subject.startRepairFlow();assert.equal(subject.phase,'failed');assert.equal(subject.repairError,'占用');assert.equal(rechecked,1);
}
pass('旧任务仍在释放时不消费它的取消终态，新入队任务提交后只复验一次，拒绝单独反馈');
{
  const calls=[];
  class Partial extends DormantDownloader {
    setProgressCallback() {}
    async downloadLibraries(){calls.push('libraries');throw Error('invalid legacy JAR');}
    async downloadAssets(){calls.push('assets');return 'ok';}
  }
  const Task=loader({...extra,'../download/McDownloader':{McDownloader:Partial}})('feature_core/src/main/ets/version/RepairTask.ets').RepairTask;
  putLocal('versions/Partial/Partial.json',JSON.stringify({id:'Partial',libraries:[],assetIndex:{id:'legacy'}}));
  const task=new Task('Partial',mcRoot);await task.start();
  assert.deepEqual(calls,['libraries','assets']);assert.equal(task.view.state,U.UnifiedTaskState.ERROR);
  assert.equal(task.view.canRetry,true);assert.match(task.view.errorMessage,/依赖库/);
}
pass('普通修复仍继续补齐可用资产，坏库不再被部分成功掩盖');

const libRoot=slash(path.join(fixture,'libs'));fs.mkdirSync(libRoot+'/libraries/sample',{recursive:true});
const correct=Buffer.from('PK\x03\x04right'),wrong=Buffer.from('PK\x03\x04wrong');fs.writeFileSync(libRoot+'/libraries/sample/library.jar',wrong);
const version={id:'repair',libraries:[{name:'sample:library:1',downloads:{artifact:{path:'sample/library.jar',url:'https://example.invalid/lib',sha1:hash(correct),size:correct.length}}}]};
submitted=[];await new Mc(libRoot).downloadLibraries(version,true);assert.equal(submitted[0].files.length,1);assert.equal(submitted[0].shareFiles,true);
assert.equal(hash(fs.readFileSync(libRoot+'/libraries/sample/library.jar')),hash(wrong));pass('修复把损坏官方库送入真实校验计划，不提前删除旧文件');
const assetRoot=slash(path.join(fixture,'assets'));fs.mkdirSync(assetRoot+'/assets/indexes',{recursive:true});
const oldHash=hash('old!'),newHash=hash('new!');
const oldIndex=JSON.stringify({objects:{sound:{hash:oldHash,size:4}}}),newIndex=JSON.stringify({objects:{sound:{hash:newHash,size:4}}});
const indexFile=assetRoot+'/assets/indexes/shared.json';fs.writeFileSync(indexFile,oldIndex);
const assets=new Mc(assetRoot);let fetched=0;assets.httpGet=async()=>{fetched++;return newIndex;};submitted=[];
const assetVersion={id:'new',libraries:[],assetIndex:{id:'shared',url:'https://example.invalid/index',sha1:hash(newIndex),size:Buffer.byteLength(newIndex)}};
await assets.downloadAssets(assetVersion);assert.equal(fetched,1);assert.equal(submitted[0].files[0].check.sha1,newHash);
fs.writeFileSync(indexFile,'!'.repeat(newIndex.length));await assets.downloadAssets(assetVersion);await assets.downloadAssets(assetVersion);
assert.equal(fetched,2);assert.equal(fs.readFileSync(indexFile,'utf8'),newIndex);
assets.httpGet=async()=>oldIndex;fs.writeFileSync(indexFile,'!'.repeat(newIndex.length));await assert.rejects(assets.downloadAssets(assetVersion),/校验失败/);
assert.equal(fs.readFileSync(indexFile,'utf8'),'!'.repeat(newIndex.length));pass('错误哈希/坏 JSON 重取，正确缓存复用，所有坏源不激活');

// DS11：持久意图让重建对象复用 client 暂存，不同意图仍保持隔离；旧根不能恢复。
const coldA=new McTask('1.20.1',null,'','resume',mcRoot,filesRoot);
Sessions.saveMcInstallSession(filesRoot,coldA.getTask().installSession_);
const coldB=new McTask('1.20.1',null,'','resume',mcRoot,filesRoot);
const other=new McTask('1.20.2',null,'','another',mcRoot,filesRoot);
assert.equal(coldA.getTask().tempDir,coldB.getTask().tempDir);assert.notEqual(coldA.getTask().tempDir,other.getTask().tempDir);
assert.equal(Sessions.listMcInstallRecovery(filesRoot,mcRoot+'/other').length,0);
// 模拟 mkdir 后、owner marker 之前退出：只有空目录可以继续，旧 client 暂存必须保留到阶段执行。
fs.mkdirSync(mcRoot+'/versions/resume');fs.mkdirSync(coldA.getTask().tempDir,{recursive:true});
fs.writeFileSync(coldA.getTask().tempDir+'/client.amcl.part','partial');
beforePhases=()=>assert.equal(fs.readFileSync(coldB.getTask().tempDir+'/client.amcl.part','utf8'),'partial');
await coldB.start();beforePhases=undefined;assert.equal(coldB.view.state,U.UnifiedTaskState.DONE);
pass('冷启动重建复用持久暂存身份，其他版本与根隔离');

// DS10：失败必须 reject 且保留原因；重试使用新活动，页面只更新JDK展示，不重复开结账。
let ok=false;const activities=[];const inst={setDownloadCallback(cb){this.cb=cb;},requestCancel(){},isDownloading:()=>false,
  purgeNativeOwners:()=>true,getFailureReason:()=> '磁盘已满',async downloadAndInstall(){activities.push(this.activityId);return ok;}};
const Jdk=loader({commons:common,feature_core:{...U,DownloadTaskRegistry:{instance:()=>({notifyChange(){}})}},'./JdkManager':{},'./JdkInstaller':{}})('launch/src/main/ets/JdkInstallTask.ets').JdkInstallTask;
const jdk=new Jdk('21',{createInstaller:()=>inst},111);await assert.rejects(jdk.start(),/磁盘已满/);assert.equal(jdk.view.errorMessage,'磁盘已满');
jdk.view.startedAtMs=222;ok=true;await jdk.retry();assert.deepEqual(activities,[111,222]);
let begun=0,ended=0,refreshes=0;Object.assign(index,{registry:{listAll:()=>[jdk.view],getAdapter:()=>jdk},beginActivity_(){begun++;},addActivity_(){ended++;},updateJdkReadyState(){refreshes++;}});
index.syncStatusFromRegistry_();index.syncStatusFromRegistry_();assert.equal(begun,0);assert.equal(ended,0);assert.equal(refreshes,1);
pass('JDK 失败原因与新尝试活动身份完整传递');

// DS01：实际协调器加实际 DownloadManager 入口，Native 传输为可控批次边界。
const transportLoad=loader({commons:common,'@kit.AbilityKit':{}});
const DM=transportLoad('feature_core/src/main/ets/download/DownloadManager.ets');
const Shared=transportLoad('feature_core/src/main/ets/download/SharedDownloadCoordinator.ets').SharedDownloadCoordinator;

/**
 * 原生合同按属性存在性检查可选字段。检查生产快照的原始对象，不能经过 JSON 序列化，
 * 否则 undefined 会被抹去，重复漏掉真机已经发生的 maxConnections/摘要/大小错误。
 */
const optionalSpec={localPath:'/trusted/spec.jar',allowedRoot:'/trusted',urls:['https://example.invalid/spec.jar']};
const checkedJar={...optionalSpec,check:{requireJar:true}};
assert.equal(DM.copyDownloadFileSpec(checkedJar).check.requireJar,true);
assert.throws(()=>DM.compileDownloadFiles([optionalSpec,checkedJar]),/完整性/);

for(const check of [undefined,{}, {sha1:'a'.repeat(40)}, {size:0}, {sha1:undefined,size:undefined}]){
  const input={...optionalSpec,maxConnections:undefined,check};
  const copy=DM.copyDownloadFileSpec(input);
  assert.equal(Object.hasOwn(copy,'maxConnections'),false);
  assert.equal(Object.hasOwn(copy,'check'),check!==undefined);
  if(check!==undefined){assert.equal(Object.hasOwn(copy.check,'sha1'),check.sha1!==undefined);
    assert.equal(Object.hasOwn(copy.check,'size'),check.size!==undefined);}
  assert.notEqual(copy.urls,input.urls);
}
for(const value of [1,16,0,17,NaN]){
  const copy=DM.copyDownloadFileSpec({...optionalSpec,maxConnections:value});
  assert.equal(Object.hasOwn(copy,'maxConnections'),true);assert.ok(Object.is(copy.maxConnections,value));
}
// 提供的非法值必须留给 Native 拒绝，合法缺省才省略；不把 false/0 当“没提供”。
let capturedSpec;
const strictCoordinator=new Shared({async run(spec){capturedSpec=spec;
  for(const file of spec.files){assert.equal(Object.hasOwn(file,'maxConnections'),false);
    if(file.check){for(const key of ['sha1','size'])if(Object.hasOwn(file.check,key))assert.notEqual(file.check[key],undefined);}}
  const view=new DM.DownloadTaskView();view.taskId=777;view.success=true;view.finished=true;
  view.filesTotal=view.filesDone=spec.files.length;return view;},cancel:()=>true,purge:()=>true});
await strictCoordinator.run({name:'optional-fields',activityId:0,files:[{...optionalSpec,check:{sha1:undefined,size:4}}]});
assert.equal(capturedSpec.files[0].check.size,4);assert.equal(Object.hasOwn(capturedSpec.files[0].check,'sha1'),false);
// 实际 DownloadManager 的 create/register/start 事务也调用同一复制规则；边界后立即
// 注入可识别错误，证明规格真正抵达 createTask，同时不启动任何模拟传输/定时进度。
let nativeBoundarySpec;
DM.setDownloadNativeEngine({createTask(spec){nativeBoundarySpec=spec;throw new Error('captured native boundary');}});
const boundaryManager=new DM.DownloadManager();boundaryManager.caBundleInitialized_=true;
await assert.rejects(boundaryManager.createAndWait({name:'plain-archive',files:[{
  ...optionalSpec,maxConnections:undefined,check:{sha1:undefined,size:0},
}]}),/captured native boundary/);
assert.equal(Object.hasOwn(nativeBoundarySpec.files[0],'maxConnections'),false);
assert.equal(Object.hasOwn(nativeBoundarySpec.files[0].check,'sha1'),false);
assert.equal(nativeBoundarySpec.files[0].check.size,0);DM.setDownloadNativeEngine(null);
pass('shared/native file snapshots preserve omitted optional properties and retain explicitly invalid values');
const jobs=[];let cancellations=0;
const backend={run(spec,progress){const gate=deferred(),view=new DM.DownloadTaskView();view.taskId=jobs.length+1;view.filesTotal=spec.files.length;
  for(const file of spec.files)assert.equal(Object.hasOwn(file,'maxConnections'),false,'普通库不应产生显式undefined连接参数');
  const job={spec,view,gate,progress};jobs.push(job);progress(view);return gate.promise;},
  cancel(id){cancellations++;const job=jobs[id-1];job.view.aborted=true;job.gate.reject(new Error('已取消'));return true;},purge:()=>true};
const manager=new DM.DownloadManager();manager.shared_=new Shared(backend);
const sharedFile=name=>({localPath:'/trusted/'+name,allowedRoot:'/trusted',urls:['https://example.invalid/'+name],check:{sha1:'a'.repeat(40),size:4}});
let va,vb;const first=manager.createAndWait({name:'a',shareFiles:true,files:[sharedFile('same'),sharedFile('own')]},v=>{va=v;});
const firstResult=first.catch(e=>e);const second=manager.createAndWait({name:'b',shareFiles:true,files:[sharedFile('same')]},v=>{vb=v;});
assert.equal(jobs.length,1);assert.notEqual(va.taskId,vb.taskId);
await assert.rejects(manager.createAndWait({name:'authorized-shared',shareFiles:true,files:[{
  ...sharedFile('authorized'),bearerToken:'fixture-only',authorizedPolicy:{singleUse:true,maxHttpAttempts:1,
    validForNewRequestMs:1000,maxBytes:4}}]}),/受限授权/);
await assert.rejects(manager.createAndWait({name:'different-hard-limit',shareFiles:true,
  files:[{...sharedFile('same'),maxConnections:1}]}),/不兼容/);
assert.equal(jobs.length,1,'拒绝权限/硬约束冲突前不能登记新批次');
jobs[0].view.speedBps=100;jobs[0].view.currentFile='own';jobs[0].view.currentFiles=['own'];jobs[0].progress(jobs[0].view);
assert.equal(vb.progressEstimated,true);assert.equal(vb.physicalSpeedBps,100);assert.equal(vb.speedBps,50);
assert.equal(vb.currentFile,'','子集不能借用其他消费者的当前文件名');
await assert.rejects(manager.createAndWait({name:'conflict',shareFiles:true,files:[{...sharedFile('same'),check:{sha1:'b'.repeat(40),size:4}}]}),/不兼容/);
manager.cancel(va.taskId);await firstResult;assert.equal(cancellations,0);assert.equal(manager.purgeTask(va.taskId),true);
jobs[0].view.success=true;jobs[0].view.filesDone=2;jobs[0].view.finished=true;jobs[0].gate.resolve(jobs[0].view);
await second;assert.equal(vb.success,true);assert.equal(vb.filesTotal,1);assert.equal(manager.purgeTask(vb.taskId),true);
pass('同内容批次复用、身份冲突拒绝、单订阅取消不影响其他消费者');
let vc;const last=manager.createAndWait({name:'last',shareFiles:true,files:[sharedFile('last')]},v=>{vc=v;});
const lastResult=assert.rejects(last,/已取消/);manager.cancel(vc.taskId);await lastResult;assert.equal(cancellations,1);assert.equal(manager.purgeTask(vc.taskId),true);
pass('最后订阅者取消实际 Native 批次并收敛');
const failed=manager.createAndWait({name:'mixed',shareFiles:true,files:[sharedFile('good'),sharedFile('bad')]});
const failedResult=assert.rejects(failed,/bad/);const good=manager.createAndWait({name:'only-good',shareFiles:true,files:[sharedFile('good')]});
// 与 LoaderDownload::settleFile_ 的实际契约一致：filesDone 包含成功和失败两个终结文件。
const mixed=jobs[2];mixed.view.finished=true;mixed.view.filesDone=2;mixed.view.failedFiles=[{localPath:'/trusted/bad',basename:'bad',triedUrls:[],lastError:{message:'bad'}}];
mixed.gate.reject(new Error('bad'));await failedResult;assert.equal((await good).success,true);
pass('共享批次中其他文件失败不污染成功文件的消费者');
// Maven 只 await 结果，没有 adapter 主动清理。终态下一事件轮回收，错误的同步
// Promise 消费仍能读到快照；取消其他订阅者的隔离行为已在上面沿相同实现验证。
let transientId;const transient=manager.createAndWait({name:'detail-before-release',shareFiles:true,files:[sharedFile('detail')]},v=>{transientId=v.taskId;});
const detailResult=transient.catch(()=>assert.ok(manager.getTask(transientId)?.finished));
jobs[3].view.finished=true;jobs[3].view.errorMessage='detail';jobs[3].gate.reject(new Error('detail'));await detailResult;
let nextNative=100;
const unattended=new Shared({async run(spec,progress){const view=new DM.DownloadTaskView();view.taskId=nextNative++;view.success=true;view.finished=true;
  view.filesTotal=view.filesDone=spec.files.length;progress(view);return view;},cancel:()=>true,purge:()=>true});
for(let i=0;i<100;i++)await unattended.run({name:'maven:'+i,files:[sharedFile('maven-'+i)]});
await new Promise(resolve=>setTimeout(resolve,10));
assert.equal(unattended.requests_.size,0);assert.equal(manager.getTask(transientId),null);
pass('仅消费 Promise 的调用方自动释放终态记录，当前错误详情链保持可读');
for(const name of await runDownloadManagerSessionRegression())pass('Manager session: '+name);
for(const name of await runDownloadSourceLifecycleRegression())pass('Source lifecycle: '+name);
await runParallelInstallRegression({phaseApi,Shared,DM,McTask,RealMc,mcRoot,putLocal,hash,submitted,pass});
for(const name of await runSharedOwnerReleaseRegression(DM))pass('Shared release: '+name);
for(const name of await runBusinessOwnerReleaseRegression())pass('Business owner: '+name);
// normal/CI 既有下载门禁串行执行进程生存期专项；两个专项各自装配独立的真实生产模块
// 与 Native/平台边缘，不复用本文件的 Manager/Registry 单例。任何导入/断言失败都会
// 阻断本入口；各自输出 14/11 组结果，原 DS 核心 cases 的 52 组口径保持不变。
await import('./test-process-activity-coordinator.mjs');
await import('./test-download-process-lifetime.mjs');
const resultRoot=resolveWorkspacePath('run','download-system');
fs.mkdirSync(resultRoot,{recursive:true});
const receipt=fs.mkdtempSync(path.join(resultRoot,'run-'));
fs.writeFileSync(path.join(receipt,'results.json'),JSON.stringify({checkedAt:new Date().toISOString(),cases},null,2));
console.log('Download system regression passed: '+cases.length+' groups; evidence '+receipt);
