/**
 * 整合包专项回归：执行生产清单、安装器、任务、收据、目录策略及 Registry。
 * 网络/基础版本构建/平台解压为可控边界；真实文件只写工作区临时夹具，绝不操作用户实例。
 * 正常、取消、收据故障、重启恢复和补齐均沿同一生产链运行，不复制产品安装算法。
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import vm from 'node:vm';
import {loader,root,ts,fileIo,productionPathPolicy} from './mod-install-test-runtime.mjs';
import {resolveWorkspacePath} from './lib/workspace-paths.mjs';
import {createHostTestScope} from './lib/host-test-lifecycle.mjs';


// 小型汇总留在独占运行根；大体积游戏/安装夹具只属于本次 scope，成功后按所有权回收。
// 失败或 AMCL_KEEP_TEST_OUTPUT=1 时复用现有生命周期的保现场语义，不清理历史运行根。
const reportParent=resolveWorkspacePath('run','modpack-regression');fs.mkdirSync(reportParent,{recursive:true});
const reportRoot=fs.mkdtempSync(path.join(reportParent,'run-'));
const scope=createHostTestScope('fixtures-',{parent:reportRoot,automatic:false});
const fixture=scope.directory;
const cases=[];
let failure;
try {
const slash=p=>p.replaceAll('\\','/');
const digest=(data,algorithm='sha1')=>crypto.createHash(algorithm).update(data).digest('hex');
const log={info(){},warn(){},error(){},debug(){}};
class ActivityLogger {constructor(id){this.value=id;}id(){return this.value;}info(){}warn(){}}
const passed=(name)=>{cases.push(name);console.log('PASS: '+name);};

/** 生产删除函数的宿主替代先验证绝对路径边界；不借测试之名扩大递归删除范围。 */
let removeFault='';
function remove(dir){const p=path.resolve(dir);assert.ok(p.startsWith(path.resolve(fixture)+path.sep));
  if(p===removeFault)throw new Error('injected removal failure');
  fs.rmSync(p,{recursive:true,force:true});}
function mkdir(dir){fs.mkdirSync(dir,{recursive:true});}
let receiptFault=false;
const io={...fileIo,mkdirSync:(p,recursive=false)=>fs.mkdirSync(p,{recursive}),copyFile:fs.promises.copyFile,rmdirSync:fs.rmdirSync,
  lstatSync(p){const stat=fs.lstatSync(p); return Object.assign(stat,{ctime:stat.ctimeMs});},
  // Windows 不支持目录 fsync；只替换该平台边界，普通文件依然执行真实刷盘。
  fsyncSync(fd){if(!fs.fstatSync(fd).isDirectory())fs.fsyncSync(fd);},
  openSync(p,flags){if(receiptFault&&p.endsWith('.amcl-modpack.json.writing'))throw new Error('injected receipt disk full');return fileIo.openSync(p,flags);}};
const common={AppLogger:log,ActivityLogger,LOG_DOMAIN_DOWNLOAD:0,ensureDirSync:mkdir,removeDirRecursive:remove};
const coreLoad=loader({'@kit.CoreFileKit':{fileIo:io},commons:common});
// 与平板一致使用生产建目录逻辑。直接用 Node 的递归 mkdir 会掩盖两次 stat 间的竞争。
common.ensureDirSync=coreLoad('commons/src/main/ets/utils/FileUtils.ets').ensureDirSync;
const U=coreLoad('feature_core/src/main/ets/download/UnifiedDownloadTask.ets');
const Lease=coreLoad('feature_core/src/main/ets/version/VersionInstallLease.ets');
const Paths=coreLoad('commons/src/main/ets/utils/InstancePaths.ets');
const Registry=coreLoad('feature_core/src/main/ets/download/DownloadTaskRegistry.ets').DownloadTaskRegistry;
const {ProcessActivityCoordinator}=coreLoad('feature_core/src/main/ets/download/ProcessActivityCoordinator.ets');
const registry=new Registry();registry.maxConcurrent=1;
let archiveManifest;
let archiveFormat='modrinth';
let overrides={};
let downloaded=[];
let baseBuilds=0;
let extracts=0;
let nextTask=1;
let afterBase;
let failures=new Set();
let pendingDownload;
let onDownloadEntered;
const cancelled=new Set();
const bodies=new Map();
const archiveBytes=Buffer.from('controlled archive bytes');
const worldArchiveBytes=Buffer.from('controlled world zip');

/** 故障下载不会生成目标，成功下载写入来源样本原字节；收到取消后必须结束在途 Promise。 */
const dm={purgeTask:()=>true,cancel:id=>{cancelled.add(id);pendingDownload?.resolve();return true;},
  async createAndWait(spec,progress){
    const id=nextTask++;downloaded.push(spec);
    const view={taskId:id,bytesTotal:100,bytesDone:0,speedBps:1,etaSeconds:1,filesDone:0,filesTotal:spec.files.length,failedFiles:[]};
    progress?.(view);
    if(pendingDownload&&spec.name.startsWith('modpack-files:')){onDownloadEntered?.();await pendingDownload.promise;}
    if(cancelled.has(id))throw new Error('已取消');
    for(const file of spec.files){
      if(failures.has(path.basename(file.localPath))){view.failedFiles.push({localPath:file.localPath,basename:path.basename(file.localPath),lastError:{message:'fixture unavailable'}});continue;}
      mkdir(path.dirname(file.localPath));
      fs.writeFileSync(file.localPath,spec.name.startsWith('modpack-archive:')?archiveBytes:(bodies.get(file.urls[0])??Buffer.from('fixture bytes')));
      view.filesDone++;
    }
    view.bytesDone=view.bytesTotal;progress?.(view);
    if(view.failedFiles.length)throw new Error('fixture unavailable');return view;
  }};
class Base {
  constructor(game,loader,version,name,mc,files,owner){Object.assign(this,{name,mc,owner,view:{}});}
  async start(){baseBuilds++;const release=Lease.claimVersionInstall(this.mc,this.name,this.owner);try{
    const dir=this.mc+'/versions/'+this.name;mkdir(dir);fs.writeFileSync(dir+'/'+this.name+'.jar',Buffer.alloc(1048600));fs.writeFileSync(dir+'/'+this.name+'.json','{}');
    afterBase?.(dir);
    this.onProgress?.({currentLabel:'base',progress:100,filesDone:1,filesTotal:1,bytesDone:1,bytesTotal:1,speedBps:0,etaSeconds:0});
  }finally{release();}}
  async cancel(){}purgeNativeOwner(){return true;}
}
const phases=loader({commons:common})('feature_core/src/main/ets/download/PhaseRunner.ets');
const core={...phases,...productionPathPolicy(),...U,...Lease,DownloadManager:{instance:()=>dm},McVersionTask:Base,
  isSupportedInstallerLoader:()=>true,
  DownloadTaskRegistry:{instance:()=>registry},getDownloadTaskRegistry:()=>registry,ProcessActivityCoordinator,
  computeFileSha1:async p=>digest(fs.readFileSync(p)),computeFileSha512:async p=>digest(fs.readFileSync(p),'sha512'),
  ModLoaderType:{FABRIC:'fabric',FORGE:'forge',NEOFORGE:'neoforge',QUILT:'quilt'},
  async decompressFile(archive,dest){extracts++;mkdir(dest);
    // 平台解压边界的地图样本；目录选择、level.dat判据与发布仍执行生产安装器。
    if(fs.readFileSync(archive).equals(worldArchiveBytes)){mkdir(dest+'/world');fs.writeFileSync(dest+'/world/level.dat','world data');return;}
    fs.writeFileSync(dest+'/'+(archiveFormat==='modrinth'?'modrinth.index.json':'manifest.json'),JSON.stringify(archiveManifest));
    for(const [rel,body]of Object.entries(overrides)){mkdir(path.dirname(dest+'/'+rel));fs.writeFileSync(dest+'/'+rel,body);}}};
// 这些生命周期用例原本就隔离平台解压；包装发现另由真实ZIP专项覆盖。
// 保持这个边界显式，避免用伪ZIP字节去冒充生产中央目录预检。
const controlledPackage={preflightModpackArchive(){},async discoverModpackPackages(){return [
  {id:'controlled-root',kind:archiveFormat,root:'extracted',title:'Controlled archive',archiveChain:[]}];}};
const load=loader({feature_core:core,commons:common,'@kit.CoreFileKit':{fileIo:io,hash:{async hash(p,algorithm){return digest(fs.readFileSync(p),algorithm);}}},'./ModpackPackage':controlledPackage,
  // 宿主只替代 TaskPool 提交边界，交付判定和缓存清理仍执行工作线程的真实业务入口。
  './ModpackRecoveryTasks':{
    async readModpackRecoveryKind(filesDir,id){return I.inspectModpackRecovery(filesDir,id);},
    async cleanupModpackRecoveryWork(filesDir,id){return Sessions.cleanupDismissedModpackWork(filesDir,id);},
  }});
const M=load('mods/src/main/ets/ModpackManifest.ets');
const I=load('mods/src/main/ets/ModpackInstaller.ets');
const {ModpackInstallTask:Task,abandonModpackRecovery,reopenModpackRepair}=load('mods/src/main/ets/ModpackInstallTask.ets');
const Sessions=load('mods/src/main/ets/ModpackInstallSession.ets');
const Snapshot=load('mods/src/main/ets/ModpackSnapshot.ets');
const Types=load('mods/src/main/ets/ModTypes.ets');
const mrFile=(name,env='required',body='content '+name)=>{const data=Buffer.from(body),url='https://example.invalid/'+name;bodies.set(url,data);
  return {path:'mods/'+name,env:{client:env},hashes:{sha1:digest(data),sha512:digest(data,'sha512')},fileSize:data.length,downloads:[url]};};
const mr=(name,files=[])=>({formatVersion:1,game:'minecraft',name,versionId:'1',dependencies:{minecraft:'1.20.1','fabric-loader':'0.16.0'},files});
function request(name){const dir=slash(path.join(fixture,name));mkdir(dir);const archivePath=dir+'/input.zip';fs.writeFileSync(archivePath,archiveBytes);
  return {archivePath,mcDir:dir+'/mc',filesDir:dir+'/files',existingVersions:[],sessionId:Lease.newVersionInstallOwner()};}
const turn=()=>new Promise(resolve=>setImmediate(resolve));
function deferred(){let resolve;const promise=new Promise(r=>resolve=r);return {promise,resolve};}

// 以真实文字与阶段事实区分缓慢下载、完全停滞和最终提交。单调时长使用宿主受控事件驱动。
{
  let clock=100000;
  const {ModpackStages}=loader({feature_core:core},{Date:{now:()=>clock}})('mods/src/main/ets/ModpackStages.ets');
  const v=new U.UnifiedTaskView(),model=new ModpackStages(v);
  const sample={phase:'pack',message:'归档',current:0,total:1,bytesDone:100,bytesTotal:1000,speedBps:0,etaSeconds:-1,innerProgress:.1};
  model.begin(false);model.update(sample);clock+=6200;model.update(sample);
  assert.match(v.currentLabel,/已等待 6 秒/);
  model.update({...sample,phase:'plan',plan:['files','activate','overrides','commit']});
  const file={...sample,phase:'files',current:76,total:77,bytesDone:1374357,bytesTotal:2023375,
    sample:{phase:'files',fileName:'visible.jar',progress:1,status:'running'}};
  model.update(file);assert.doesNotMatch(v.currentLabel,/已等待/);assert.match(v.currentLabel,/剩余 1 个文件.*还需.*visible.jar/);
  assert.equal(v.progress,98);
  clock+=7000;model.update(file);assert.match(v.currentLabel,/已等待 7 秒/);
  model.update({...file,bytesDone:file.bytesDone+1});assert.doesNotMatch(v.currentLabel,/已等待/);
  model.update({...file,sample:{...file.sample,fileName:'https://host/private?key=abc'}});
  assert.doesNotMatch(v.currentLabel,/private|host|https/);
  model.update({...file,sample:{...file.sample,status:'done'}});assert.equal(v.stages.find(x=>x.phase==='files').currentFile,'');
  model.update({...sample,phase:'commit',message:'正在保存实例信息',contentFiles:77,contentBytes:2023375});
  assert.equal(v.progress,99);assert.match(v.currentLabel,/保存/);model.finish('done');assert.equal(v.progress,100);
  passed('real progress distinguishes a stalled suffix, continuing bytes, safe basename and final receipt');
}

