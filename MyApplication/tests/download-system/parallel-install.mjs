// 只控制阶段的完成、失败和传输回调，执行生产依赖图、进度聚合、索引解析和共享协调器。
// 用可手动推进的 Promise 判定先后关系，网络快慢或定时器精度不能让顺序执行误过。
import assert from 'node:assert/strict';

const turn=()=>new Promise(resolve=>setImmediate(resolve));
function deferred(){
  let resolve,reject;
  const promise=new Promise((ok,fail)=>{resolve=ok;reject=fail;});
  return {promise,resolve,reject};
}

export async function runParallelInstallRegression({phaseApi,Shared,DM,McTask,RealMc,mcRoot,putLocal,hash,submitted,pass}){
  const {PhaseRunner,versionPhaseDependencies}=phaseApi;
  function scenario(loader){
    const names=['prepare','client','libraries','assets',...(loader==='vanilla'?[]:['modloader']),'merge'];
    const start=[],cancel=[],progress=[],jobs=new Map(),hooks=new Map();
    const phases=names.map(name=>{
      const job=deferred();
      jobs.set(name,job);
      return {name,weight:1,run(ctx,report){start.push(name);hooks.set(name,report);return job.promise;},
        async cancel(cleanup){cancel.push([name,cleanup]);}};
    });
    const runner=new PhaseRunner(phases,{},versionPhaseDependencies(loader));
    let finished=false;
    const result=runner.run(p=>progress.push(p)).then(()=>null,e=>e).finally(()=>{finished=true;});
    return {start,cancel,progress,runner,result,finished:()=>finished,
      report(name,fraction){hooks.get(name)({phase:name,progress:fraction,speedBps:0,message:''});},
      async done(name){jobs.get(name).resolve();await turn();},
      async fail(name,message){jobs.get(name).reject(new Error(message));await turn();}};
  }
  for(const loader of ['vanilla','fabric','quilt','forge','neoforge']){
    const s=scenario(loader);
    assert.deepEqual(s.start,['prepare']);
    await s.done('prepare');
    const early=['fabric','quilt'].includes(loader);
    assert.deepEqual(s.start,['prepare','client','libraries','assets',...(early?['modloader']:[])]);
    s.report('libraries',0.5);s.report('assets',0.25);
    assert.equal(s.progress.at(-1).progress,1.75/(loader==='vanilla'?5:6));
    await s.done('client');
    assert.equal(s.start.includes('modloader'),loader!=='vanilla');
    const count=s.progress.length;
    s.report('client',0);
    assert.equal(s.progress.length,count);
    await s.done('libraries');
    if(loader!=='vanilla')await s.done('modloader');
    s.report('assets',1);
    assert.equal(s.start.includes('merge'),false);
    await s.done('assets');
    assert.equal(s.start.at(-1),'merge');assert.equal(s.finished(),false);
    await s.done('merge');assert.equal(await s.result,null);assert.equal(s.progress.at(-1).progress,1);
  }
  pass('五种安装按真实依赖并发，Forge 系列等 JAR，各分支真正结束后才合并，迟到进度无效');
  {
    const s=scenario('fabric');
    await s.done('prepare');await s.fail('libraries','bad library');
    assert.deepEqual(s.cancel,[['client',false],['assets',false],['modloader',false]]);
    await s.fail('assets','cancelled');await s.done('modloader');
    assert.equal(s.finished(),false);
    await s.done('client');assert.equal((await s.result).message,'bad library');
    assert.equal(s.runner.getFailedPhase(),'libraries');assert.equal(s.runner.getState(),'Failed');
    assert.equal(s.start.includes('merge'),false);
  }
  {
    const s=scenario('forge');await s.done('prepare');
    s.runner.cancel(true);s.runner.cancel(true);
    assert.deepEqual(s.cancel,[['client',true],['libraries',true],['assets',true]]);
    await s.done('client');await s.done('libraries');
    assert.equal(s.finished(),false);await s.done('assets');
    assert.match((await s.result).message,/已取消/);
    assert.equal(s.runner.getState(),'Cancelled');assert.equal(s.start.length,4);
  }
  {
    let started=false;
    const phase={name:'client',weight:1,async run(){started=true;}};
    await assert.rejects(new PhaseRunner([phase],{},{client:['client']}).run(()=>{}),/依赖/);
    assert.equal(started,false);
  }
  pass('失败保留首错并等待在途分支退出，连点取消幂等，取消或非法依赖不能触发后续安装');
  {
    const task=new McTask('26.4','fabric','0.20.1','overlap-progress',mcRoot,mcRoot);
    const install=task.getTask();
    const report=(phase,progress,done,total,speedBps,status='running')=>
      install.handlePhaseProgress({phase,status,progress,phaseProgress:done/total,bytesDone:done,bytesTotal:total,
        speedBps,etaSeconds:2,message:phase,current:done,total});
    report('client',0.1,40,80,20);report('assets',0.2,10,30,10);
    assert.equal(task.view.bytesDone,50);assert.equal(task.view.bytesTotal,110);
    assert.equal(task.view.speedBps,30);assert.equal(task.view.etaSeconds,-1);
    assert.equal(task.view.filesTotal,31);assert.equal(task.view.filesDone,10);
    report('assets',0.6,30,30,0,'done');assert.equal(task.view.speedBps,20);
    assert.equal(task.view.bytesTotal,80);assert.equal(task.view.etaSeconds,2);
    assert.equal(task.view.processedBytes,70);assert.equal(task.view.plannedBytes,110);
    report('assets',0.2,2,30,300);assert.equal(task.view.bytesTotal,80);
    report('client',1,80,80,0,'done');assert.equal(task.view.progress,99);assert.equal(task.view.bytesTotal,0);
    // 合并中在途量归零，但已验证的两个分支不能随之清空。合并本身没有文件或下载字节可再加。
    assert.equal(task.view.verifiedBytes,110);assert.equal(task.view.verifiedFiles,31);
    report('merge',1,1,1,0,'done');install.phase='done';install.progress=100;install.notify();
    assert.equal(task.view.bytesDone,110);assert.equal(task.view.bytesTotal,110);
    assert.equal(task.view.filesDone,31);assert.equal(task.view.filesTotal,31);assert.equal(task.view.speedBps,0);
    assert.equal(task.view.etaSeconds,-1);assert.equal(task.view.progressEstimated,false);
    assert.equal(task.dlState.bytesDone,110);assert.equal(task.dlState.bytesTotal,110);
    assert.equal(task.getMaxBytesEver(),110);
  }
  pass('并发卡片汇总活动分支的速度和字节，JAR 只计一件，提交前封顶 99%');
  pass('任务交付与当前下载分开统计，合并不丢失已验收字节和文件，也不算成一个新文件');
  const objects={};
  for(let i=0;i<5404;i++)objects['音效/'+i]={hash:hash(String(i)),size:i+1};
  objects.alias=objects['音效/0'];
  const body=JSON.stringify({objects});
  putLocal('assets/indexes/large.json',body);
  const version={id:'26.4',libraries:[],assetIndex:{id:'large',sha1:hash(body),size:Buffer.byteLength(body),
    url:'https://example.invalid/assets/large'}};
  const oldLength=submitted.length;
  const dl=new RealMc(mcRoot);
  const preparing=dl.downloadAssets(version);
  assert.equal(submitted.length,oldLength);
  await preparing;
  const spec=submitted.at(-1);
  assert.equal(spec.objectBatch.count,5404);assert.equal(spec.files.length,0);
  assert.equal(spec.objectBatch.rows.split('\n').length,5404);
  const cancelling=new RealMc(mcRoot);
  const pending=cancelling.downloadAssets(version);cancelling.cancel();
  await assert.rejects(pending,/已取消/);assert.equal(submitted.length,oldLength+1);
  pass('5405 个含中文名称的索引项去重成 5404 件，等待期间取消不提交传输');
  const transfers=[],cancelled=[];
  const coordinator=new Shared({run(plan,progress){
    const job=deferred(),view=new DM.DownloadTaskView();
    view.taskId=transfers.length+1;view.filesTotal=plan.objectBatch?.count??plan.files.length;
    transfers.push({job,view,plan,progress});progress(view);return job.promise;
  },cancel(id){cancelled.push(id);return true;},purge(){return true;}});
  let initial,peer;
  const first=coordinator.run(spec,v=>{initial=v;}).catch(e=>e);
  // 整份索引按一个批次登记。常规路径无需提前创建 5404 个路径、身份及订阅对象。
  const batch=spec.objectBatch;
  assert.equal(batch.totalBytes,5404*5405/2);
  assert.equal(coordinator.paths_.size,0);assert.equal(coordinator.compact_.size,1);
  let identical;
  const twin=coordinator.run(spec,v=>{identical=v;});
  assert.equal(transfers.length,1);assert.equal(coordinator.paths_.size,0);
  assert.equal(identical.filesTotal,5404);assert.equal(identical.bytesTotal,batch.totalBytes);
  const digest=objects.alias.hash;
  const relative=digest.slice(0,2)+'/'+digest;
  const same={localPath:batch.root+'/'+relative,allowedRoot:batch.root,urls:batch.bases.map(base=>base+relative),
    check:{sha1:digest,size:1},orderedVersionDownload:batch.ordered};
  const part=coordinator.run({name:'subset',files:[same]},v=>{peer=v;});
  assert.equal(coordinator.paths_.size,0,'一个子订阅不应还原全批路径表');
  assert.equal(transfers.length,1);
  await assert.rejects(coordinator.run({name:'conflict',files:[{...same,check:{sha1:digest,size:11}}]}),/不兼容/);
  const more=hash('extra');
  const mixed=coordinator.run({...spec,objectBatch:{...batch,count:2,rows:digest+'1\n'+more+'2'}});
  assert.equal(transfers[1].plan.objectBatch.count,1);assert.equal(transfers[1].plan.objectBatch.rows,more+'2');
  const job=transfers[0];
  job.view.filesDone=7;job.view.progress=0.9;job.progress(job.view);
  assert.equal(initial.filesDone,7);assert.equal(peer.progressEstimated,true);
  assert.equal(coordinator.cancel(initial.taskId),true);
  assert.match((await first).message,/已取消/);assert.deepEqual(cancelled,[]);
  for(const {view,job} of transfers){
    view.finished=true;view.success=true;view.filesDone=view.filesTotal;job.resolve(view);
  }
  assert.equal((await twin).filesDone,5404);assert.equal((await part).success,true);assert.equal((await mixed).success,true);
  assert.equal(coordinator.paths_.size,0);assert.equal(coordinator.identities_.size,0);
  await assert.rejects(coordinator.run({...spec,objectBatch:{...batch,count:2,rows:digest+'1\n'+digest+'1'}}),/重复/);
  await assert.rejects(coordinator.run({...spec,objectBatch:{...batch,count:1,rows:'../bad'}}),/非法/);
  assert.equal(transfers.length,2);
  assert.equal(coordinator.compact_.size,0);
  const bad=new Shared({run(){return Promise.reject(new Error('invalid asset object batch'));},
    cancel(){return true;},purge(){return true;}});
  await assert.rejects(bad.run(spec),/invalid asset object batch/);
  assert.equal(bad.compact_.size,0);assert.equal(bad.paths_.size,0);
  // 不能把空的逐文件索引当作整批成功，最后一人取消也必须真正等到 Native 停止。
  let stopped=false,last;
  const cancelOnly=coordinator.run(spec,v=>{last=v;}).catch(e=>{stopped=true;return e;});
  const lastJob=transfers.at(-1);
  assert.equal(coordinator.cancel(last.taskId),true);await turn();
  assert.equal(coordinator.cancel(last.taskId),true);
  lastJob.progress(lastJob.view);
  assert.equal(cancelled.filter(id=>id===lastJob.view.taskId).length,1,'取消连点和迟到的进度不能重复取消同一批次');
  assert.equal(stopped,false);assert.equal(cancelled.at(-1),lastJob.view.taskId);
  lastJob.job.reject(new Error('cancelled'));
  assert.match((await cancelOnly).message,/已取消/);assert.equal(coordinator.compact_.size,0);
  // 若普通文件先登记，整份清单也只能为缺少的部分建批，带失败详情的整批不能报成功。
  const firstSingle=coordinator.run({name:'before-assets',files:[same]});
  const singleJob=transfers.at(-1);
  assert.equal(coordinator.indexed_.size,1);
  let mixedPlanningId;
  const interrupted=coordinator.run(spec,v=>{mixedPlanningId=v.taskId;});
  assert.equal(coordinator.cancel(mixedPlanningId),true);
  await assert.rejects(interrupted,/已取消/);
  assert.equal(transfers.at(-1),singleJob,'跨表示求交被取消后不得启动剩余对象');
  const rest=coordinator.run(spec);
  assert.equal(transfers.at(-1),singleJob,'必须先等待后台交集，不在当前事件轮展开整批');
  for(let i=0;i<8&&transfers.at(-1)===singleJob;i++)await turn();
  const remaining=transfers.at(-1);
  assert.equal(coordinator.paths_.size,1,'只有先登记的一件普通文件需要路径记录');
  assert.equal(coordinator.compact_.size,1);
  assert.equal(remaining.plan.objectBatch.count,5403);
  assert.equal(remaining.plan.objectBatch.rows.includes(digest),false);
  for(const current of [singleJob,remaining]){
    const v=current.view;v.finished=true;v.success=true;v.filesDone=v.filesTotal;current.job.resolve(v);
  }
  assert.equal((await firstSingle).success,true);
  assert.equal((await rest).filesTotal,5404);
  assert.equal(coordinator.indexed_.size,0);
  // 同名同摘要的文件若另有限制，不能凭路径相交就订阅，更不能把剩余文件提前发给 Native。
  const restricted=coordinator.run({name:'one-connection',files:[{...same,maxConnections:1}]});
  const restrictedJob=transfers.at(-1);
  await assert.rejects(coordinator.run(spec),/不兼容/);
  assert.equal(transfers.at(-1),restrictedJob);
  restrictedJob.view.finished=true;restrictedJob.view.success=true;restrictedJob.view.filesDone=1;
  restrictedJob.job.resolve(restrictedJob.view);await restricted;
  assert.equal(coordinator.indexed_.size,0);
  pass('普通目标先行时后台求交，保留取消和传输约束，5403 件差集不重建逐文件路径表');
  let failedView;
  const failure=coordinator.run(spec,v=>{failedView=v;});
  const failedJob=transfers.at(-1);
  const why={localPath:same.localPath,basename:digest,triedUrls:[],lastError:{kind:'FileIo',message:'保存失败'}};
  failedJob.view.failedFiles=[why];failedJob.view.finished=true;
  failedJob.view.filesDone=failedJob.view.filesTotal;failedJob.progress(failedJob.view);
  failedJob.job.reject(new Error('保存失败'));
  await assert.rejects(failure,/保存失败/);
  assert.equal(failedView.failedFiles.length,1);assert.equal(failedView.failedFiles[0].localPath,same.localPath);
  assert.equal(coordinator.compact_.size,0);
  pass('普通文件先行时保留原写入者，批次失败归还精确的目标路径和原因');
  pass('整批首次和相同订阅只保留一份计划，拒绝和最后取消保留真实批次结果并释放索引');
  // 两个现代清单共享 2702 件，后台求交时可以先取消；原物理批次不能被新请求带走。
  const start=transfers.length;
  const firstPlan=coordinator.run(spec);
  const otherRows=batch.rows.split('\n').slice(2702);
  const newRows=Array.from({length:2702},(_,i)=>hash('adjacent-'+i)+'3');
  const other={...spec,objectBatch:{...batch,rows:otherRows.concat(newRows).join('\n'),
    totalBytes:otherRows.reduce((sum,row)=>sum+Number(row.substring(40)),0)+newRows.length*3}};
  let planningId;
  const cancelledPlanning=coordinator.run(other,v=>{planningId=v.taskId;});
  assert.equal(coordinator.cancel(planningId),true);
  await assert.rejects(cancelledPlanning,/已取消/);
  assert.equal(transfers.length,start+1);
  const nextPlan=coordinator.run(other);
  for(let i=0;i<8&&transfers.length===start+1;i++)await turn();
  assert.equal(transfers.length,start+2);
  assert.equal(coordinator.paths_.size,0);
  assert.equal(transfers[start+1].plan.objectBatch.rows,newRows.join('\n'));
  // 第一份索引中与第二个版本无关的失败不能污染第二个版本。
  const a=transfers[start],b=transfers[start+1];
  a.view.failedFiles=[why];a.view.filesDone=a.view.filesTotal;a.view.finished=true;a.progress(a.view);
  const failedFirst=assert.rejects(firstPlan,/保存失败/);a.job.reject(new Error('保存失败'));
  b.view.finished=true;b.view.success=true;b.view.filesDone=b.view.filesTotal;b.job.resolve(b.view);
  await failedFirst;
  const sibling=await nextPlan;
  assert.equal(sibling.verifiedBytes,other.objectBatch.totalBytes);assert.equal(sibling.verifiedFiles,5404);
  assert.equal(coordinator.compact_.size,0);assert.equal(coordinator.paths_.size,0);
  pass('两个 5404 件版本在后台求交，部分共享不还原两份路径表，取消和失败不污染邻居');
  pass('普通与紧凑批次交叉订阅只发缺失对象，文件数按引擎实报，取消一方保留其它订阅');
}