// 真正的父任务、两个 PhaseRunner、McVersionTask、DownloadTask、统一阶段对象和 Registry 一起执行。
// 仅用受控的叶阶段替代公网和安装器。把 client 卡在中途，证明包内容可以先准备且必须等基础版本后交付。
{
  const {CancelledError}=loader()('commons/src/main/ets/common/Errors.ets');
  const leafEntered=deferred(),releaseLeaf=deferred(),contentEntered=deferred();
  let baseComplete=false,delayReached=false;
  const events=[];
  const commonBase={...common,CancelledError,LogTags:{SVC_DOWNLOAD_TASK:'DownloadTask'},formatSpeed:n=>String(n),
    isVersionInstalled:()=>false,removeVersionInstallCommit(){},writeVersionInstallCommit(){baseComplete=true;}};
  class McBoundary {activityId=0;cancel(){}purgeNativeOwners(){return true;}getActiveTaskId(){return 0;}}
  const deps={commons:commonBase,'@kit.CoreFileKit':{fileIo:io},'../download/McDownloader':{McDownloader:McBoundary},
    '../modloader/ModLoaderManager':{ModLoaderManager:class{}},'../modloader/MavenUtils':productionPathPolicy(),
    '../download/DownloadTaskRegistry':{DownloadTaskRegistry:{instance:()=>registry}},'../version/VersionInstallLease':Lease};
  for(const [label,key] of Object.entries({Prepare:'prepare',Client:'client',Libraries:'libraries',Assets:'assets',Modloader:'modloader',Merge:'merge'})){
    deps['./phases/'+label+'Phase']={[label+'Phase']:class{
      name=key;weight=1;
      async run(ctx,report){
        events.push(key);if(key==='client'){
          report({phase:key,progress:.5,current:5,total:10,bytesDone:5,bytesTotal:10,speedBps:20,message:'client.jar'});
          leafEntered.resolve();await releaseLeaf.promise;
          report({phase:key,progress:1,current:10,total:10,bytesDone:10,bytesTotal:10,verifiedBytes:10,verifiedFiles:1,speedBps:0,message:'client.jar'});
        } else if(key==='merge'){
          const dir=ctx.mcDir+'/versions/'+ctx.versionName;
          fs.writeFileSync(dir+'/'+ctx.versionName+'.jar','0123456789');fs.writeFileSync(dir+'/'+ctx.versionName+'.json','{}');
        }
      }
    }};
  }
  const real=loader(deps);
  const RealMc=real('feature_core/src/main/ets/version/McVersionTask.ets').McVersionTask;
  const oldBase=core.McVersionTask;core.McVersionTask=RealMc;
  archiveFormat='modrinth';archiveManifest=mr('Parallel',[mrFile('p.jar'),mrFile('disabled.jar','optional')]);
  overrides={'overrides/config/a.cfg':'A','client-overrides/config/a.cfg':'FINAL'};
  const here={...request('parallel-real'),versionName:'Parallel',title:'Parallel',requireConfirmation:false};
  const install=new Task(here);
  const stop=deferred();pendingDownload=stop;onDownloadEntered=()=>{delayReached=true;contentEntered.resolve();};
  const action=registry.enqueue(install);const barrier=Promise.all([leafEntered.promise,contentEntered.promise]);
  let timer;
  try{
    await Promise.race([barrier,action.then(()=>{throw Error('installation finished before both branches');}),
      new Promise((_,fail)=>{timer=setTimeout(()=>fail(Error('content unexpectedly waits for client')),4500);})]);
    assert.equal(registry.runningIds_.length,1);assert.equal(delayReached,true);assert.equal(baseComplete,false);
    const model=install.view;
    assert(model.stages.some(r=>r.phase==='client'&&r.status==='running'&&r.current===5));
    assert(model.stages.some(r=>r.phase==='files'&&r.status==='running'));
    assert(model.stages.some(r=>r.phase==='activate'&&r.status==='pending'));
    assert.equal(model.speedBps,21);assert.equal(model.etaSeconds,-1);
    const target=here.mcDir+'/versions/Parallel';
    stop.resolve();await turn();await turn();
    assert(!fs.existsSync(target+'/mods/p.jar'));assert(!fs.existsSync(target+'/.amcl-modpack.json'));
    assert(!events.includes('merge'));assert.ok(model.progress<100);
    releaseLeaf.resolve();await action;await turn();
    assert(baseComplete);assert.equal(model.state,'done');assert.equal(model.progress,100);
    assert.equal(model.filesDone,3);assert.equal(model.verifiedFiles,3);
    assert.equal(model.verifiedBytes,10+Buffer.byteLength('content p.jar')+5);assert.equal(model.bytesDone,model.verifiedBytes);
    assert.equal(model.plannedBytes,model.bytesDone);assert.equal(model.speedBps,0);
    assert.equal(fs.readFileSync(target+'/config/a.cfg','utf8'),'FINAL');
    assert(!fs.existsSync(target+'/mods/disabled.jar'));
    assert(model.stages.every(row=>row.status==='done'));assert.equal(model.stages.filter(row=>row.phase==='client').length,1);
    passed('real nested version plan overlaps content and publishes only after both, counting base and final overlay exactly once');
  }finally{
    clearTimeout(timer);stop.resolve();releaseLeaf.resolve();await action.catch(()=>{});core.McVersionTask=oldBase;
    pendingDownload=undefined;onDownloadEntered=undefined;overrides={};downloaded=[];baseBuilds=0;extracts=0;registry.remove(install.view.id);
  }
}

// 格式/路径/必需文件观察必须保留；服务端专用与用户没选的 optional 则不是缺失。
assert.throws(()=>M.parseModrinthIndex(JSON.stringify({...mr('bad'),formatVersion:999})),/不支持/);
assert.throws(()=>M.parseModrinthIndex(JSON.stringify({...mr('bad'),game:'other'})),/不支持/);
assert.throws(()=>M.parseCurseForgeManifest(JSON.stringify({minecraft:{version:'1.20.1'},files:[]})),/不支持/);
const badFile={...mrFile('bad.jar'),path:'../outside.jar'};
assert.equal(M.parseModrinthIndex(JSON.stringify(mr('bad',[badFile]))).plan.problems.length,1);
passed('unsupported formats rejected and invalid required paths remain structured problems');

// 来源限制必须真正到达生产 Native 规格，不能仅断言新 URL helper 的实现。
// 先经真实任务准备并暂停，随后模拟进程重启，消费带旧镜像候选的持久清单继续安装。
const strictOfficial='https://cdn.modrinth.com/data/strict/versions/1/strict.jar?sig=A%2Bb';
const strictMirror='https://mod.mcimirror.top/data/strict/versions/1/strict.jar?sig=A%2Bb';
const strictBody=Buffer.from('strict official file');bodies.set(strictOfficial,strictBody);
const strictRequired=mrFile('strict.jar','required',strictBody.toString());strictRequired.downloads=[strictOfficial];
archiveManifest=mr('Strict Sources',[strictRequired,mrFile('strict-optional.jar','optional')]);overrides={};
const strictReq={...request('strict-sources'),officialFilesOnly:true,versionName:'Strict Sources',
  archivePath:undefined,archiveUrl:'https://mod.mcimirror.top/data/pack/versions/1/pack.mrpack',
  archiveMirrors:['https://cdn.modrinth.com/data/pack/versions/1/pack.mrpack']};
const strictStart=downloaded.length;
const strictTask=new Task({...strictReq,title:'Strict Sources'});await registry.enqueue(strictTask);await turn();
assert.equal(strictTask.view.requiresConfirmation,true);
assert.deepEqual(Array.from(downloaded[strictStart].files[0].urls),['https://cdn.modrinth.com/data/pack/versions/1/pack.mrpack']);
let strictSession=strictTask.getSession();assert.equal(strictSession.officialFilesOnly,true);
// 旧会话已解析且停在确认页时，收紧来源必须在提前返回前刷盘；下一进程使用自动档
// 仍应读到严格意图，不以“后来真的开始下载时才会保存”作为恢复保障。
const legacyStrict=Sessions.loadModpackSession(strictReq.filesDir,strictReq.sessionId);
legacyStrict.officialFilesOnly=false;Sessions.saveModpackSession(strictReq.filesDir,legacyStrict);
await new I.ModpackInstaller().prepare({...strictReq,officialFilesOnly:true});
const afterColdAuto=await new I.ModpackInstaller().prepare({...strictReq,officialFilesOnly:false});
assert.equal(afterColdAuto.officialFilesOnly,true);
assert.equal(Sessions.loadModpackSession(strictReq.filesDir,strictReq.sessionId).officialFilesOnly,true);
strictSession.plan.files[0].urls=[strictMirror,strictOfficial];
Sessions.saveModpackSession(strictReq.filesDir,strictSession);strictTask.confirmSelection();
await new I.ModpackInstaller().installFromArchive({...strictReq,officialFilesOnly:false});
const strictContent=downloaded.slice(strictStart).find(spec=>spec.name.startsWith('modpack-files:'));
assert.deepEqual(Array.from(strictContent.files[0].urls),[strictOfficial]);
assert.equal(fs.readFileSync(strictReq.mcDir+'/versions/Strict Sources/mods/strict.jar','utf8'),strictBody.toString());
assert.equal(Sessions.loadModpackSession(strictReq.filesDir,strictReq.sessionId).officialFilesOnly,true);
passed('official archive and restarted manifest submit no MCIM candidate, preserve signed query and persist the stronger choice');
baseBuilds=0;

// mrpack 已声明精确目标，世界里的数据包 ZIP 和普通资源包相同，不能推断为新地图。
const nestedZip={...mrFile('Example.zip','required','datapack'),path:'saves/World/datapacks/Example.zip'};
archiveManifest=mr('Pack',[nestedZip,mrFile('required.jar'),mrFile('optional.jar','optional'),mrFile('server.jar','unsupported')]);
overrides={'overrides/config/pack.cfg':'base','client-overrides/config/pack.cfg':'client','overrides/scripts/demo.zs':'script'};
let req={...request('confirm'),versionName:'My Pack'};let task=new Task({...req,title:'Pack'});const identity=task.view.id;
await registry.enqueue(task);await turn();assert.equal(task.view.requiresConfirmation,true);assert.equal(baseBuilds,0);
assert.equal(registry.runningIds_.length,0,'确认阶段必须归还唯一调度槽');
assert.equal(task.view.canCancel,true);assert.equal(task.view.canResume,false);
assert.equal(Sessions.listModpackRecovery(req.filesDir).length,1);
assert.deepEqual(Sessions.listModpackRecoveryPreview(req.filesDir,()=>false),Sessions.listModpackRecovery(req.filesDir));
task.setOptionalSelected(task.optionalFiles()[0],true);task.confirmSelection();await registry.resume(identity);await turn();
let session=task.getSession(),dir=req.mcDir+'/versions/My Pack';
assert.equal(fs.readFileSync(dir+'/'+nestedZip.path,'utf8'),'datapack');
assert.ok(!fs.existsSync(dir+'/saves/Example/level.dat'));
assert.equal(task.view.state,U.UnifiedTaskState.DONE);assert.ok(fs.existsSync(dir+'/mods/required.jar'));
assert.equal(session.plan.name,'Pack','自定义实例名不能覆盖包作者的清单名');
assert.equal(session.requestedVersionName,'My Pack');
assert.ok(fs.existsSync(dir+'/mods/optional.jar'));assert.ok(!fs.existsSync(dir+'/mods/server.jar'));
assert.equal(fs.readFileSync(dir+'/config/pack.cfg','utf8'),'client');assert.equal(fs.readFileSync(dir+'/scripts/demo.zs','utf8'),'script');
assert.equal(fs.existsSync(dir+'/'+Paths.MODPACK_PENDING_FILE),false);
assert.equal(Snapshot.readModpackSnapshot(dir).schemaVersion,2);
assert.equal(Sessions.listModpackRecovery(req.filesDir).length,0);
assert.equal(Sessions.listModpackRecoveryPreview(req.filesDir,()=>false).length,0);
assert.equal(fs.existsSync(Sessions.modpackWorkDir(req.filesDir,session.id)+'/archive.zip'),false);
assert.equal(fs.existsSync(Sessions.modpackWorkDir(req.filesDir,session.id)+'/extracted'),false);
assert.ok(fs.existsSync(Sessions.modpackWorkDir(req.filesDir,session.id)+'/session.json'));
passed('real Registry releases confirmation slot, preserves explicit optional choice and client override order');


// 模拟“收据与 complete 已刷盘，但进程在移除 pending 之前退出”的窄窗口。
Sessions.writeModpackJsonAtomic(dir+'/'+Paths.MODPACK_PENDING_FILE,{id:session.id});
assert.equal(Sessions.listModpackRecovery(req.filesDir).length,1);
assert.equal(Sessions.listModpackRecoveryPreview(req.filesDir,()=>false).length,1);
await new I.ModpackInstaller().installFromArchive({...req,sessionId:session.id});
assert.equal(Paths.hasPendingModpackInstall(dir),false);assert.equal(Sessions.listModpackRecovery(req.filesDir).length,0);
assert.equal(Sessions.listModpackRecoveryPreview(req.filesDir,()=>false).length,0);
passed('restart recovers the committed-receipt/pending-removal crash window without hidden unlaunchable instances');

// 全局隔离关闭也使用实例根；普通版本仍保持共享目录，旧整合包收据继续兼容。
assert.equal(Paths.resolveInstanceGameDir(req.mcDir,'My Pack',false),dir);
assert.equal(Types.resourceKindToInstallDir(Types.ResourceKind.MOD,req.mcDir,'My Pack',false),dir+'/mods');
assert.equal(Paths.resolveInstanceGameDir(req.mcDir,'ordinary',false),req.mcDir);
const Flow=coreLoad('feature_core/src/main/ets/download/phases/DownloadFlowState.ets').DownloadFlowState;
assert.notEqual(new Flow('a',null,'','a',req.mcDir,req.filesDir).tempDir,new Flow('b',null,'','b',req.mcDir,req.filesDir).tempDir);
let release=Lease.claimVersionInstall(req.mcDir,'Busy','first');assert.throws(()=>Lease.claimVersionInstall(req.mcDir,'Busy','second'),/另一项/);
let nested=Lease.claimVersionInstall(req.mcDir,'Busy','first');nested();release();Lease.claimVersionInstall(req.mcDir,'Busy','second')();
passed('instance directory and resource consumers agree; download roots and cross-category ownership are isolated');

// 普通/整合包共享实际 processor 槽，失败和等待期间的取消都不能阻塞后继。
const processorGate=deferred(),processorOrder=[];
const firstProcessor=Lease.withInstallerProcessorLock(async()=>{processorOrder.push('first');await processorGate.promise;throw new Error('fixture processor failure');}).catch(e=>e);
let cancelQueued=true;
const nextProcessor=Lease.withInstallerProcessorLock(async()=>{if(cancelQueued)throw new Error('cancelled before native');processorOrder.push('second');}).catch(e=>e);
await turn();assert.deepEqual(processorOrder,['first']);processorGate.resolve();await Promise.all([firstProcessor,nextProcessor]);
await Lease.withInstallerProcessorLock(async()=>{processorOrder.push('third');});assert.deepEqual(processorOrder,['first','third']);
passed('shared installer processor queue serializes native work and releases on failure or queued cancellation');

// 归档已可解压也必须验证来源哈希；错误在任何解压/版本创建之前失败。
req=request('hash');let extractsBefore=extracts;
await assert.rejects(new I.ModpackInstaller().installFromArchive({...req,archiveSha1:'f'.repeat(40)}),/SHA-1/);
assert.equal(extracts,extractsBefore);
await assert.rejects(new I.ModpackInstaller().installFromArchive({...request('hash512'),archiveSha512:'f'.repeat(128)}),/SHA-512/);
assert.equal(extracts,extractsBefore);
archiveManifest=mr('Online');overrides={};req=request('online');downloaded=[];
await new I.ModpackInstaller().installFromArchive({...req,archivePath:undefined,archiveUrl:'https://example.invalid/archive',archiveSha1:digest(archiveBytes),archiveSize:archiveBytes.length});
assert.equal(downloaded[0].files[0].check.sha1,digest(archiveBytes));
assert.equal(downloaded[0].files[0].check.size,archiveBytes.length);
passed('archive SHA-1/SHA-512 mismatches stop before extraction and metadata reaches native download spec');

// 缺下载地址必须显示部分完成且可补齐，警告和精确计划进入最终收据。
const missing={...mrFile('missing.jar'),downloads:[]};archiveManifest=mr('Partial',[missing,mrFile('skip.jar','optional')]);req=request('partial');
task=new Task({...req,title:'Partial',requireConfirmation:false});await task.start();
assert.equal(task.getResult().missing.length,1);assert.match(task.view.currentLabel,/待补齐/);assert.equal(task.view.canRetry,true);
assert.equal(fs.existsSync(req.mcDir+'/versions/Partial/mods/skip.jar'),false);
assert.equal(Snapshot.readModpackSnapshot(req.mcDir+'/versions/Partial').missing.length,1);
passed('required missing file cannot report full success; unselected optional files are not installed');

// 部分完成后再恢复，原实例补齐失败的文件，用户配置与存档保持原字节。
archiveManifest=mr('Repair',[mrFile('good.jar'),mrFile('turned-off.jar'),mrFile('edited.jar'),mrFile('retry.jar')]);overrides={'overrides/config/user.cfg':'pack defaults'};
req=request('repair');failures=new Set(['retry.jar']);let installer=new I.ModpackInstaller();let result=await installer.installFromArchive(req);
assert.equal(result.missing.length,1);session=installer.getSession();dir=req.mcDir+'/versions/Repair';
mkdir(dir+'/saves/world');fs.writeFileSync(dir+'/saves/world/level.dat','user world');fs.writeFileSync(dir+'/config/user.cfg','user edits');
// 通过正常的模组管理入口禁用两项：相同字节继续算已交付，被替换过的禁用文件必须提示冲突。
const toggle=new (load('mods/src/main/ets/ModInstaller.ets').ModInstaller)(dm);
for(const name of ['turned-off.jar','edited.jar']){
  const active=dir+'/mods/'+name;
  assert.equal(toggle.setEnabled(active,false),active+'.disabled');
}
fs.writeFileSync(dir+'/mods/edited.jar.disabled','player bytes');
failures.clear();downloaded=[];const baseBefore=baseBuilds;
const resumed=new I.ModpackInstaller();result=await resumed.installFromArchive({...req,sessionId:session.id});
assert.equal(result.versionName,'Repair');assert.equal(baseBuilds,baseBefore);
assert.deepEqual(Array.from(result.missing, f=>f.path),['mods/edited.jar']);
assert.match(result.missing[0].reason,/已禁用模组/);
assert.deepEqual(downloaded.flatMap(s=>Array.from(s.files,f=>path.basename(f.localPath))),['retry.jar']);
assert.equal(fs.readFileSync(dir+'/mods/edited.jar.disabled','utf8'),'player bytes');
for(const name of ['turned-off.jar','edited.jar'])assert.equal(fs.existsSync(dir+'/mods/'+name),false);
fs.writeFileSync(dir+'/mods/edited.jar.disabled','content edited.jar');
result=await new I.ModpackInstaller().installFromArchive({...req,sessionId:session.id});
assert.equal(result.missing.length,0);assert.equal(fs.existsSync(dir+'/mods/edited.jar'),false);
assert.equal(fs.readFileSync(dir+'/config/user.cfg','utf8'),'user edits');assert.equal(fs.readFileSync(dir+'/saves/world/level.dat','utf8'),'user world');
assert.equal(downloaded.flatMap(s=>s.files).length,1);assert.equal(fs.existsSync(req.mcDir+'/versions/Repair (2)'),false);
passed('repair downloads only missing B, preserves enabled and disabled A, reports disabled content conflicts and keeps user config/world');

// 同名 standard loader 目录是用户内容；新的安装不会再运行猜测式残留删除。
archiveManifest=mr('Safe');overrides={};req=request('stray');const stray=req.mcDir+'/versions/fabric-loader-0.16.0-1.20.1';
mkdir(stray+'/saves/world');fs.writeFileSync(stray+'/saves/world/level.dat','original');
await new I.ModpackInstaller().installFromArchive(req);assert.equal(fs.readFileSync(stray+'/saves/world/level.dat','utf8'),'original');
passed('standard loader instance created after caller snapshot is never deleted');

// 收据保存失败不是成功：pending 留存且可重新提交，内容无需再次下载。
archiveManifest=mr('Receipt',[mrFile('receipt.jar')]);req=request('receipt');installer=new I.ModpackInstaller();receiptFault=true;
await assert.rejects(installer.installFromArchive(req),/收据保存失败/);receiptFault=false;session=installer.getSession();
assert.ok(fs.existsSync(req.mcDir+'/versions/Receipt/'+Paths.MODPACK_PENDING_FILE));downloaded=[];
const Precheck=methodClass('launch/src/main/ets/PreLaunchValidator.ets',['runModInstallState'],{
  hasPendingModpackInstall:Paths.hasPendingModpackInstall,normalizeModDirectory:p=>p,modInstallationActive:()=>false,
  withModDirectoryLock:async(p,operation)=>operation(),recoverModTransaction:async()=>{throw new Error('不应越过整合包 pending');}});
const blockedLaunch=await Precheck.runModInstallState({gameDir:req.mcDir+'/versions/Receipt'});
assert.equal(blockedLaunch.status,'fail');assert.match(blockedLaunch.detail,/整合包安装尚未完成/);
await new I.ModpackInstaller().installFromArchive({...req,sessionId:session.id});assert.equal(downloaded.length,0);
assert.equal(fs.existsSync(req.mcDir+'/versions/Receipt/'+Paths.MODPACK_PENDING_FILE),false);
passed('receipt failure retains pending recovery state and next attempt commits without redownloading');

// 取消/暂停发生于真实任务下载等待中，Registry 不把暂停改成 ERROR，恢复继续原版本。
archiveManifest=mr('Cancel',[mrFile('cancel.jar')]);req=request('cancel');pendingDownload=deferred();const entered=deferred();onDownloadEntered=entered.resolve;
task=new Task({...req,title:'Cancel',requireConfirmation:false});const running=registry.enqueue(task);const settled=running.catch(e=>e);
await entered.promise;await registry.pause(task.view.id);await settled;await turn();
assert.equal(task.view.state,U.UnifiedTaskState.PAUSED);assert.ok(task.view.canResume);
pendingDownload=undefined;onDownloadEntered=undefined;await registry.resume(task.view.id);await turn();
assert.equal(task.view.state,U.UnifiedTaskState.DONE);assert.equal(task.getResult().versionName,'Cancel');
passed('pause joins in-flight download, retains original directory and resumes through Registry');

// 平板实测首轮图标已经完成，继续时又请求同一图标，导致可选请求独自拖住提交。
// 放行本次内容前先等真实图标分支结束，验证继续时没有重复下载或发布到第二个目录。
{
  const input={...request('pause-icon'),title:'PauseIcon',versionName:'PauseIcon',iconUrl:'https://example.invalid/icon.png'};
  const original=new Task(input),enter=deferred(),hold=deferred(),first=downloaded.length;
  pendingDownload=hold;onDownloadEntered=enter.resolve;
  const action=registry.enqueue(original);
  try {
    await enter.promise;await turn();
    assert.equal(original.view.stages.find(v=>v.phase==='icon').status,'done');
    await registry.pause(original.view.id);await action;
    const activity=original.view.startedAtMs;
    pendingDownload=undefined;onDownloadEntered=undefined;
    const resumed=registry.resume(original.view.id);
    assert.equal(original.view.canResume,false,'恢复受理至开账完成也不能再次提交');
    assert.equal(original.view.canRetry,false);
    await registry.resume(original.view.id);await resumed;
    assert.equal(original.view.startedAtMs,activity);
    assert.equal(downloaded.slice(first).filter(s=>s.name.startsWith('modpack-icon:')).length,1);
    assert.ok(fs.existsSync(input.mcDir+'/versions/PauseIcon/'+Snapshot.MODPACK_ICON_FILE));
  } finally {
    hold.resolve();pendingDownload=undefined;onDownloadEntered=undefined;await action.catch(()=>{});
  }
  passed('pause reuses the finished icon and repeated resume cannot open a second attempt');
}

// 真实 Registry 排队，控制 Native 替身延迟退出。必须先停止图标、等其释放后再提交，不能提前清掉任务。
{
  const input={...request('slow-icon'),title:'SlowIcon',versionName:'SlowIcon',iconUrl:'https://example.invalid/slow-icon'};
  const original=new Task(input),gate=deferred(),stopping=deferred(),stopped=deferred();
  const oldWait=dm.createAndWait,oldCancel=dm.cancel,oldPurge=dm.purgeTask,oldRelease=dm.awaitTaskReleased;
  let id=0,settled=false,finish=false,timer;
  dm.createAndWait=async(spec,update)=>{
    if(!spec.name.startsWith('modpack-icon:'))return oldWait(spec,update);
    id=nextTask++;update({taskId:id});await gate.promise;throw Error('stopped optional transfer');
  };
  dm.cancel=key=>{assert.equal(key,id);stopping.resolve();gate.resolve();return true;};
  dm.purgeTask=key=>key!==id||settled;
  dm.awaitTaskReleased=async(key,retain)=>{assert.equal(key,id);assert.equal(retain,true);await stopped.promise;settled=true;};
  const action=registry.enqueue(original).finally(()=>{finish=true;});
  try {
    await Promise.race([stopping.promise,action.then(()=>{throw Error('图标没有安全退出');}),
      new Promise((_,fail)=>{timer=setTimeout(()=>fail(Error('必要内容已完成，仍在等待可选图标')),3000);})]);
    await turn();assert.ok(id>0);assert.equal(finish,false);
    assert.equal(fs.existsSync(input.mcDir+'/versions/SlowIcon/.amcl-modpack.json'),false);
    assert.equal(registry.runningIds_.length,1);
    stopped.resolve();await action;assert.equal(settled,true);
    assert.equal(original.view.state,'done');assert.equal(original.view.missingCount,0);
    assert.equal(original.view.stages.find(v=>v.phase==='icon').status,'skipped');
    assert.ok(fs.existsSync(input.mcDir+'/versions/SlowIcon/mods/cancel.jar'));
    assert.equal(fs.existsSync(input.mcDir+'/versions/SlowIcon/'+Snapshot.MODPACK_ICON_FILE),false);
  } finally {
    clearTimeout(timer);gate.resolve();stopped.resolve();await action.catch(()=>{});
    Object.assign(dm,{createAndWait:oldWait,cancel:oldCancel,purgeTask:oldPurge});
    if(oldRelease)dm.awaitTaskReleased=oldRelease;else delete dm.awaitTaskReleased;
  }
  passed('an optional icon cannot delay required content and still holds its native owner through cleanup');
}

// 在写收据前而非网络阶段触发暂停。第二轮没有待下载文件，也不能丢失本次已经实际交付的计数。
{
  archiveManifest=mr('LatePause',[mrFile('late.jar')]);overrides={'overrides/config/late.txt':'last'};
  const input={...request('late-pause'),title:'LatePause',versionName:'LatePause'};
  const original=new Task(input),publish=original.req_.onPhase;
  let pause;
  original.req_.onPhase=event=>{
    publish(event);
    if(!pause&&event.phase==='commit')pause=registry.pause(original.view.id);
  };
  await registry.enqueue(original);await pause;
  assert.equal(original.view.state,'paused');assert.equal(original.getSession().overridesApplied,true);
  const count=downloaded.length,activity=original.view.startedAtMs;
  await registry.resume(original.view.id);
  assert.equal(original.view.state,'done');assert.equal(original.view.startedAtMs,activity);
  assert.equal(downloaded.length,count);assert.equal(original.view.verifiedFiles,2);
  assert.equal(original.view.verifiedBytes,Buffer.byteLength('content late.jar')+4);
  assert.equal(fs.readFileSync(input.mcDir+'/versions/LatePause/config/late.txt','utf8'),'last');
  overrides={};
  passed('pause between content publication and commit preserves the exact delivered set without redownloading');
}

// 补齐已交付实例时选择“清理取消”，只能清理本轮暂存，不能删除既有用户世界。
archiveManifest=mr('Delivered',[mrFile('delivered.jar'),mrFile('again.jar')]);req=request('delivered');failures=new Set(['again.jar']);
installer=new I.ModpackInstaller();await installer.installFromArchive(req);session=installer.getSession();dir=req.mcDir+'/versions/Delivered';
mkdir(dir+'/saves/keep');fs.writeFileSync(dir+'/saves/keep/level.dat','must survive');failures.clear();
pendingDownload=deferred();const enteredRepair=deferred();onDownloadEntered=enteredRepair.resolve;
task=new Task({...req,sessionId:session.id,title:'Delivered',requireConfirmation:false});
const repairing=registry.enqueue(task).catch(e=>e);await enteredRepair.promise;await registry.cancel(task.view.id,true);await repairing;await turn();
assert.equal(fs.readFileSync(dir+'/saves/keep/level.dat','utf8'),'must survive');
assert.equal(Snapshot.readModpackSnapshot(dir).missing.length,1);assert.equal(Sessions.listModpackRecovery(req.filesDir).length,1);
assert.equal(fs.existsSync(dir+'/'+Paths.MODPACK_PENDING_FILE),false);pendingDownload=undefined;onDownloadEntered=undefined;
passed('cancel-and-clean during repair preserves delivered instance, user world and actionable missing receipt');

// 已交付补齐停在同一个正式实例；关闭提醒必须独立于可手动核对的缺件收据和用户数据。
const deliveredReceiptPath=dir+'/.amcl-modpack.json';
const deliveredReceipt=fs.readFileSync(deliveredReceiptPath);
// 同 ID 但结构不完整的收据不能证明已交付，也不能用来撤销仍阻止启动的 pending 标记。
const deliveredPending=dir+'/'+Paths.MODPACK_PENDING_FILE;
fs.writeFileSync(deliveredPending,JSON.stringify({id:session.id}));
fs.writeFileSync(deliveredReceiptPath,JSON.stringify({...JSON.parse(deliveredReceipt),missing:null}));
await assert.rejects(abandonModpackRecovery(req.filesDir,session.id,'repair'),/提交收据/);
assert.ok(fs.existsSync(deliveredPending));
assert.equal(Sessions.readModpackRecoveryDismissal(req.filesDir,session.id),undefined);
fs.writeFileSync(deliveredReceiptPath,deliveredReceipt);
assert.equal(I.inspectModpackRecovery(req.filesDir,session.id),'repair');
await assert.rejects(abandonModpackRecovery(req.filesDir,session.id,'install'));
assert.equal(Sessions.listModpackRecovery(req.filesDir).length,1,'交付状态变化后必须重新确认');
assert.equal(await abandonModpackRecovery(req.filesDir,session.id,'repair'),true);
assert.equal(Sessions.readModpackRecoveryDismissal(req.filesDir,session.id),'repair');
const reloadedSessions=loader({feature_core:core,commons:common,'@kit.CoreFileKit':{fileIo:io}})('mods/src/main/ets/ModpackInstallSession.ets');
assert.equal(reloadedSessions.listModpackRecoveryPreview(req.filesDir,()=>false).length,0);
assert.equal(fs.existsSync(deliveredPending),false);
assert.deepEqual(fs.readFileSync(deliveredReceiptPath),deliveredReceipt);
assert.equal(fs.readFileSync(dir+'/saves/keep/level.dat','utf8'),'must survive');
passed('stop supplementing survives fresh disk scans and preserves the delivered receipt and user world');

// 从版本管理明确补齐同一已交付实例时才能撤销关闭。错误目标既不能使记录重新出现，也不能替换旧任务。
assert.equal(registry.getAdapter(task.view.id),task);
assert.throws(()=>reopenModpackRepair(req.filesDir,session.id,req.mcDir,'Wrong instance'),/实例已变化/);
assert.equal(registry.getAdapter(task.view.id),task);
assert.equal(Sessions.readModpackRecoveryDismissal(req.filesDir,session.id),'repair');
reopenModpackRepair(req.filesDir,session.id,req.mcDir,'Delivered');
assert.equal(registry.getAdapter(task.view.id),null);
assert.equal(Sessions.readModpackRecoveryDismissal(req.filesDir,session.id),undefined);
assert.deepEqual(Array.from(reloadedSessions.listModpackRecovery(req.filesDir),item=>item.id),[session.id]);
assert.deepEqual(fs.readFileSync(deliveredReceiptPath),deliveredReceipt);
const manualRepairStart=downloaded.length;
const manualRepair=new Task({title:'Delivered',filesDir:req.filesDir,mcDir:req.mcDir,sessionId:session.id,
  versionName:'Delivered',existingVersions:[],requireConfirmation:false});
await registry.enqueue(manualRepair);await turn();
assert.equal(manualRepair.getResult().missing.length,0);
assert.equal(downloaded.slice(manualRepairStart).flatMap(spec=>spec.files).length,1);
assert.ok(fs.existsSync(dir+'/mods/again.jar'));
assert.equal(fs.readFileSync(dir+'/saves/keep/level.dat','utf8'),'must survive');
passed('explicit repair reopens only the original delivered instance and downloads only its remaining file');

// 来源记录在清单之前持久化；错误归档可以在进程重启后从同一来源继续，而不是丢失任务。
req=request('early-recovery');archiveManifest=mr('Early');overrides={};
const brokenReq={...req,archiveSha1:'f'.repeat(40),displayName:'Early'};
await assert.rejects(new I.ModpackInstaller().installFromArchive(brokenReq),/SHA-1/);
const recovery=Sessions.listModpackRecovery(req.filesDir);assert.equal(recovery.length,1);assert.equal(recovery[0].title,'Early');
await assert.rejects(new I.ModpackInstaller().prepare({mcDir:req.mcDir,filesDir:req.filesDir,existingVersions:[],sessionId:req.sessionId}),/SHA-1/);
passed('archive-stage source identity survives process recreation and retains original checksum');

// 同一恢复根的两条仅来源记录互相独立；放弃的会话保留持久事实，外部原始归档仍可重新选择。
const otherEarlyId=Lease.newVersionInstallOwner();
await assert.rejects(new I.ModpackInstaller().installFromArchive({...brokenReq,sessionId:otherEarlyId,displayName:'Keep'}),/SHA-1/);
const earlyWork=Sessions.modpackWorkDir(req.filesDir,req.sessionId);
assert.equal(I.inspectModpackRecovery(req.filesDir,req.sessionId),'install');
assert.ok(fs.existsSync(earlyWork+'/archive.zip'));
assert.equal(await abandonModpackRecovery(req.filesDir,req.sessionId,'install'),true);
assert.equal(Sessions.readModpackRecoveryDismissal(req.filesDir,req.sessionId),'install');
assert.deepEqual(Array.from(reloadedSessions.listModpackRecovery(req.filesDir),item=>item.id),[otherEarlyId]);
assert.equal(fs.existsSync(earlyWork+'/archive.zip'),false);
assert.deepEqual(fs.readFileSync(req.archivePath),archiveBytes);
const obsoleteTask=new Task({...req,title:'Early',requireConfirmation:false});
await assert.rejects(obsoleteTask.start(),/已放弃/);
passed('source-only abandon cleans its private archive, retains the original input and leaves other sessions visible');

// 升级前已在等确认的旧导入仍在独立选择器目录。只清最后一位消费者的输入，无法证明时只清任务独占缓存。
const oldPick=request('old-picker');
const oldFolder=oldPick.filesDir+'/modpack-import/'+Lease.newVersionInstallOwner();
mkdir(oldFolder);const oldCopy=oldFolder+'/pack.mrpack';fs.copyFileSync(oldPick.archivePath,oldCopy);
archiveManifest=mr('Old picker',[mrFile('old-choice.jar','optional')]);
const oldRows=[];
for (let n=0;n<2;n++){
  const t=new Task({...oldPick,archivePath:oldCopy,sessionId:Lease.newVersionInstallOwner(),title:'Old picker'});
  await registry.enqueue(t);await turn();assert.equal(t.view.requiresConfirmation,true);oldRows.push(t.getSession().id);
}
assert.equal(await abandonModpackRecovery(oldPick.filesDir,oldRows[0],'install'),true);
assert.ok(fs.existsSync(oldCopy));
assert.equal(await abandonModpackRecovery(oldPick.filesDir,oldRows[1],'install'),true);
assert.equal(fs.existsSync(oldFolder),false);assert.deepEqual(fs.readFileSync(oldPick.archivePath),archiveBytes);
mkdir(oldFolder);fs.copyFileSync(oldPick.archivePath,oldCopy);
const replacedTask=new Task({...oldPick,archivePath:oldCopy,title:'Replaced old input'});
await registry.enqueue(replacedTask);await turn();
const replacedId=replacedTask.getSession().id;fs.writeFileSync(oldCopy,'replacement');
assert.equal(await abandonModpackRecovery(oldPick.filesDir,replacedId,'install'),false);
assert.equal(fs.readFileSync(oldCopy,'utf8'),'replacement');
assert.equal(fs.existsSync(Sessions.modpackWorkDir(oldPick.filesDir,replacedId)+'/archive.zip'),false);
passed('legacy abandon releases the last shared picker copy and clears owned caches even when an input was replaced');

// 持久关闭与物理清理是两个结果。清理失败不让已经成功放弃的记录重新回到列表。
req=request('abandon-cleanup-failure');archiveManifest=mr('Keep temporary data');
installer=new I.ModpackInstaller();await installer.prepare(req);
const blockedStage=Sessions.modpackWorkDir(req.filesDir,req.sessionId)+'/extracted';
assert.ok(fs.existsSync(blockedStage));
removeFault=path.resolve(blockedStage);
try {assert.equal(await abandonModpackRecovery(req.filesDir,req.sessionId,'install'),false);}
finally {removeFault='';}
assert.equal(reloadedSessions.listModpackRecoveryPreview(req.filesDir,()=>false).length,0);
assert.ok(fs.existsSync(blockedStage));
passed('cleanup errors retain temporary evidence while the committed abandon stays hidden');

// 让真实取消请求先抵达下载端口，再人为延迟传输释放；关闭事实与暂存清理都必须等待当前写者退出。
archiveManifest=mr('Abandon active',[mrFile('held-abandon.jar')]);overrides={};req=request('abandon-active');
pendingDownload=deferred();const enteredAbandon=deferred();onDownloadEntered=enteredAbandon.resolve;
const cancelSeen=deferred();const originalCancel=dm.cancel;
dm.cancel=id=>{cancelled.add(id);cancelSeen.resolve();return true;};
task=new Task({...req,title:'Abandon active',requireConfirmation:false});
const activeAbandon=registry.enqueue(task).catch(error=>error);
try {
  await enteredAbandon.promise;
  const work=Sessions.modpackWorkDir(req.filesDir,req.sessionId);
  const stopping=abandonModpackRecovery(req.filesDir,req.sessionId,'install');
  await Promise.race([cancelSeen.promise,stopping.then(()=>assert.fail('先安全收敛，才能完成放弃'))]);
  assert.equal(Sessions.readModpackRecoveryDismissal(req.filesDir,req.sessionId),undefined);
  assert.ok(fs.existsSync(work+'/archive.zip'));
  await assert.rejects(abandonModpackRecovery(req.filesDir,req.sessionId,'install'),/正在停止/);
  const startedCount=downloaded.length;
  await registry.resume(task.view.id);
  assert.equal(downloaded.length,startedCount,'取消收敛期间不能启动第二次下载');
  pendingDownload.resolve();
  assert.equal(await stopping,true);
  await activeAbandon;await turn();
  assert.equal(task.view.canResume,false);
  assert.equal(task.view.canRetry,false);
  assert.equal(reloadedSessions.listModpackRecovery(req.filesDir).length,0);
  assert.equal(fs.existsSync(work+'/archive.zip'),false);
} finally {
  pendingDownload?.resolve();pendingDownload=undefined;onDownloadEntered=undefined;dm.cancel=originalCancel;
}
passed('abandon cancels a real active task, waits for settlement and gates further resume/retry');

// 实例父目录被外部目录链接替代时，暂存验证可以成功，激活仍必须拒绝越界。
archiveManifest=mr('Link',[mrFile('link.jar')]);req=request('link');const outside=req.filesDir+'/outside';mkdir(outside);
afterBase=versionDir=>fs.symlinkSync(outside,versionDir+'/mods','junction');
await assert.rejects(new I.ModpackInstaller().installFromArchive(req),/父目录不是普通目录/);afterBase=undefined;
assert.equal(fs.existsSync(outside+'/link.jar'),false);
passed('verified downloads cannot be activated through a directory link outside the instance');

// CF 文件保存精确 project/file 身份，并按解析出的 resourcepacks 路径激活。
archiveFormat='curseforge';archiveManifest={manifestType:'minecraftModpack',manifestVersion:1,name:'CF',version:'1',
  minecraft:{version:'1.20.1',modLoaders:[{id:'forge-47.2.0',primary:true}]},files:[{projectID:10,fileID:20,required:true}],overrides:'overrides'};
req=request('cf');const resource=Buffer.from('resource pack');bodies.set('https://example.invalid/resource.zip',resource);
const calls=[];await new I.ModpackInstaller().installFromArchive({...req,resolveCfFile:async(pid,fid)=>{calls.push([pid,fid]);return {filename:'resource.zip',targetDirectory:'resourcepacks',urls:['https://example.invalid/resource.zip'],sha1:digest(resource),size:resource.length};}});
assert.deepEqual(calls,[[10,20]]);assert.ok(fs.existsSync(req.mcDir+'/versions/CF/resourcepacks/resource.zip'));
assert.equal(fs.existsSync(req.mcDir+'/versions/CF/mods/resource.zip'),false);
passed('CurseForge exact file identity and resource directory survive the full install pipeline');

// CF 可能只提供字节数；补 B 时按原匹配规则接受同尺寸的禁用 A，不额外要求摘要。
archiveManifest={...archiveManifest,name:'SizeOnly',files:[{projectID:1,fileID:1,required:true},{projectID:2,fileID:2,required:true}]};
const sizeReq={...request('cf-size-only'),resolveCfFile:async(pid)=>{
  const filename='size-'+pid+'.jar',url='https://example.invalid/'+filename;
  bodies.set(url,resource);
  return {filename,targetDirectory:'mods',urls:[url],size:resource.length};
}};
failures.add('size-2.jar');
installer=new I.ModpackInstaller();
assert.equal((await installer.installFromArchive(sizeReq)).missing.length,1);
const disabledA=sizeReq.mcDir+'/versions/SizeOnly/mods/size-1.jar';
assert.equal(toggle.setEnabled(disabledA,false),disabledA+'.disabled');
failures.clear();downloaded=[];
assert.equal((await installer.installFromArchive({...sizeReq,sessionId:installer.getSession().id})).missing.length,0);
assert.deepEqual(downloaded.flatMap(s=>Array.from(s.files,f=>path.basename(f.localPath))),['size-2.jar']);
assert.equal(fs.existsSync(disabledA),false);assert.deepEqual(fs.readFileSync(disabledA+'.disabled'),resource);
passed('size-only CurseForge repair keeps disabled A and downloads only B');

/** 页面/仓库方法使用生产 AST 抽取，宿主只提供输入/输出边界和观察器。 */
function methodClass(relative,names,bindings={}){
  const source=fs.readFileSync(path.join(root,relative),'utf8');
  const methods=names.map(name=>{const match=new RegExp('^  (?:private |public )?(?:static )?(?:async )?'+name+'\\(','m').exec(source);assert.ok(match,name);
    const ast=ts.createSourceFile('slice.ts','class Subject {\n'+source.slice(match.index),ts.ScriptTarget.Latest,true,ts.ScriptKind.TS);
    return ast.statements.find(ts.isClassDeclaration).members[0].getText(ast);});
  const exports={};vm.runInNewContext(ts.transpileModule('class Subject {\n'+methods.join('\n')+'\n}\nexports.Subject=Subject;',
    {compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2021}}).outputText,{exports,console,...bindings});return exports.Subject;
}
// 触发实际完成对话框的两个按钮。剪贴板可能在回调返回后才失败，不能把派发当作成功。
{
  const writes=[],messages=[];
  const pasteboard={
    MIMETYPE_TEXT_PLAIN:'text/plain',createData:(mime,text)=>({mime,text}),
    getSystemPasteboard:()=>({setData(data){return new Promise((resolve,reject)=>writes.push({data,resolve,reject}));}})
  };
  const Dialog=methodClass('entry/src/main/ets/pages/ModBrowsePage.ets',
    ['showModpackMissingDialog_','copyMissingList_'],{pasteboard});
  const missing=Array.from({length:13},(_,i)=>({name:'item-'+i,reason:'missing',
    url:i===12?'https://example.invalid/last':undefined}));
  let choice=1;
  const prompt={showDialog:async()=>({index:choice})};
  const page=Object.assign(new Dialog(),{theme:{},getUIContext:()=>({getPromptAction:()=>prompt}),
    toast:message=>messages.push(message)});
  const open=async()=>{page.showModpackMissingDialog_('sample',missing);await new Promise(setImmediate);};
  await open();assert.equal(writes.length,0);assert.deepEqual(messages,[]);
  choice=0;await open();assert.equal(writes.length,1);
  assert.deepEqual(messages,[],'剪贴板写入未完成时不应提示复制成功');
  assert.equal(writes[0].data.mime,'text/plain');
  assert.match(writes[0].data.text,/item-12 — missing\n  https:\/\/example\.invalid\/last$/);
  writes[0].reject(new Error('pasteboard unavailable'));await new Promise(setImmediate);
  assert.deepEqual(messages,['复制失败']);
  await open();assert.equal(writes.length,2);assert.equal(messages.length,1);
  writes[1].resolve();await new Promise(setImmediate);
  assert.deepEqual(messages,['复制失败','缺失清单已复制到剪贴板']);
  pasteboard.createData=()=>{throw new Error('cannot create data');};
  await open();assert.equal(writes.length,2);assert.equal(messages.at(-1),'复制失败');
  passed('missing-list clipboard waits for completion, handles rejection and creation errors, and respects dismissal');
}
const C=load('mods/src/main/ets/CurseForgeUrls.ets');const Repo=load('mods/src/main/ets/RemoteModRepository.ets');
const raw=(id,server=false)=>({id,modId:10,displayName:'File '+id,fileName:id+'.zip',releaseType:1,fileDate:'2026-09-27T00:00:00Z',fileLength:10,downloadCount:1,
  downloadUrl:'https://example.invalid/'+id,gameVersions:['1.20.1','Forge'],dependencies:[],hashes:[],isAvailable:true,isServerPack:server});
assert.equal(C.mapCurseForgeFileAsVersion(raw(1,true)).isServerPack,true);
const V=methodClass('mods/src/main/ets/CurseForgeRepository.ets',['getVersions'],{...C,AppLogger:log,PAGE_SIZE_FILES:50,TTL_VERSIONS_MS:1,LOG_DOMAIN_DOWNLOAD:0});
// 方法级分页边界仍注入真实构造器的缺省来源回调，避免缺字段异常被当成分页产品回归。
let pages=0;const v=new V();Object.assign(v,{fileSourceModeProvider_:()=>C.CurseForgeFileSourceMode.MIRROR_FIRST,
  assertReady(){},parseJson:JSON.parse,async cachedFetch(){const index=pages++*50;return JSON.stringify({data:Array.from({length:50},(_,i)=>raw(index+i,index+i===249)),pagination:{totalCount:250,index,pageSize:50}});}});
assert.equal((await v.getVersions('10')).length,249);assert.equal(pages,5);
passed('server distributions remain identified/excluded and CurseForge history continues beyond 200 files');

const Controller=load('mods/src/main/ets/ModSearchController.ets').ModSearchController;
// 同一页合并、中文直取或局部超时都不能用展示行数推算下一个源端位置。
{
  const {ModSourceRouter}=load('mods/src/main/ets/ModSourceRouter.ets');
  const [mr,cf]=[Types.ModSource.MODRINTH,Types.ModSource.CURSEFORGE];
  const project=(source,n,slug)=>({...Types.makeEmptyRemoteProject(),source,id:source+':'+n,slug,title:slug,downloads:200-n});
  for (const mode of ['siblings','timeout','mapped','overlap']) {
    const offsets=[],secondary=[];
    const repo=(source,size,log)=>({source,isAvailable:()=>true,async search(req){
      log.push(req.offset);
      if(mode==='timeout' && source===cf && log.length===1)throw Error('timeout');
      const rawCount=Math.max(0,Math.min(req.pageSize,size-req.offset));
      const hits=Array.from({length:rawCount},(_,i)=>{
        const n=req.offset+i;
        const slug=mode==='siblings' && n<2 ? (n===0?'series-fabric':'series-forge') :
          mode==='overlap'?'shared-'+n:source+'-project-'+n;
        return project(source,n,slug);
      });
      if(mode==='mapped' && req.offset===0)hits.shift();
      return {hits,rawCount,totalHits:size,offset:req.offset,pageSize:req.pageSize};
    }});
    const ctrl=new Controller(new ModSourceRouter([repo(mr,41,offsets),repo(cf,['timeout','overlap'].includes(mode)?41:0,secondary)]));
    await ctrl.loadFirstPage();
    assert.equal(ctrl.getState().errorMessage,null);
    assert.equal(ctrl.getState().hasMore,true);
    for (let n=0;n<6 && ctrl.getState().hasMore;n++)await ctrl.loadNextPage();
    const end=ctrl.getState();
    assert.equal(end.errorMessage,null);
    assert.equal(end.hasMore,false);
    assert.deepEqual(offsets,[0,20,40]);
    assert.deepEqual(secondary,mode==='timeout'?[0,0,20,40]:mode==='overlap'?[0,20,40]:[0]);
    assert.equal(end.hits.length,mode==='timeout'?82:mode==='mapped'?40:41,mode);
    if(mode==='overlap')assert.ok(end.hits.every(row=>row.altSource===cf && row.altId));
    if(mode==='siblings')assert.ok(end.hits.some(row=>row.slug==='series-forge'));
    ctrl.setQuery('new-query');await ctrl.loadFirstPage();
    assert.equal(secondary.at(-1),0);assert.equal(offsets.at(-1),0);
  }
  passed('multi-source search preserves distinct IDs and retries a failed source from its actual raw offset');
}
const supportsCustomResourceSave=kind=>['mod','resourcepack','shader'].includes(kind);
const Filter=methodClass('entry/src/main/ets/pages/ModBrowsePage.ets',
  ['applyFiltersToController','resourceContext_','usesCustomResourceSave_','currentBrowseKind_','activeLoaderFilter_'],{...Types,...Repo,supportsCustomResourceSave});
const f=new Filter();Object.assign(f,{ctrl_:new Controller({}),appliedResourceContext_:'',resourceContextRevision_:0,
  resolveCurseForgeFileMode:()=>C.CurseForgeFileSourceMode.MIRROR_FIRST,kindIdx_:3,queryInput_:'known pack',
  gameVersionInput_:'1.20.1',loaderInput_:'',sortExplicit_:false,sortInput_:Repo.SortBy.DOWNLOADS});
f.applyFiltersToController();assert.equal(f.ctrl_.getState().sortBy,Repo.SortBy.RELEVANCE);assert.equal(f.ctrl_.getState().loader,'');
f.sortExplicit_=true;f.sortInput_=Repo.SortBy.UPDATED;f.applyFiltersToController();assert.equal(f.ctrl_.getState().sortBy,Repo.SortBy.UPDATED);
const browseSource=fs.readFileSync(path.join(root,'entry/src/main/ets/pages/ModBrowsePage.ets'),'utf8');
// 结果区已收口到BrowseResults_。按真实build的AST定位两个调用，避免旧loading条件改名
// 或注释中同名文本让indexOf误报；导入入口仍必须先于加载/错误/空态/列表共用的结果区。
const browseAst=ts.createSourceFile('ModBrowsePage.ets',browseSource,ts.ScriptTarget.Latest,true);
const browseComponent=browseAst.statements.find(node=>node.name?.getText(browseAst)==='ModBrowsePage');
const browseBuild=browseComponent.members.find(node=>node.name?.getText(browseAst)==='build');
const browseCalls=new Map();
function locateBrowseCall(node){
  if(ts.isCallExpression(node)&&['this.ModpackImportRow','this.BrowseResults_'].includes(node.expression.getText(browseAst)))
    browseCalls.set(node.expression.getText(browseAst),node.getStart(browseAst));
  ts.forEachChild(node,locateBrowseCall);
}
locateBrowseCall(browseBuild);
assert.ok(browseCalls.has('this.ModpackImportRow')&&browseCalls.has('this.BrowseResults_'),'真实build必须保留导入与结果入口');
assert.ok(browseCalls.get('this.ModpackImportRow')<browseCalls.get('this.BrowseResults_'),'导入入口必须先于所有结果分支');
assert.doesNotMatch(browseSource,/return this\.resolveCfFileForModpack_/);
passed('keyword relevance and explicit sort survive page projection; import precedes result branches and task service is detached');

// 原独立面板已移除。关页拒绝旧扫描、旧卡不重复登记、放弃需核对原活动等合同转到真实下载管理。
assert.doesNotMatch(browseSource,/\.ModpackRecoveryRow\(|\.bindSheet\(\$\$this\.showModpackRecovery_/);
const scans=[], releasedRecords=[], references=[];
let recoveryRegistry;
class RecoveryScanControl {
  cancelled=false;
  cancel(){this.cancelled=true;}
  isCancelled(){return this.cancelled;}
}
const queueModules=loader({feature_core:{...core,getRelayClient:()=>({isEnabled:()=>false})},
  '@kit.ArkTS':{util:{generateRandomUUID:crypto.randomUUID}},
  '../launcherskill/ResourceOperation':{ResourceOperation:{claim(){},watch(files,ref,task,completion){references.push({files,ref,task});completion.catch(()=>{});}}},
  mods:{ModpackInstallTask:Task,LocalModScanControl:RecoveryScanControl,CurseForgeFileSourceMode:C.CurseForgeFileSourceMode,
    createModpackFileResolver:()=>async()=>undefined,resolveCurseForgeFileSourcePreference:()=>C.CurseForgeFileSourceMode.MIRROR_FIRST,
    scanModpackRecovery(files,control){const job=deferred();scans.push({job,control});return job.promise;},
    async readModpackRecoveryKind(files,id){return id==='delivered'?'repair':'install';},
    async abandonModpackRecovery(files,id,kind,valid){
      assert.ok(valid());releasedRecords.push({id,kind});
      if(id!=='cleanup-wait')return true;
      // 暂存清理之前生产所有者先停止暂停任务，并提交不可再恢复的状态。
      const task=recoveryRegistry.getAdapter('modpack:'+id);
      await recoveryRegistry.cancel(task.view.id,false);await task.awaitRecoveryStop();task.markRecoveryDismissed(kind);
      return false;
    }}});
const {ModpackQueue}=queueModules('entry/src/main/ets/runtime/ModpackQueue.ets');
const restoreReg=new Registry();const queue=new ModpackQueue(restoreReg);
const resumeRow={id:'persisted-pack',title:'Persisted',versionName:'',mcDir:'/original/instance-root',missingCount:0,confirmed:false};
const deliveredRow={...resumeRow,id:'delivered',repair:true,versionName:'Delivered',missingCount:2};
const openQueue=()=>queue.open('/sandbox','auto',true);
const stale=openQueue();queue.close();const current=openQueue();
scans[0].job.resolve([resumeRow]);await stale;
assert.equal(scans[0].control.isCancelled(),true);assert.equal(restoreReg.totalCount(),0);
scans[1].job.resolve([resumeRow,deliveredRow]);await current;
const persisted=restoreReg.getAdapter('modpack:persisted-pack'),deliveredTask=restoreReg.getAdapter('modpack:delivered');
assert.equal(persisted.getInstallRoot(),resumeRow.mcDir);assert.equal(persisted.view.canResume,true);
assert.equal(persisted.view.startedAtMs,0);assert.equal(restoreReg.runningIds_.length,0);
assert.equal(restoreReg.activeCount(),0);assert.equal(restoreReg.waitingCount(),0);
assert.equal(deliveredTask.view.state,'done');assert.equal(deliveredTask.view.canRetry,true);
assert.equal(deliveredTask.view.missingCount,2);assert.equal(restoreReg.purgeFinished(),0);
const repeated=openQueue();scans[2].job.resolve([resumeRow,deliveredRow]);await repeated;
assert.equal(restoreReg.getAdapter(persisted.view.id),persisted);assert.equal(restoreReg.listAll().length,2);
assert.equal((await queue.operation('listModpackRecovery','',async()=>false)).records.length,2);
assert.equal(await queue.dismiss(deliveredTask.view,async label=>{assert.match(label,/存档/);return false;}),'cancelled');
assert.equal(releasedRecords.length,0);
const user=deferred();const abandon=queue.dismiss(deliveredTask.view,()=>user.promise);await turn();
queue.close();user.resolve(true);assert.equal(await abandon,'failed');assert.deepEqual(releasedRecords,[]);
const again=openQueue();scans[3].job.resolve([resumeRow,deliveredRow]);await again;
assert.equal(await queue.dismiss(deliveredTask.view,async()=>true),'ready');
assert.deepEqual(releasedRecords,[{id:'delivered',kind:'repair'}]);assert.equal(restoreReg.getAdapter('modpack:delivered'),null);
assert.equal(restoreReg.getAdapter(persisted.view.id),persisted);
const releaseUpdate=restoreReg.acquireReplacementLease();releaseUpdate();
// 具名入口保留已提交和暂存清理两个独立结果，取消不提交。
{
  const reg=new Registry(), other=new ModpackQueue(reg);
  recoveryRegistry=reg;
  const opening=other.open('/sandbox','auto',true);
  const id='cleanup-wait';
  scans.at(-1).job.resolve([{...resumeRow,id}]);await opening;
  assert.equal((await other.operation('dismissModpackRecovery',id,async()=>false)).state,'cancelled');
  const reply=await other.operation('dismissModpackRecovery',id,async()=>true);
  assert.equal(reply.state,'ready');assert.equal(reply.cleanupPending,true);
  assert.equal(reg.getAdapter('modpack:'+id),null);other.close();
}
passed('download management restores paused and partial packs without a transfer, drops stale scans and keeps original storage');
passed('dismissal rechecks open panel, preserves unrelated tasks and distinguishes completed-instance repair from an unfinished install');

// 在真实调度器上让冷恢复遇到拒绝和满队列，确认迟到的点击、旧面板及未获准入的回执不能接管后续任务。
{
  const {DownloadTaskControls}=queueModules('entry/src/main/ets/runtime/DownloadTaskControls.ets');
  const controls=new DownloadTaskControls(restoreReg),messages=[];
  controls.bind(label=>messages.push(label));
  const current=persisted.view,previous=references.length;
  assert.equal(current.canCancel,false);
  const release=restoreReg.acquireReplacementLease();
  try {
    assert.equal((await queue.operation('continueModpackRecovery',resumeRow.id,async()=>false)).state,'unknown');
    assert.equal(references.length,previous);
    await controls.run(current,'resume');
    assert.match(messages[0],/更新/);assert.equal(current.restored,true);assert.equal(current.canResume,true);
    const pending=controls.run(current,'resume');controls.bind();controls.bind(label=>messages.push(label));
    await pending;assert.equal(messages.length,1);
  } finally { release(); }
  const gate=deferred(),block=deferred();
  const blocker={view:Object.assign(new U.UnifiedTaskView(),{id:'busy',title:'busy'}),
    start:async()=>{block.resolve();await gate.promise;blocker.view.state='done';},dispose(){}};
  restoreReg.maxConcurrent=1;
  const running=restoreReg.enqueue(blocker);await block.promise;
  try {
    await controls.run({...current},'resume');assert.equal(restoreReg.waitingCount(),0);
    const resume=controls.run(current,'resume');
    assert.equal(current.state,'waiting');assert.equal(current.restored,false);assert.equal(current.startedAtMs,0);
    assert.equal(current.canResume,false);assert.equal(current.canRetry,false);assert.equal(current.canCancel,true);
    await controls.run(current,'resume');await controls.run(current,'retry');
    assert.equal(restoreReg.waitingCount(),1);
    await controls.run(current,'cancel');await resume;
    assert.equal(current.state,'aborted');assert.equal(current.resumableInstall,true);
    assert.equal(restoreReg.waitingCount(),0);assert.equal(restoreReg.purgeFinished(),0);
  } finally {gate.resolve();await running;controls.bind();}
  passed('the real panel rejects stale controls, honours admission failures and queues a cold resume only once');
}
// 真机上详情通过 @State / @ObjectLink 传回的观察对象不一定与原执行对象全等。
// 用独立代理模拟这一边界，既要找到打开时的原件，也不能凭相同任务号接管替换后的对象。
{
  const Sheet=methodClass('entry/src/main/ets/components/DownloadTasksSheet.ets',
    ['openDetail_','detailAction_','backToList_','refresh'],{STEP_DETAIL:'detail',STEP_LIST:'list',
      makeDownloadTaskSnapshot:rows=>({all:rows,progress:0})});
  const actions=[],original=persisted.view;
  let owner=original;
  const sheet=Object.assign(new Sheet(),{skillAlive_:true,currentStep:'list',registry_:{get:()=>owner,listAll:()=>[owner]},
    controls_:{run:(view,command)=>actions.push([view,command])},removeRecord_:view=>actions.push([view,'remove']),
    recoverTask_:view=>actions.push([view,'external'])});
  const shown=new Proxy(original,{});
  sheet.openDetail_(original.id);sheet.selectedView=shown;
  for(const command of ['resume','retry','remove','external','confirm'])sheet.detailAction_(shown,command);
  assert.deepEqual(actions.map(v=>v[1]),['resume','retry','remove','external','confirm']);
  assert.ok(actions.every(([v])=>v===original));
  sheet.detailAction_({...original,startedAtMs:original.startedAtMs+1},'resume');
  sheet.detailAction_({...original,id:'another'},'remove');
  owner={...original};sheet.detailAction_(shown,'remove');sheet.refresh();
  assert.equal(sheet.currentStep,'list');assert.equal(sheet.selectedSource_,null);
  owner=original;sheet.detailAction_(shown,'retry');assert.equal(actions.length,5);
  passed('detail actions resolve an observed view to the opening owner and reject an equal-id replacement');
}
{
  const input=request('failed-scan');
  assert.equal(Sessions.listModpackRecoveryPreview(input.filesDir,()=>false).length,0);
  mkdir(input.filesDir);fs.writeFileSync(input.filesDir+'/modpack-work','not a directory');
  assert.throws(()=>Sessions.listModpackRecoveryPreview(input.filesDir,()=>false));
  passed('missing recovery root is empty but an unreadable existing root reports a retryable scan failure');
}

/**
 * 执行浏览页的真实入口：设置全局根与其他资源的临时目标故意不同，防止删除位置控件后
 * 仍把整合包送进过期的 targetMcDir_。文件选择的宿主边界用 Promise 模拟，任务使用生产类。
 * 恢复另用旧根验证实例身份；全局设置的变化不能把原实例补齐改成异地的新安装。
 */
let pickLocalArchive;
const localArchiveChoice=new Promise(resolve=>{pickLocalArchive=resolve;});
const pickedOriginal=slash(path.join(fixture,'picker-original.mrpack'));fs.writeFileSync(pickedOriginal,archiveBytes);
const Browse=methodClass('entry/src/main/ets/pages/ModBrowsePage.ets',
  ['installModpackFromSheet','importLocalModpack_','confirmLocalModpack_','setHeaderCollapsed','resolveCurseForgeFileMode','onlyOfficialModpackFiles_'],{
    ...Types,CurseForgeFileSourceMode:C.CurseForgeFileSourceMode,
    resolveCurseForgeFileSourcePreference:C.resolveCurseForgeFileSourcePreference,getRelayClient:()=>({isEnabled:()=>false,status:()=>({active:false})}),
    ModpackInstallTask:Task,newVersionInstallOwner:Lease.newVersionInstallOwner,
    createModpackFileResolver:()=>async()=>undefined,getDownloadTaskRegistry:()=>registry,
    sanitizeVersionName:I.sanitizeVersionName,validateModpackVersionName:I.validateModpackVersionName,
    displayTitleOf:p=>p.title,
    GameArchiveIO:{async importResourceFile(_ctx,dir,_exts,packArchive){
      const choice=await localArchiveChoice;assert.equal(packArchive,true);mkdir(dir);
      fs.copyFileSync(pickedOriginal,dir+'/archive.zip');return choice;}},
    Curve:{FastOutSlowIn:'fast-out-slow-in'},
  });
const browserTasks=[],browserLayoutCalls=[];const browser=new Browse();
Object.assign(browser,{mcDir:'/settings/current',targetMcDir_:'/resource-picker/old',availableVersions:[],
  cacheRemoteMeta:true,queryInput_:'pack query',loaderInput_:'forge',headerCollapsed_:false,
  uiCtx:()=>({filesDir:slash(fixture)+'/browser-files'}),onStatusMessage(){},toast(message){throw new Error(message);},
  dismissLocalDraft_(){this.localArchiveOwner_?.(true);this.localArchiveOwner_=undefined;},
  ownLocalArchive_:()=>()=>{},
  runModpackInstall_(task,_lock,capture){browserTasks.push(task);capture?.(task,Promise.resolve());},
  getUIContext:()=>({animateTo(_options,apply){apply();}}),
  listScroller_:{scrollTo(){throw new Error('filter toggle must not scroll away results');}},
  // 本组验证安装目标和筛选选择保留，几何/手势策略由独立退让回归验证；明确记录这两个
  // 布局端口被原setHeaderCollapsed调用，不用缺方法中断安装流程，也不复制布局算法。
  freezeRetreatAnchor_(){browserLayoutCalls.push('freeze');},resetRetreat_(){browserLayoutCalls.push('reset');},
});
browser.installModpackFromSheet({id:'pack',title:'Pack',source:Types.ModSource.MODRINTH,iconUrl:''},
  {id:'pack-v'},{url:'https://example.invalid/pack.mrpack',filename:'pack.mrpack',size:1});
assert.equal(browserTasks[0].getInstallRoot(),'/settings/current');
assert.equal(browserTasks[0].getInstallName(),'Pack');
const pickedRoot=slash(path.join(fixture,'picked-game'));browser.mcDir=pickedRoot;
const importing=browser.importLocalModpack_();browser.mcDir='/settings/changed-after-picker';
pickLocalArchive({cancelled:false,ok:true,name:'local.mrpack'});await importing;
assert.equal(browserTasks.length,1,'本地选择文件后先打开下载详情，不直接入队');
assert.equal(browser.showLocalModpackDetail_,true);browser.localModpackName_='Local Custom';browser.confirmLocalModpack_();
assert.equal(browserTasks[1].getInstallRoot(),pickedRoot,'Local import snapshots the settings root before awaiting the picker');
assert.equal(browserTasks[1].getInstallName(),'Local Custom');
archiveFormat='modrinth';archiveManifest=mr('Local picker',[mrFile('pick-optional.jar','optional')]);overrides={};
await registry.enqueue(browserTasks[1]);await turn();assert.equal(browserTasks[1].view.requiresConfirmation,true);
const pickedFiles=browser.uiCtx().filesDir;
const pickedId=browserTasks[1].getSession().id;
const pickedWork=Sessions.modpackWorkDir(pickedFiles,pickedId);
assert.deepEqual(fs.readFileSync(pickedWork+'/archive.zip'),fs.readFileSync(pickedOriginal));
assert.ok(fs.existsSync(pickedWork+'/extracted'));assert.equal(fs.existsSync(pickedFiles+'/modpack-import'),false);
assert.equal(await abandonModpackRecovery(pickedFiles,pickedId,'install'),true);
assert.equal(fs.existsSync(pickedWork+'/archive.zip'),false);assert.equal(fs.existsSync(pickedWork+'/extracted'),false);
assert.deepEqual(fs.readFileSync(pickedOriginal),archiveBytes);assert.equal(Sessions.listModpackRecovery(pickedFiles).length,0);
passed('local picker task abandoned while waiting for optional files releases its sole private copy and keeps the external archive');
// 执行生产具名处理和真实名称校验，纠错应复用本次最初的文件引用。
const PreparePack=methodClass('entry/src/main/ets/launcherskill/BrowseSkill.ets',['run'],{
  ResourceKind:Types.ResourceKind,LauncherSkillBus:{awaitingUser(){}},util:{generateRandomUUID:crypto.randomUUID},
  textArg:(args,key)=>args[key]??'',result:(state,reason)=>({state,reason}),validateModpackVersionName:I.validateModpackVersionName});
const prepare=new PreparePack();let draft=null;
prepare.access=()=>({available:()=>true,kind:()=>Types.ResourceKind.MODPACK,detail:()=>null,local:()=>draft,contextKey:()=>'/mc',
  importLocal:async()=>{draft={name:'Original',archive:'/copy/pack',root:'/mc',valid:true};return 'selected';},
  renameLocal:name=>{draft.name=name;draft.valid=!I.validateModpackVersionName(name);}});
const chosen=await prepare.run('chooseLocalModpack',{});
const planArgs={selectionRef:chosen.selectionRef,instance:'A'.repeat(121)};
assert.equal((await prepare.run('prepareLocalModpack',planArgs)).reason,'invalidInstance');assert.equal(draft.name,'Original');
planArgs.instance='Corrected';assert.equal((await prepare.run('prepareLocalModpack',planArgs)).instance,'Corrected');
passed('invalid modpack name retains the original selection and accepts a corrected name');
assert.equal(persisted.getInstallRoot(),'/original/instance-root','Recovery keeps the original instance root');
browser.setHeaderCollapsed(true);assert.equal(browser.headerCollapsed_,true);
browser.setHeaderCollapsed(false);assert.equal(browser.headerCollapsed_,false);
assert.deepEqual(browserLayoutCalls,['freeze','reset','freeze','reset'],'每次真实筛选开关均先冻结并复位布局');
assert.equal(browser.queryInput_,'pack query');assert.equal(browser.loaderInput_,'forge');
passed('new online/local packs follow settings root; recovery retains original instance and filter toggle preserves search/selection without scrolling results');

const Sync=methodClass('entry/src/main/ets/pages/Index.ets',['syncStatusFromRegistry_'],{...U,ActivityCategory:{MODPACK:'modpack'}});
let views=[];const sync=new Sync();let finished=0;Object.assign(sync,{registry:{listAll:()=>views},registryTerminalProjection_:new Map(),applyModpackResult_(){finished++;},scanVersions(){}});
views=[{id:'modpack:identity',category:U.TaskCategory.MODPACK,state:U.UnifiedTaskState.DONE,startedAtMs:1,title:'Pack'}];sync.syncStatusFromRegistry_();
views=[{...views[0],startedAtMs:2}];sync.syncStatusFromRegistry_();assert.equal(finished,2);
passed('each attempt completes its activity/configuration/refresh notification exactly once');

// DS02：覆盖阶段自身中断，与“覆盖全部完成后的文件补齐”不同。恢复必须保留用户改动，
// 用户恢复原字节后允许继续，并保持 client-overrides 对基础层的合法覆盖顺序。
archiveFormat='modrinth';archiveManifest=mr('OverrideRecovery');overrides={'overrides/config/a.cfg':'PACK-A','overrides/config/b.cfg':'PACK-B',
  'client-overrides/config/a.cfg':'CLIENT-A'};req=request('override-recovery');
const originalCopy=io.copyFile;let copied=0;
io.copyFile=async(src,dst)=>{if(src.endsWith('/b.cfg'))throw new Error('second override failed');copied++;return originalCopy(src,dst);};
installer=new I.ModpackInstaller();await assert.rejects(installer.installFromArchive(req),/second override/);session=installer.getSession();
const recoveryConfig=req.mcDir+'/versions/OverrideRecovery/config/a.cfg';
assert.equal(fs.readFileSync(recoveryConfig,'utf8'),'PACK-A');fs.writeFileSync(recoveryConfig,'USER-EDIT');io.copyFile=originalCopy;
await assert.rejects(new I.ModpackInstaller().installFromArchive({...req,sessionId:session.id}),/用户修改/);
assert.equal(fs.readFileSync(recoveryConfig,'utf8'),'USER-EDIT');fs.writeFileSync(recoveryConfig,'PACK-A');
await new I.ModpackInstaller().installFromArchive({...req,sessionId:session.id});
assert.equal(fs.readFileSync(recoveryConfig,'utf8'),'CLIENT-A');
passed('interrupted overrides preserve user edits and resume ordered client overrides after conflict resolution');

// 激活已完成、committed 记录还没刷盘：通过写前摘要识别，不重复复制、不误报用户冲突。
archiveManifest=mr('OverrideCommit');overrides={'overrides/config/a.cfg':'COMMITTED'};req=request('override-commit');
const committedConfig=req.mcDir+'/versions/OverrideCommit/config/a.cfg';const originalOpen=io.openSync;let journalFault=true;
io.openSync=(p,flags)=>{if(journalFault&&p.endsWith('/session.json.writing')&&fs.existsSync(committedConfig))throw new Error('override commit receipt fault');return originalOpen(p,flags);};
installer=new I.ModpackInstaller();await assert.rejects(installer.installFromArchive(req),/commit receipt fault/);session=installer.getSession();
journalFault=false;io.openSync=originalOpen;copied=0;io.copyFile=async(src,dst)=>{copied++;return originalCopy(src,dst);};
await new I.ModpackInstaller().installFromArchive({...req,sessionId:session.id});io.copyFile=originalCopy;
assert.equal(copied,0);assert.equal(fs.readFileSync(committedConfig,'utf8'),'COMMITTED');
passed('write-ahead override receipt recovers rename-before-commit without recopying');

// 平板实测，77 个清单文件已激活，两个覆盖任务第一次建立相同父目录时误判非目录。
// 首个 stat 观察到不存在后，让另一个写入者恰在返回前创建，再模拟系统 mkdir 的 EEXIST。
{
  const input=request('mkdir-race'),dir=input.mcDir+'/versions/DirectoryRace/config/together';
  archiveManifest=mr('DirectoryRace');overrides=Object.fromEntries(Array.from({length:16},(_,i)=>['overrides/config/together/'+i+'.cfg','item'+i]));
  const stat=io.statSync,mkdir0=io.mkdirSync;
  let raced=false,collision=0;
  io.statSync=p=>{
    try{return stat(p);}catch(error){
      if(p===dir&&!raced&&error.code==='ENOENT'){raced=true;mkdir(p);}
      throw error;
    }
  };
  io.mkdirSync=(p,recursive)=>{
    if(p===dir&&raced&&fs.existsSync(p)){collision++;throw Object.assign(new Error('File exists'),{code:'EEXIST'});}
    return mkdir0(p,recursive);
  };
  try{
    const result=await new I.ModpackInstaller().installFromArchive(input);
    assert.equal(result.missing.length,0);assert.ok(raced);assert.equal(collision,1);
    for(let i=0;i<16;i++)assert.equal(fs.readFileSync(dir+'/'+i+'.cfg','utf8'),'item'+i);
    // 设备使用数字错误码。mkdir 报已存在时必须重新读取类型，不能仅凭错误码放行。
    const sibling=dir+'/sibling';
    io.statSync=p=>{if(p===sibling&&!fs.existsSync(p))throw Object.assign(new Error('absent'),{code:13900002});return stat(p);};
    io.mkdirSync=p=>{mkdir(p);throw Object.assign(new Error('File exists'),{code:13900015});};
    common.ensureDirSync(sibling);assert.ok(fs.statSync(sibling).isDirectory());
    io.mkdirSync=()=>{throw Object.assign(new Error('stale EEXIST'),{code:13900015});};
    assert.throws(()=>common.ensureDirSync(dir+'/disappeared'),/stale EEXIST/);
    const conflict=dir+'/existing';fs.writeFileSync(conflict,'owned');
    assert.throws(()=>common.ensureDirSync(conflict),/非目录/);
    assert.equal(fs.readFileSync(conflict,'utf8'),'owned');
    const denied=dir+'/denied';let attempted=false;
    io.statSync=p=>{if(p===denied)throw Object.assign(new Error('stat denied'),{code:13900012});return stat(p);};
    io.mkdirSync=(p,recur)=>{attempted=true;return mkdir0(p,recur);};
    assert.throws(()=>common.ensureDirSync(denied),/stat denied/);assert.equal(attempted,false);
    io.statSync=stat;
    io.mkdirSync=()=>{throw Object.assign(new Error('disk full'),{code:'ENOSPC'});};
    assert.throws(()=>common.ensureDirSync(dir+'/full'),/disk full/);
    io.mkdirSync=p=>{mkdir(p);throw Object.assign(new Error('write denied'),{code:'EACCES'});};
    assert.throws(()=>common.ensureDirSync(dir+'/denied-during-write'),/write denied/);
    io.mkdirSync=p=>{fs.writeFileSync(p,'kept');throw Object.assign(new Error('File exists'),{code:'EEXIST'});};
    assert.throws(()=>common.ensureDirSync(dir+'/new-file'),/非目录|File exists/);
    assert.equal(fs.readFileSync(dir+'/new-file','utf8'),'kept');
  }finally{io.statSync=stat;io.mkdirSync=mkdir0;}
  passed('parallel override parent race accepts a new directory, preserves files and reports I/O errors');
}
// 跨 128 个写前记录、跨目录、跨作者覆盖层，后层替换同名配置只计一次最终字节。
{
  const input=request('layer-window'),points=[];
  archiveManifest=mr('LayerWindow');overrides=Object.fromEntries(Array.from({length:145},(_,i)=>['overrides/config/p'+i+'.txt','a'+i]));
  overrides['client-overrides/config/p3.txt']='replaced';
  overrides['client-overrides/options.txt']='last';
  const run=new I.ModpackInstaller();
  const outcome=await run.installFromArchive({...input,onPhase:p=>{if(p.phase==='overrides'&&p.total)points.push([p.current,p.total,p.innerProgress]);}});
  const dst=input.mcDir+'/versions/'+outcome.versionName;
  const snap=Snapshot.readModpackSnapshot(dst);
  assert.equal(snap.overrideFiles.length,146);
  assert.equal(fs.readFileSync(dst+'/config/p3.txt','utf8'),'replaced');
  assert.equal(fs.readFileSync(dst+'/options.txt','utf8'),'last');
  assert.ok(points.length>9);assert.ok(points.every(([n,total,p],i)=>total===147&&(!i||n>=points[i-1][0])&&p===n/total));
  assert.deepEqual(points.at(-1),[147,147,1]);
  passed('multi-layer delivery keeps one stable denominator through checkpoint boundaries and preserves final ordering');
}

// 批内取消不得在 worker 仍写入时放行后继，也不等 128 件全部结束才响应。
{
  const input=request('batch-pause'),entered=deferred(),release=deferred();
  archiveManifest=mr('BatchPause');overrides=Object.fromEntries(Array.from({length:145},(_,i)=>['overrides/config/item'+i+'.cfg','x'+i]));
  const original=new Task({...input,title:'BatchPause'}),copy=io.copyFile;
  let copies=0,finished=false;
  io.copyFile=async(src,dst)=>{if(src.endsWith('.cfg')&&++copies===1){entered.resolve();await release.promise;}await copy(src,dst);};
  const running=registry.enqueue(original).finally(()=>{finished=true;});
  try{
    await entered.promise;
    const stopping=registry.pause(original.view.id);await turn();assert.equal(finished,false);
    assert.equal(registry.runningIds_.length,1);release.resolve();await stopping;await running;
    assert.equal(original.view.state,'paused');assert.ok(copies>0&&copies<=16);
    const count=copies;await registry.resume(original.view.id);
    assert.equal(original.view.state,'done');assert.equal(copies,145);
    assert.equal(original.view.verifiedFiles,145);assert.equal(original.getSession().overrideFiles.length,145);
    assert.equal(fs.readFileSync(input.mcDir+'/versions/BatchPause/config/item144.cfg','utf8'),'x144');
    assert.ok(count<copies);
  }finally{release.resolve();await running.catch(()=>{});io.copyFile=copy;overrides={};}
  passed('pause waits for its live writer, stops at a bounded group and resumes each delivered override once');
}

// 真实两个文件槽分别处于写入等待和失败时，父任务必须等待活跃写入者；恢复只补没有发布的部分。
{
  const input=request('pair-fault'),release=deferred(),failed=deferred();
  archiveManifest=mr('PairFault');overrides=Object.fromEntries(Array.from({length:16},(_,i)=>['overrides/config/p'+i+'.cfg','v'+i]));
  const run=new I.ModpackInstaller(),copy=io.copyFile,dest=input.mcDir+'/versions/PairFault/config/';
  let entries=0,active=0,peak=0,finished=false,timeout;
  const published=new Map();
  io.copyFile=async(src,dst)=>{
    if(!src.endsWith('.cfg'))return copy(src,dst);
    const n=++entries;active++;peak=Math.max(peak,active);
    try{
      if(n===1)await release.promise;
      if(n===2){failed.resolve();throw new Error('second writer failed');}
      await copy(src,dst);published.set(src,(published.get(src)??0)+1);
    }finally{active--;}
  };
  const result=run.installFromArchive(input).then(()=>null,error=>error).finally(()=>{finished=true;});
  try{
    await Promise.race([failed.promise,new Promise((_,reject)=>{timeout=setTimeout(()=>reject(new Error('second writer did not enter')),5000);})]);
    await turn();await turn();assert.equal(finished,false);assert.equal(active,1);assert.equal(peak,2);
    release.resolve();assert.match((await result).message,/second writer failed/);assert.equal(active,0);
    assert.ok(published.size>0&&published.size<16);
    await new I.ModpackInstaller().installFromArchive({...input,sessionId:run.getSession().id});
    assert.equal(published.size,16);assert.ok([...published.values()].every(n=>n===1));
    for(let i=0;i<16;i++)assert.equal(fs.readFileSync(dest+'p'+i+'.cfg','utf8'),'v'+i);
  }finally{clearTimeout(timeout);release.resolve();await result;io.copyFile=copy;overrides={};}
  passed('parallel override failure joins the other writer and resumes without recopying its committed files');
}

// 新目标在复制期间出现，最终的空目标复核不得被仅在规划阶段执行的检查代替。
{
  const input=request('new-target-conflict'),dest=input.mcDir+'/versions/NewTargetConflict/config/a.cfg',copy=io.copyFile;
  archiveManifest=mr('NewTargetConflict');overrides={'overrides/config/a.cfg':'PACK'};
  io.copyFile=async(src,dst)=>{await copy(src,dst);if(src.endsWith('/a.cfg'))fs.writeFileSync(dest,'USER');};
  try{
    await assert.rejects(new I.ModpackInstaller().installFromArchive(input),/覆盖目标在提交前发生变化/);
    assert.equal(fs.readFileSync(dest,'utf8'),'USER');
  }finally{io.copyFile=copy;overrides={};}
  passed('a new target created during staging survives the final publication check');
}

// 排在第三批的大文件提前开始传输，写入实例及最终收据仍遵守作者原清单。
{
  const input=request('heavy-early'),files=Array.from({length:194},(_,i)=>mrFile('small-'+i+'.jar'));
  const big=mrFile('last-big.jar','required','z'.repeat(8*1024*1024));files.push(big);
  archiveManifest=mr('HeavyEarly',files);overrides={};const first=downloaded.length;
  await new I.ModpackInstaller().installFromArchive(input);
  const batches=downloaded.slice(first).filter(v=>v.name.startsWith('modpack-files:'));
  assert.equal(batches.length,3);assert.ok(batches.every(v=>v.files.length<=96));
  assert.equal(path.basename(batches.find(v=>v.name.endsWith(':0')).files[0].localPath),'last-big.jar');
  const snap=Snapshot.readModpackSnapshot(input.mcDir+'/versions/HeavyEarly');
  assert.deepEqual(Array.from(snap.installedFiles),files.map(v=>v.path));
  bodies.delete(big.downloads[0]);passed('large items start in the first native batch and activation still follows the manifest');
}

/** 无可选内容的包沿生产 Registry 连续完成；名称来自入队值，外部草稿改变不影响任务。 */
archiveManifest=mr('Author Name',[mrFile('continuous.jar')]);overrides={};
req={...request('continuous'),versionName:'Sheet Name'};task=new Task({...req,title:'Store Name'});
req.versionName='Later Edit';await registry.enqueue(task);await turn();
assert.equal(task.view.state,U.UnifiedTaskState.DONE);assert.equal(task.view.requiresConfirmation,false);
assert.equal(task.getResult().versionName,'Sheet Name');assert.equal(task.getSession().plan.name,'Author Name');
assert.equal(task.getInstallName(),'Sheet Name');
passed('required-only pack installs continuously with captured sheet name and original author name');

/** 可选项等待期间关闭进程，用来源与会话恢复同一名称，不要求重新命名。 */
archiveManifest=mr('Persistent Author',[mrFile('choice.jar','optional')]);req={...request('persisted-name'),versionName:'Saved Choice'};
task=new Task({...req,title:'Store Name'});await registry.enqueue(task);await turn();
assert.equal(task.view.requiresConfirmation,true);let restoredTask=new Task({...req,versionName:undefined,title:'Store Name'});
await restoredTask.start();assert.equal(restoredTask.getInstallName(),'Saved Choice');
restoredTask.setOptionalSelected(restoredTask.optionalFiles()[0],true);restoredTask.confirmSelection();await restoredTask.start();
assert.equal(restoredTask.getResult().versionName,'Saved Choice');assert.equal(restoredTask.getSession().plan.name,'Persistent Author');
assert.equal(I.validateModpackVersionName(''), '版本名称不能为空');
assert.ok(I.validateModpackVersionName('bad/name').length>0);assert.equal(I.validateModpackVersionName('我的整合包'),'');
passed('name intent survives pending optional selection and restart; invalid manual names remain rejected');

/** 模拟私有缓存与外部实例为两个设备：跨根 rename 必须失败，同目录发布继续正常。 */
archiveManifest=mr('CrossVolume',[mrFile('volume.jar')]);overrides={'overrides/config/volume.cfg':'external config'};
req=request('cross-volume');const originalRename=io.renameSync;let forbiddenCrossRenames=0;
io.renameSync=(source,target)=>{
  if(source.startsWith(req.filesDir+'/')&&target.startsWith(req.mcDir+'/')){
    forbiddenCrossRenames++;throw new Error('Cross-device link');
  }
  return originalRename(source,target);
};
try{
  const result=await new I.ModpackInstaller().installFromArchive({...req,iconUrl:'https://example.invalid/icon'});
  const installed=req.mcDir+'/versions/'+result.versionName;
  assert.ok(fs.existsSync(installed+'/mods/volume.jar'));assert.equal(fs.readFileSync(installed+'/config/volume.cfg','utf8'),'external config');
  assert.ok(fs.existsSync(installed+'/'+Snapshot.MODPACK_ICON_FILE));assert.equal(forbiddenCrossRenames,0);
}finally{io.renameSync=originalRename;}
passed('private-cache to external-instance publication copies/verifies locally; content, overrides and icon never rename across devices');

/** CF 地图的目录发布也必须留在 saves 文件系统，不能只修复普通模组的单文件 rename。 */
archiveFormat='curseforge';archiveManifest={manifestType:'minecraftModpack',manifestVersion:1,name:'WorldVolume',version:'1',
  minecraft:{version:'1.20.1',modLoaders:[{id:'fabric-0.16.0',primary:true}]},files:[{projectID:900,fileID:901,required:true}],overrides:'overrides'};
overrides={};req=request('world-volume');bodies.set('https://example.invalid/world.zip',worldArchiveBytes);
io.renameSync=(source,target)=>{if(source.startsWith(req.filesDir+'/')&&target.startsWith(req.mcDir+'/'))throw new Error('Cross-device link');return originalRename(source,target);};
try{
  const result=await new I.ModpackInstaller().installFromArchive({...req,resolveCfFile:async()=>({filename:'World.zip',targetDirectory:'saves',
    urls:['https://example.invalid/world.zip'],sha1:digest(worldArchiveBytes),size:worldArchiveBytes.length})});
  assert.equal(fs.readFileSync(req.mcDir+'/versions/'+result.versionName+'/saves/World/level.dat','utf8'),'world data');
}finally{io.renameSync=originalRename;}
passed('map extraction and world-directory activation stay on the external saves filesystem');

/** 复制增加异步边界，目标在复制期间出现时必须保留用户文件，并记录可补齐缺失。 */
archiveFormat='modrinth';archiveManifest=mr('CopyRace',[mrFile('race.jar')]);req=request('copy-race');
const copyBeforeRace=io.copyFile;io.copyFile=async(source,target)=>{await copyBeforeRace(source,target);
  if(source.includes('/files/mods/race.jar'))fs.writeFileSync(req.mcDir+'/versions/CopyRace/mods/race.jar','USER-CREATED');};
try{
  const result=await new I.ModpackInstaller().installFromArchive(req);
  assert.equal(fs.readFileSync(req.mcDir+'/versions/CopyRace/mods/race.jar','utf8'),'USER-CREATED');
  assert.equal(result.missing.length,1);assert.match(result.missing[0].reason,/复制期间/);
}finally{io.copyFile=copyBeforeRace;}
passed('a user file created during target-side copying remains intact and becomes an explicit missing item');

// 部分交付任务仍在内存时重命名，补齐必须按安装身份定位新目录，不能误报用户删实例。
archiveManifest=mr('BeforeRename',[mrFile('rename.jar')]);overrides={};req=request('renamed-repair');failures=new Set(['rename.jar']);
task=new Task({...req,title:'BeforeRename',requireConfirmation:false});await task.start();session=task.getSession();
const renamedOld=req.mcDir+'/versions/BeforeRename',renamedNew=req.mcDir+'/versions/AfterRename';
fs.renameSync(renamedOld,renamedNew);fs.renameSync(renamedNew+'/BeforeRename.json',renamedNew+'/AfterRename.json');fs.renameSync(renamedNew+'/BeforeRename.jar',renamedNew+'/AfterRename.jar');
failures=new Set();await task.retry();assert.equal(task.view.state,U.UnifiedTaskState.DONE);assert.equal(task.getResult().versionName,'AfterRename');
assert.ok(fs.existsSync(renamedNew+'/mods/rename.jar'));assert.equal(fs.existsSync(renamedOld),false);
passed('hot repair discovers the renamed instance by install identity and fills its original missing file');

// 冷队列从未加载内存Session；清理前必须读持久owner，不能只删恢复工作根留下pending。
archiveManifest=mr('ColdPending',[mrFile('cold.jar')]);overrides={};req=request('cold-pending');afterBase=()=>{throw new Error('fixture stop after base');};
installer=new I.ModpackInstaller();await assert.rejects(installer.installFromArchive(req),/stop after base/);afterBase=undefined;session=installer.getSession();
assert.ok(fs.existsSync(req.mcDir+'/versions/ColdPending/'+Paths.MODPACK_PENDING_FILE));
await new I.ModpackInstaller().discard({...req,sessionId:session.id});assert.equal(fs.existsSync(req.mcDir+'/versions/ColdPending'),false);
assert.equal(fs.existsSync(Sessions.modpackWorkDir(req.filesDir,session.id)),false);
passed('cold queued cleanup loads the persistent owner and leaves no unlaunchable orphan pending instance');

// 同名实例或归属不符的 pending 可能包含用户世界；关闭会话只处理其恢复身份，不能递归删除版本目录。
archiveManifest=mr('ForeignOwner',[mrFile('foreign-owner.jar')]);overrides={};req=request('foreign-owner');
afterBase=()=>{throw new Error('fixture stop before owner replacement');};
installer=new I.ModpackInstaller();
await assert.rejects(installer.installFromArchive(req),/stop before owner replacement/);afterBase=undefined;
dir=req.mcDir+'/versions/ForeignOwner';
const foreignPending=dir+'/'+Paths.MODPACK_PENDING_FILE;
const foreignOwner=JSON.stringify({id:Lease.newVersionInstallOwner()});
fs.writeFileSync(foreignPending,foreignOwner);
mkdir(dir+'/saves/world');fs.writeFileSync(dir+'/saves/world/level.dat','foreign user world');
await abandonModpackRecovery(req.filesDir,req.sessionId,'install');
assert.equal(fs.readFileSync(foreignPending,'utf8'),foreignOwner);
assert.equal(fs.readFileSync(dir+'/saves/world/level.dat','utf8'),'foreign user world');
assert.equal(reloadedSessions.listModpackRecovery(req.filesDir).length,0);
passed('abandon with a conflicting instance owner preserves the other pending marker and user world');

console.log('Modpack regression passed: '+cases.length+' groups; summary '+path.join(reportRoot,'summary.json'));
} catch(error) {
  failure=error;
  throw error;
} finally {
  // 所有生产异步方法和故障恢复断言结束后才关闭 scope；任何非零退出也保留原始夹具。
  // 汇总位于 scope 外，回收游戏 JAR/会话后仍保留本轮断言结论与原现场路径。
  const summary={checkedAt:new Date().toISOString(),state:failure||process.exitCode?'FAIL':'PASS',
    total:cases.length,cases,fixture,keepRequested:process.env.AMCL_KEEP_TEST_OUTPUT==='1',
    ...(failure?{error:failure.stack??String(failure)}:{})};
  const report=path.join(reportRoot,'summary.json');
  fs.writeFileSync(report,JSON.stringify(summary,null,2)+'\n');
  try {await scope.close({success:summary.state==='PASS'});}
  catch(error) {
    // 资源/目录身份收尾失败不能变成静默成功，原现场由生命周期保留供复核。
    fs.writeFileSync(report,JSON.stringify({...summary,state:'FAIL',cleanupError:error.stack??String(error)},null,2)+'\n');
    throw error;
  }
}
