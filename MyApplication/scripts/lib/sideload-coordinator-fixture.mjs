/**
 * 执行真实Coordinator/Repository/Registry/VM与AtomicWriter/Vault，平台边界替换为受控宿主。
 * 所有模拟沙箱I/O先验证最终路径在本轮独占fixture目录，不能碰用户真实材料或任意路径。
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import vm from 'node:vm';
import {fileURLToPath} from 'node:url';
import compiler from './ets-compiler.mjs';
import {createHostTestScope} from './host-test-lifecycle.mjs';
const project=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'../..');
// 显式输出目录只是父容器；本次导入仍新建独占运行域，成功后可安全删除整轮 case/JAR。
// 断言失败或 AMCL_KEEP_TEST_OUTPUT=1 保留整轮现场，不能清掉前序用例供失败分析的证据。
const lifecycle=createHostTestScope('sideload-owner-'),output=lifecycle.directory;
const deferred=()=>{let resolve;const promise=new Promise(r=>resolve=r);return{promise,resolve};};
const settle=async()=>{for(let i=0;i<4;i++)await new Promise(r=>setImmediate(r));};
const payload='d'.repeat(40),oldId='b'.repeat(32),oldNonce='c'.repeat(32);
const data=Buffer.from('unsigned candidate fixture'),sha=crypto.createHash('sha256').update(data).digest('hex');
const target={tag:'v2.0.0',versionCode:2,versionName:'2.0.0',product:'sideload',sha256:sha,sizeBytes:data.length,
 name:'amcl-v2.0.0-sideload-unsigned.hap',url:'https://github.com/LZZLHY/amcl/releases/download/v2.0.0/amcl-v2.0.0-sideload-unsigned.hap',legacyUniversal:false,
 websiteUrl:'https://amcl.lovedhy.cn/api/packages/files/'+sha+'/amcl-v2.0.0-sideload-unsigned.hap',
 mirrors:[{provider:'miawa',projectId:'amcl',ready:true,filePath:'amcl/v2.0.0/amcl-v2.0.0-sideload-unsigned.hap'}]};
const manifest={...target,delivery:{schema:1,ready:true,assets:[target]}};
/** 各case使用独立模块单例与虚拟Kit文件域；真实Writer仍循环写真实宿主文件。 */
async function fixture({productName='sideload',trialReply,trialNetworkError=false,journal,account='valid',applicationResponse,signingLookupFailure='',signingRequestFailure='',transientSigningFailures=0,profileIdentifier='installed-app',delayDownload=false,delaySign=false,signFailure=false,materialFailureCount=0,delayConnect=false,delayClose=false,connectFailOnce=false,signCommitFailure=false,expireMaterialFirst=false,delayLoginBegin=false,child=0,candidate=manifest,usableSigningJdks=['17'],runtimePlanPending=false,runtimePlanUnreadable=false,signingJdkNeedsPlanRecovery=false,runtimeRestoreFailure='',revokeProofKind='',initialEnvironment,initialIntent,initialFence,preferenceFactory,actualRuntimePlanProtocol=0}={}){
 // 每个用例可提供独立公开清单，用同一真实流水线覆盖同 code 的预览/返回场景。
 // 实际HAP字节及其包内元数据不随外部manifest对象变化；用于验证迟到输入不能重定向原件。
 const selectedAsset=structuredClone(candidate.delivery.assets[0]);
 let runtimePlanExists=runtimePlanPending,restoreAttempted=false;
 const physical=fs.mkdtempSync(path.join(output,'case-')),rows=new Map(),storage=new Map(),locks=new Set(),handles=new Map(),selectedUris=new Map();
 const pending=new Set(),timers=new Set(),mounted=new Set();let closing=false,coordinator;
 /**
  * 只观察实际异步方法的返回 Promise，不改变业务分支、文件隔离或断言顺序。
  * finally 返回值仍把拒绝交给原调用者；不能用吞拒绝的旁路监听掩盖未处理异常。
  */
 const track=promise=>{let observed;observed=promise.finally(()=>pending.delete(observed));pending.add(observed);return observed;};
 const trackMethods=object=>{
  for(const name of Object.getOwnPropertyNames(object)){
   const descriptor=Object.getOwnPropertyDescriptor(object,name),method=descriptor?.value;
   if(typeof method==='function'&&method.constructor.name==='AsyncFunction'){
    Object.defineProperty(object,name,{...descriptor,value:function(...args){return track(method.apply(this,args));}});
   }
  }
 };
 let synthetic=1000000;
 // 核实平台边界单独计数，AA 唤醒回归必须证明调用了旧执行权裁决，而没有重走下载/签名/派发。
 const counters={download:0,sign:0,dispatch:0,prepare:0,revoke:0,observe:0,complete:0,cleanup:0,ledgerEnds:0,
  leases:0,keygen:0,authRequests:0,connections:0,closeStarted:0,closeSettled:0},faults={rename:false,shortWrite:false};
 const fetchGate=deferred(),signGate=deferred(),connectionGate=deferred(),closeGate=deferred();
 const mapped=p=>{
  const virtual=String(p);assert(virtual==='/sandbox'||virtual.startsWith('/sandbox/'),'only fixture sandbox');
  const resolved=path.resolve(physical,virtual.slice('/sandbox'.length).replace(/^[/\\]+/,''));
  assert(resolved===physical||resolved.startsWith(physical+path.sep),'fixture path cannot escape');return resolved;
 };
 const kitfs={OpenMode:{READ_ONLY:1,READ_WRITE:2,WRITE_ONLY:4,CREATE:8,NOFOLLOW:16,TRUNC:32},
  accessSync:p=>fs.existsSync(mapped(p)),mkdirSync:(p,recursive=false)=>fs.mkdirSync(mapped(p),{recursive}),
  listFileSync:p=>fs.readdirSync(mapped(p)),statSync:p=>typeof p==='number'?(handles.get(p).directory?fs.statSync(handles.get(p).path):fs.fstatSync(p)):fs.statSync(mapped(p)),
  lstatSync:p=>fs.lstatSync(mapped(p)),
  readTextSync:p=>fs.readFileSync(mapped(p),'utf8'),
  renameSync:(a,b)=>{if(signCommitFailure&&String(b).endsWith('/transaction.json')&&fs.readFileSync(mapped(a),'utf8').includes('\"phase\":\"signing\"'))throw Error('ENOSPC signing fixture');if(faults.rename&&String(b).endsWith('/transaction.json'))throw Error('ENOSPC fixture');fs.renameSync(mapped(a),mapped(b));},
  unlinkSync:p=>fs.unlinkSync(mapped(p)),rmdirSync:p=>fs.rmdirSync(mapped(p)),
  openSync(p,mode=1){
   // 文档提供者只把 URI 授给 open；路径式 readTextSync 仍会失败，重现手机的 API 边界。
   const name=mapped(selectedUris.get(p)??p);if((mode&16)&&fs.existsSync(name)&&fs.lstatSync(name).isSymbolicLink())throw Error('NOFOLLOW fixture');
   const directory=fs.existsSync(name)&&fs.statSync(name).isDirectory();
   const fd=directory?++synthetic:fs.openSync(name,(mode&2)?'a+':(mode&8)?'w':(mode&4)?'r+':'r');
   const item={fd,path:name,directory,owned:false,tryLock(){if(locks.has(name))throw Error('EWOULDBLOCK fixture');locks.add(name);item.owned=true;}};
   handles.set(fd,item);return item;
  },
  closeSync(file){const fd=typeof file==='number'?file:file.fd,h=handles.get(fd);if(h?.owned)locks.delete(h.path);if(!h?.directory)fs.closeSync(fd);handles.delete(fd);},
  writeSync(fd,bytes){const b=Buffer.from(bytes);return fs.writeSync(fd,b,0,faults.shortWrite?Math.min(4,b.length):b.length);},
  readSync:(fd,buffer,options)=>fs.readSync(fd,Buffer.from(buffer),0,Math.min(options.length,faults.readChunk??Infinity),null),
  read:async(fd,buffer,options)=>fs.readSync(fd,Buffer.from(buffer),0,options.length,null),
  write:async(fd,buffer)=>fs.writeSync(fd,Buffer.from(buffer)),
  fsyncSync:fd=>{if(!handles.get(fd)?.directory)fs.fsyncSync(fd);}
 };
 fs.mkdirSync(mapped('/sandbox/sideload-update'),{recursive:true});
 if(journal)fs.writeFileSync(mapped('/sandbox/sideload-update/transaction.json'),JSON.stringify(journal));
 if(initialIntent)fs.writeFileSync(mapped('/sandbox/runtime-app-intent.json'),typeof initialIntent==='string'?initialIntent:JSON.stringify(initialIntent));
 if(initialFence)fs.writeFileSync(mapped('/sandbox/sideload-update/install-fence.json'),typeof initialFence==='string'?initialFence:JSON.stringify(initialFence));
 if(usableSigningJdks.length){fs.mkdirSync(mapped('/sandbox/jdk/17/lib/server'),{recursive:true});fs.writeFileSync(mapped('/sandbox/jdk/17/lib/server/libjvm.so'),'fixture');}
 let generatedId='';
 const kitUtil={Base64Helper:class{encodeToStringSync(v){return Buffer.from(v).toString('base64');}},generateRandomUUID:()=>crypto.randomUUID(),TextDecoder:class{decodeWithStream(b){return new TextDecoder().decode(b);}}};
 const hashKit={createMd(){const h=crypto.createHash('sha256');return{async update(v){h.update(v.data);},async digest(){return{data:new Uint8Array(h.digest())};}};}};
 const cache=new Map();let common,core,update,runtimePlanApi;
 // UID 与版本、载荷都是 bundle/resource 平台边界事实；不能直接写 Coordinator 的确认标志造成功。
 const environment={version:journal?.phase==='verified'?journal.asset.versionCode:1,versionName:journal?.phase==='verified'?journal.asset.versionName:'1.0.0',payload:journal?.phase==='verified'?payload:'old',uid:42};
 if(initialEnvironment)Object.assign(environment,initialEnvironment);
 const context={filesDir:'/sandbox',preferencesDir:'/sandbox/preferences',resourceManager:{getRawFileContentSync(name){
  if(name==='sideload/public-signing-templates.json')return new TextEncoder().encode(JSON.stringify({schema:1,templates:faults.signingTemplate?
   [{appIdSha256:crypto.createHash('sha256').update('installed-app').digest('hex'),privatePem:'fixture',csr:'fixture'}]:[]}));
  if(name==='product-profile.json')return new TextEncoder().encode(JSON.stringify({releaseKind:environment.releaseKind,sourceRevision:environment.payload,name:environment.product??'sideload',runtimeHostProtocols:environment.hostProtocols??[1,2]}));
  throw Error('签名流程意外读取其他运行时资源 '+name);
 }}};
 storage.set('uiAbilityContext',context);
 const diagnostics=[],trialRequests=[],trialDownloads=[],signingInputs=[];
 const native={downloadSteadyTime:()=>performance.now(),configureSideloadInstallRoot:()=>true,
  // 进程可观测性与真实系统同样区分存活、终止和未知。每个虚拟沙箱只由本用例所有。
  desktopProcessId:()=>101,desktopProcessAlive:pid=>pid===101||pid===102?1:pid===103?-1:0,
  acquireSideloadFileLease:()=>{if(kitfs.accessSync('/sandbox/sideload-update/install-fence.json'))return 0;counters.leases++;return counters.leases+1;},
  releaseSideloadFileLease(){counters.leases--;return true;},mcIsRunning:()=>false,desktopGameProcessState:()=>child,cancelSideloadPow(){},
  // 只替换 FFI 的真实硬件/文件处理，运行生产请求编排与 HUKS 读取。缺少 Java 也必须可签名。
  async runJavaProcessor(){throw Error('自更新不得再启动游戏 Java');},
  async sideloadSigningRequest(encoded){
   const request=JSON.parse(encoded);
   const material={keyAlias:'fixture',keyPassword:'test-only',storePassword:'test-only',signAlg:'SHA256withECDSA',p12Base64:Buffer.from('p12 fixture').toString('base64'),csr:'fixture CSR'};
   if(request.op==='generate'){counters.keygen++;return JSON.stringify(material);}
   if(request.op==='profile')return JSON.stringify({bundleName:'com.amcl.launcher',appIdentifier:profileIdentifier});
   if(request.op==='restore'){
    const input=request.request;assert.equal(input.provider,faults.signingTemplate?'bundled-template':'cached-key');
    counters.keyRestores=(counters.keyRestores??0)+1;
    if(!faults.signingTemplate)assert(input.saved.p12Base64);
    // 云端可能同时有另一项目的旧证书。模拟原生层按密钥匹配已创建项，不能因列表不止一行就再次申请。
    const matched=faults.matchCachedCert&&input.certificates.find(c=>c.objectId==='new-cert-object');
    const reuse=matched?{originalCertificateId:matched.id,
     originalCertificateValidFrom:Date.now()-120000,originalCertificateValidUntil:Date.now()+86400000}:{};
    return JSON.stringify({teamId:'fixture-team',originalAppId:input.appId,...reuse,...material});
   }
   if(request.op==='inspect'){
    counters.inspections=(counters.inspections??0)+1;
    if(signingJdkNeedsPlanRecovery)assert(counters.planRecovery>0,'先恢复原单槽，再检查目标');
    return JSON.stringify({inspected:true,releaseKind:selectedAsset.releaseKind,bundleName:'com.amcl.launcher',versionName:selectedAsset.versionName,versionCode:selectedAsset.versionCode,product:request.trial?'default':'sideload',minApi:20,deviceTypes:['phone'],sourceRevision:payload,runtimeHostProtocols:[1],runtimePlanProtocol:actualRuntimePlanProtocol});
   }
   assert.equal(request.op,'sign');assert.equal(request.job.sha256,selectedAsset.sha256);
   // 仅在内存留存待签原件和候选身份，绝不复制请求中的凭据、应用签名身份或设备信息。
   const {product,versionName,versionCode,sha256,sourceRevision}=request.job;
   signingInputs.push({input:request.input,product,versionName,versionCode,sha256,sourceRevision});
   assert.equal(request.job.sourceRevision,payload);assert(request.vault.material.p12Base64);
   counters.sign++;if(delaySign)await signGate.promise;if(signFailure)return JSON.stringify({error:true});
   if(faults.noSignedReceipt)return '';
   if(counters.sign<=materialFailureCount)return JSON.stringify({signed:false,verified:false,failureReason:'Profile expired'});
   const proof=request.vault.proof;counters.materialOrigin=proof.origin;
   const bytes=Buffer.from('signed fixture');const signedPath=path.posix.join(path.posix.dirname(request.input),'signed.hap');
   fs.writeFileSync(mapped(signedPath),bytes);
   return JSON.stringify({signed:true,verified:true,payloadIdentity:faults.foreignPayload?'0'.repeat(40):payload,
    sha256:crypto.createHash('sha256').update(bytes).digest('hex'),bytes:bytes.length,inputSha256:request.job.sha256,
    signatureValidFrom:Date.now()-60000,signatureValidUntil:Date.now()+3600000,signatureVerifiedAt:Date.now(),
    materialRevision:faults.foreignRevision?'f'.repeat(64):proof.revision,identityMode:'app-id',profileTrust:'system-installation-required'});
  }
 };
 const signingAlias='amcl_sideload_signing_v1',keys=new Map();
 /** 硬件cipher边界以真实宿主AES-GCM模拟；真实Vault的来源证明/写盘逻辑不替换。 */
 class HardwareCipher{
  constructor(alias){this.alias=alias;}
  async hasExistingKey(){
   if(faults.keyQuery&&this.alias===signingAlias)throw Error('fixture unavailable');
   return keys.has(this.alias);
  }
  async createMissingSigningKey(prepare){
   assert.equal(this.alias,signingAlias);assert(!keys.has(this.alias));prepare();
   assert(!keys.has(this.alias));keys.set(this.alias,crypto.randomBytes(32));counters.signingKeyCreated=(counters.signingKeyCreated??0)+1;
  }
  async encrypt(text,allowCreate=true){
   if(!keys.has(this.alias)){assert(allowCreate);keys.set(this.alias,crypto.randomBytes(32));}
   const key=keys.get(this.alias),iv=crypto.randomBytes(12),c=crypto.createCipheriv('aes-256-gcm',key,iv),bytes=Buffer.concat([c.update(text,'utf8'),c.final()]);return{iv:iv.toString('base64'),ciphertext:bytes.toString('base64'),tag:c.getAuthTag().toString('base64')};}
  async decrypt(blob){
   const key=keys.get(this.alias);if(!key)throw Error('签名域密钥缺失');
   const d=crypto.createDecipheriv('aes-256-gcm',key,Buffer.from(blob.iv,'base64'));d.setAuthTag(Buffer.from(blob.tag,'base64'));return Buffer.concat([d.update(Buffer.from(blob.ciphertext,'base64')),d.final()]).toString('utf8');}
 }
 // 授权平台边界逐次记录真实对象与begin。gate可控制URL返回/异常晚于关闭、重登及Runtime换代。
 let authObject,expiredCloud=false,createdCertificateName='';const authBegins=[],authSessions=[];
 class Auth{
  teamIds(){return['fixture-team'];}
  preferredTeamId(){return'fixture-team';}
  async request(url,_method,_team,body){counters.authRequests++;if(expireMaterialFirst&&!expiredCloud){expiredCloud=true;this.valid=false;account='expired';throw Error('华为登录已过期，请重新登录');}if(!this.valid)throw Error('华为登录已过期，请重新登录');
   // 只注入远端边界结果；应用响应校验、异常分类和 UI 状态均执行真实生产实现。
   if(url.includes('brief-info')){
    if(signingLookupFailure){const {SigningPreparationError}=load('entry/src/main/ets/sideload/SigningPreparationError.ets');throw new SigningPreparationError(signingLookupFailure,'签名服务暂不可用，请重试获取签名');}
    return applicationResponse??{appInfos:[{appId:'installed-app'}]};
   }
   if(signingRequestFailure||transientSigningFailures>0){transientSigningFailures--;const {SigningPreparationError}=load('entry/src/main/ets/sideload/SigningPreparationError.ets');throw new SigningPreparationError(signingRequestFailure||'service','签名服务暂不可用，请重试更新');}
   if(faults.certificateReply && url.includes('/cert/list')){
    counters.certificateQueries=(counters.certificateQueries??0)+1;
    return {certList:createdCertificateName?[{certName:createdCertificateName,id:'cert',certObjectId:'cert-object'}]:[]};
   }
   if(faults.certificateReply && url.endsWith('/cert/add')){
    generatedId=body.certName.slice('amcl_update_'.length);
    counters.certificateRequests=(counters.certificateRequests??0)+1;
    if(faults.certificateReply==='late-visible')createdCertificateName=body.certName;
    if(faults.certificateReply==='accepted')return {ret:{code:0}};
    const {SigningPreparationError}=load('entry/src/main/ets/sideload/SigningPreparationError.ets');
    if(faults.certificateReply==='quota')throw new SigningPreparationError('quota','调试证书数量已达上限（205389872）');
    throw new SigningPreparationError('service','签名服务响应暂不可用');
   }
   if(url.includes('/cert/list'))return{certList:[{certName:'amcl_update_'+generatedId,id:'cert',certObjectId:'cert-object'},
    ...(createdCertificateName?[{certName:createdCertificateName,id:'new-cert',certObjectId:'new-cert-object'}]:[])]};
   if(url.endsWith('/cert/add')){createdCertificateName=body.certName;counters.certificateCreates=(counters.certificateCreates??0)+1;return{};}
   if(url.includes('/device/list'))return{list:[{udid:'A'.repeat(64),id:'device'}]};
   if(url.includes('/provision/list'))return{list:[{provisionName:'amcl_update_'+generatedId,provisionFileUrl:'profile-object'}]};
   if(url.includes('/ide/test/provision/add')){assert.equal(body.appId,undefined,'original appId path must not claim a registered identifier');counters.profileCreates=(counters.profileCreates??0)+1;return{id:'profile',provisionFileUrl:'profile-object'};}
   if(url.endsWith('/v1/provision/add')){assert.equal(body.appId,'installed-app');counters.profileCreates=(counters.profileCreates??0)+1;return{provisionInfo:{provisionObjectId:'profile-object'}};}
   if(url.includes('/url/reapply'))return{urlsInfo:[{newUrl:'https://fixture.huawei.com/'+body.sourceUrls}]};throw Error('unexpected fixture RPC');}
  initialize(context){authObject=this;this.context=context;this.closeCount=0;authSessions.push(this);}
  async restore(){this.valid=account==='valid';return account;}
  signedIn(){return this.valid===true;}
  async begin(callback){
   this.close();const operation={auth:this,callback,gate:deferred()};authBegins.push(operation);
   if(delayLoginBegin){const result=await operation.gate.promise;if(result instanceof Error)throw result;if(typeof result==='string')return result;}
   return'https://cn.devecostudio.huawei.com/';
  }
  close(){this.valid=false;this.closeCount++;}
  static isExpired(e){return e.message==='华为登录已过期，请重新登录';}
 }
 let connectionChecks=0;class Connection{currentPort(){return 10178;}setDevicePort(){}async check(){connectionChecks++;counters.connections++;if(connectFailOnce&&connectionChecks===1)throw Error('debug disabled fixture');if(delayConnect)return connectionGate.promise;return'A'.repeat(64);}deviceUdid(){return'A'.repeat(64);}async close(){counters.closeStarted++;if(delayClose){if(delayConnect)await connectionGate.promise;await closeGate.promise;}counters.closeSettled++;}async command(){}async sendVerified(){}}
 let observation;
 /** Executor是安装平台边界；真实Fence仍持久写入，UI测试不执行设备bm。 */
 class Executor{
  constructor(){this.fence=new (load('entry/src/main/ets/sideload/InstallFence.ets').InstallFence)('/sandbox');}
  async prepare(i,g){g.assertCurrent();g.assertForeground();counters.prepare++;if(child!==0)throw Error('请先保存并退出所有游戏窗口');this.fence.arm(i);}
  async dispatch(i,commit,g){g.assertCurrent();g.assertForeground();commit();counters.dispatch++;return this.unknown(i);}
  unknown(i){return{kind:'unknown',safeToRelease:false,bmSubmitted:true,code:0,message:'待核实fixture',installId:i.installId,nonce:i.nonce};}
  async revoke(i){counters.revoke++;this.proof=revokeProofKind?{kind:revokeProofKind,safeToRelease:true,bmSubmitted:false,code:0,
    message:'可信未派发fixture',installId:i.installId,nonce:i.nonce}:this.unknown(i);return this.proof;}
  async observe(i){counters.observe++;this.proof=observation||this.unknown(i);return this.proof;}
  releaseProcessLeases(){}async cleanupPayload(){counters.cleanup++;}complete(i,p,installed){counters.complete++;assert.equal(p,this.proof);assert(p.safeToRelease);if(p.kind==='bms-success')assert(installed);this.fence.clear(i);}
 }
 // 平台替身也可能由 void 方法触发（例如 cancel 发出的 Connection.close）；同样登记其真实 Promise，
 // 避免只等生产 async 方法却漏掉连接的迟到 finally。每个 fixture 单独装饰自己的类与对象。
 for(const object of [kitfs,native,HardwareCipher.prototype,Auth.prototype,Connection.prototype,Executor.prototype])trackMethods(object);
 /** 相对导入保持真实业务源码；仅Kit/硬件/认证/JVM/HDC边界有替身。 */
 function load(file){
  if(cache.has(file))return cache.get(file);const exports={};cache.set(file,exports);
  let source=fs.readFileSync(path.join(project,file),'utf8');
  // 执行实际Content生命周期/窗口查询/连接方法；ArkUI声明式布局留给正常SDK检查与真实设备。
  // 仅去除首个@Builder之后的DSL并将struct作宿主class，窗口事件与业务方法正文不复制/改写。
  if(file==='entry/src/main/ets/components/SideloadUpdateContent.ets')source=source.slice(0,source.indexOf('  @Builder'))+'\n}\n';
  // 共用登录文件前段是生产几何函数；宿主只执行该原函数，后段ArkUI内容交给真实SDK和设备。
  if(file==='entry/src/main/ets/components/DeveloperLoginContent.ets')source=source.slice(0,source.indexOf('@Component'));
  source=source.replace('export struct SideloadUpdateContent','export class SideloadUpdateContent');
  const js=compiler.transpileModule(source,{compilerOptions:{module:compiler.ModuleKind.CommonJS,target:compiler.ScriptTarget.ES2020,experimentalDecorators:true}}).outputText;
  vm.runInNewContext(js,{exports,require(name){
   if(name==='commons')return common;if(name==='feature_core')return core;if(name==='update')return update;
   if(name==='account')return{HuksAesGcm256Provider:HardwareCipher};if(name==='entry/ProductBuildProfile')return{ProductBuildProfile:{product:productName,storeChannel:productName==='store'}};
   if(name==='libentry.so')return{default:native};if(name==='@kit.CoreFileKit')return{fileIo:kitfs,picker:{}};
   // 用宿主标准 URL 实现 Kit 的解析入口；材料地址的准入规则仍执行生产签名服务原文。
   if(name==='@kit.ArkTS')return{util:kitUtil,url:{URL:{parseURL:value=>new URL(value)}}};
   if(name==='@kit.CryptoArchitectureKit')return{cryptoFramework:hashKit};
   if(name==='@ohos.deviceInfo')return{default:{get deviceType(){return environment.deviceForm??'phone';}}};
   if(name==='@ohos.display')return{default:{getDefaultDisplaySync:()=>({width:environment.deviceForm==='tablet'?2560:1216,height:2688,densityPixels:environment.deviceForm==='tablet'?2:3.5})}};
   // 仅测试中按App进程世代提供真实宿主声明边界，不能把fixture结果当实际JDK运行资格。
   if(name==='./RuntimeHostProtocol')return{runtimeHostProtocols:()=>environment.hostProtocols??[1,2],runtimeRequiredCapabilities:()=>environment.runtimeRequiredCapabilities??[]};
   if(name==='@kit.ArkUI')return{window:windowKit};if(name==='@kit.ArkWeb')return{webview:{WebviewController:class{}}};
   if(name==='feature_system'&&preferenceFactory)return{PreferenceManager:preferenceFactory};
   if(name==='feature_system')return{PreferenceManager:class{themeMode=0;
    get appUpdateChannel(){return storage.get('fixtureAppUpdateChannel')??'stable';}
    set appUpdateChannel(value){storage.set('fixtureAppUpdateChannel',value);}
    appUpdateSelectionRevision(){return storage.get('fixtureAppUpdateRevision')??0;}
    async selectAppUpdateChannel(value){storage.set('fixtureAppUpdateChannel',value);storage.set('fixtureAppUpdateRevision',(storage.get('fixtureAppUpdateRevision')??0)+1);}
    async commitAppUpdateChannel(value,expected){if(expected===undefined||expected!==(storage.get('fixtureAppUpdateRevision')??0))return false;storage.set('fixtureAppUpdateChannel',value);return true;}}};
   // 保留结构与宿主判断的观察点。自签名调用它表示游戏运行时依赖回归。
   // JdkManager真实收据/结构与host准入由运行时域回归覆盖；该域不再为签名发放许可。
   if(name==='launch')return{RuntimeAppDependency:load('launch/src/main/ets/RuntimeAppDependency.ets').RuntimeAppDependency,JdkManager:class{isInstalled(version){counters.jdkEligibilityChecks=(counters.jdkEligibilityChecks??0)+1;
    return (!signingJdkNeedsPlanRecovery||counters.planRecovery>0)&&usableSigningJdks.includes(version)&&kitfs.accessSync('/sandbox/jdk/'+version+'/lib/server/libjvm.so');}}};
   if(name==='@kit.AbilityKit')return{ConfigurationConstant:{ColorMode:{COLOR_MODE_DARK:1}},bundleManager:{BundleFlag:{},getBundleInfoForSelfSync:()=>({name:'com.amcl.launcher',versionCode:environment.version,versionName:environment.versionName,appInfo:{uid:environment.uid},signatureInfo:{fingerprint:'F',appId:'installed-app',appIdentifier:environment.identifier??'installed-app'}})}};
   if(name==='@kit.BasicServicesKit')return{deviceInfo:{sdkApiVersion:26,deviceType:'phone'}};if(name==='@kit.NetworkKit')return{http:{RequestMethod:{GET:'GET',POST:'POST'},HttpDataType:{ARRAY_BUFFER:1},createHttp:()=>({destroy(){},async request(url,options){
    if(url==='https://amcl.lovedhy.cn/api/packages/trials/redeem'){
     trialRequests.push({url,options});if(trialNetworkError)throw Error('forbidden-raw-network-payload');
     return{responseCode:trialReply?200:404,result:JSON.stringify(trialReply??{})};
    }
    const b=Buffer.from(url.includes('profile')?'profile fixture':'cert fixture');return{responseCode:200,result:b.buffer.slice(b.byteOffset,b.byteOffset+b.byteLength)};}})}};
   if(name==='@kit.PerformanceAnalysisKit')return{hilog:{info(){},warn(){},error(){},debug(){}}};
   if(name==='./DeveloperAuthSession')return{DeveloperAuthSession:Auth,DeveloperAuthState:{Valid:'valid',Missing:'missing',Expired:'expired',Unavailable:'unavailable',Cancelled:'cancelled'}};
   if(name==='./SideloadConnection')return{SideloadConnection:Connection};
   if(name==='./SideloadInstallExecutor')return{SideloadInstallExecutor:Executor,...load('entry/src/main/ets/sideload/SideloadInstallProtocol.ets')};
   // App/JDK桥是跨域平台边界；该域的真实journal/槽位由其独立套件验证。
   // 此夹具记录调用顺序，确保生产Coordinator确实先准备、后签名、持fence恢复再派发。
   if(name==='../runtime/AppJdkUpdatePlanRuntime')return{AppJdkUpdatePlanRuntime:runtimePlanApi??={
    assertTargetDataCompatibility(){assert(kitfs.accessSync('/sandbox/sideload-update/install-fence.json'));assert(counters.planRestored>0,'target reader budget must inspect final restored slots');counters.planDataChecked=(counters.planDataChecked??0)+1;},
    recoverPendingSlots(_context,id,hash){assert(/^[0-9a-f]{32}$/.test(id));assert(/^[0-9a-f]{64}$/.test(hash));
      if(runtimePlanPending&&journal)assert.equal(id,journal.id,'original plan owner must survive retry');counters.planRecovery=(counters.planRecovery??0)+1;counters.planRecoveryOwner=id;},
    async prepare(_context,id,target){counters.planPrepared=(counters.planPrepared??0)+1;assert.equal(target.sha256,selectedAsset.sha256);if(runtimeRestoreFailure)runtimePlanExists=true;},
    markAppSigned(){assert(counters.sign>0||journal?.phase==='ready');counters.planSigned=(counters.planSigned??0)+1;},
    async restore(){assert(counters.planSigned>0);assert(kitfs.accessSync('/sandbox/sideload-update/install-fence.json'));restoreAttempted=true;
      if(runtimeRestoreFailure)throw Error(runtimeRestoreFailure);counters.planRestored=(counters.planRestored??0)+1;},
    cancelBeforeRestore(){if(counters.planRestored||restoreAttempted)throw Error('restored plan retained');counters.planCancelled=(counters.planCancelled??0)+1;runtimePlanExists=false;},
    cancelNoInvocation(){assert(counters.complete>0,'Executor must first authenticate the same proof');assert.equal(counters.planRestored??0,0,'changed slots cannot be retired');
      counters.planNoInvocationCancelled=(counters.planNoInvocationCancelled??0)+1;runtimePlanExists=false;},
    pending(){if(runtimePlanUnreadable)throw Error('plan storage unavailable');return runtimePlanExists;},
    superseded(_context,id,target,current){assert(current.versionCode>target.versionCode);assert.equal(current.uid,environment.uid);counters.planSuperseded=(counters.planSuperseded??0)+1;runtimePlanExists=false;},
    verified(){counters.planVerified=(counters.planVerified??0)+1;runtimePlanExists=false;}}};

   if(name==='./SideloadDownloadSources')return{SideloadDownloadSources:{download:async(a,active,run)=>run({label:'fixture',url:a.url})}};
   // 更新下载已有真实SideloadUpdateActivity，本夹具隔离普通任务owner端口，避免重复账本。
   // 通用owner的真实IO/重试由test-task-activity-owner组合回归覆盖。
   if(name==='./TaskActivityOwner')return{getTaskActivityOwner:()=>({async beginTask(){},async finishTask(){}}),
    reserveTaskActivityId:minimum=>{synthetic=Math.max(Date.now(),synthetic+1,minimum??0);return synthetic;}};
   if(name.startsWith('.'))return load(path.posix.normalize(path.posix.join(path.posix.dirname(file),name))+'.ets');
   throw Error('Unmocked '+name);
  // 装饰器仅是宿主平台边缘：现有组件的Prop布局参数与State一样保留原字段初始化，不替业务赋值。
  },Observed:x=>x,Component:x=>x,State(){},Prop(){},Watch:()=>()=>{},StorageProp:()=>()=>{},SheetType:{CENTER:'center',BOTTOM:'bottom'},BlurStyle:{NONE:'none'},AppStorage:{get:k=>storage.get(k),setOrCreate:(k,v)=>storage.set(k,v)},Uint8Array,ArrayBuffer,TextEncoder,TextDecoder,console,
   // 只推进本虚拟应用看到的时钟，不更改宿主时间或其他用例的 Date。
   Date:class extends Date{static now(){return Date.now()+(faults.clockStep??0);}},
   // unref 只允许进程退出，不会停止旧回调；记录真实 timer，并在本轮收尾先阻止新增与旧回调。
   setTimeout:(callback,delay,...args)=>{const t=setTimeout(()=>{timers.delete(t);if(!closing)callback(...args);},delay);t.unref();if(closing)clearTimeout(t);else timers.add(t);return t;},
   clearTimeout:t=>{timers.delete(t);clearTimeout(t);}});
  // 编译后仍执行生产方法正文；这里只登记 Promise 生命周期，确保 fire-and-forget 链也被收尾等待。
  trackMethods(exports);for(const value of Object.values(exports))if(typeof value==='function'){
   trackMethods(value);if(value.prototype)trackMethods(value.prototype);
  }
  return exports;
 }
 const windowKit={WindowStageLifecycleEventType:{SHOWN:1,RESUMED:2,PAUSED:3,HIDDEN:4},WindowEventType:{WINDOW_SHOWN:1,WINDOW_ACTIVE:2,WINDOW_INACTIVE:3,WINDOW_HIDDEN:4}};
 // 用可切换的包内声明模拟新进程。同号升级不能把旧进程的阶段当作接收成功。
 common={get APP_VERSION(){return environment.versionName;},get APP_RELEASE_KIND(){return environment.releaseKind;},
  ...load('commons/src/main/ets/utils/Base64Util.ets'),...load('commons/src/main/ets/common/SheetSizes.ets'),...load('commons/src/main/ets/common/device/DeviceProfile.ets'),DiagnosticPolicy:{hasTestHooks:()=>false},formatBytes:String,UPDATE_MANIFEST_URLS:[],formatError:String,DistributionPolicy:{allowSideloadUpdates:()=>true},
  ThemeMode:{SYSTEM:0},resolveTheme:()=>({}),resolveIsDark:()=>false,
  LedgerState:{RUNNING:0,SUCCESS:1,FAILED:2,ABORTED:3,INTERRUPTED:5},AppLogger:{info(tag,msg,domain,id){if(tag==='SideloadUpdate')diagnostics.push({msg,id});},warn(){},error(){}},
  ledgerHas:(_d,id)=>rows.has(id),ledgerManifest:(_d,id)=>rows.get(id)||null,
  ledgerBegin:(_d,id,m)=>{rows.set(id,{activityId:id,runNonce:'fixture-'+id,...rows.get(id),...m,state:0});return true;},
  ledgerDirOf:(_d,id)=>'/sandbox/logs/ledger/'+id,
  // 调用方测试保留真实Activity/AtomicWriter/Core；只在账本端口注入等待/故障，不伪造设备writer。
  ledgerEndAsync:async(_d,id,o)=>{counters.ledgerEnds++;if(faults.ledgerGate)await faults.ledgerGate.promise;
   if(faults.ledgerEnd)throw Error('账本终态IO故障fixture');rows.set(id,{...rows.get(id),...o});}};
 Object.assign(common,load('commons/src/main/ets/utils/AtomicFileWriter.ets'));
 Object.assign(common,load('commons/src/main/ets/common/RuntimeRequirementPolicy.ets'));
 core=load('feature_core/src/main/ets/download/UnifiedDownloadTask.ets');Object.assign(core,load('feature_core/src/main/ets/download/DownloadTaskRegistry.ets'));
 // 默认替身的写入在返回前已同步退出；purge=true只声明这一平台事实。延迟收敛专项
 // 可覆盖此端口并注入release gate，真实Coordinator/Registry/事务仍按生产实现执行。
 core.DownloadManager={instance:()=>({getTasks:()=>[],async fetchText(url){
  counters.fetch=(counters.fetch??0)+1;
  if(url.includes('/api/packages/artifact?'))return JSON.stringify({schema:1,kind:'app-artifact',verified:true,
   releaseKind:selectedAsset.releaseKind??'stable',source:selectedAsset.source??'github',artifactId:selectedAsset.artifactId??'fixture:artifact',
   versionName:selectedAsset.versionName,versionCode:selectedAsset.versionCode,product:selectedAsset.product,name:selectedAsset.name,
   sha256:selectedAsset.sha256,sizeBytes:selectedAsset.sizeBytes,websiteUrl:selectedAsset.websiteUrl,
   tag:selectedAsset.releaseKind==='developer'?undefined:selectedAsset.tag,githubUrl:selectedAsset.releaseKind==='developer'?undefined:selectedAsset.url,
   baseStable:selectedAsset.baseStable,audit:{bundleName:'com.amcl.launcher',versionName:selectedAsset.versionName,versionCode:selectedAsset.versionCode,
    product:selectedAsset.product,sourceRevision:payload,minApi:20,abi:'arm64-v8a',deviceTypes:['phone'],runtimeHostProtocols:[1]}});
  return JSON.stringify(candidate);
 },async createAndWait(spec,progress){if(spec.files[0].bearerToken)trialDownloads.push(structuredClone(spec.files[0]));counters.download++;if(delayDownload)await fetchGate.promise;fs.writeFileSync(mapped(spec.files[0].localPath),data);progress({taskId:1,bytesDone:data.length,bytesTotal:data.length,speedBps:5,finished:true});},cancel(){},purgeTask:()=>true,async awaitTaskReleased(){}})};
 update=load('update/src/main/ets/SideloadUpdateModels.ets');Object.assign(update,load('update/src/main/ets/SideloadTransactionPolicy.ets'),load('update/src/main/ets/GitHubUpdateAssetResolver.ets'),load('update/src/main/ets/AppUpdatePolicy.ets'),load('update/src/main/ets/UpdateChecker.ets'),load('update/src/main/ets/AppArtifactReceiptResolver.ets'));
 const {SigningVault}=load('entry/src/main/ets/sideload/SigningVault.ets'),vault=new SigningVault(context);
 if((!expireMaterialFirst || materialFailureCount>0)&&applicationResponse===undefined&&!signingLookupFailure&&!signingRequestFailure&&!transientSigningFailures)await vault.importBundle(JSON.stringify({schema:1,keyAlias:'fixture',keyPassword:'test-only',storePassword:'test-only',signAlg:'SHA256withECDSA',
  p12Base64:Buffer.from('p12 fixture').toString('base64'),certificateBase64:Buffer.from('cert fixture').toString('base64'),profileBase64:Buffer.from('profile fixture').toString('base64')}));
 const {SideloadUpdateCoordinator:Coordinator}=load('entry/src/main/ets/sideload/SideloadUpdateCoordinator.ets');coordinator=Coordinator.get(context);
 const {SideloadUpdateViewModel:ViewModel}=load('entry/src/main/ets/sideload/SideloadUpdateViewModel.ets');
 const render=(autoStart=true)=>{const view=new ViewModel();view.initialize(context,{manifest:candidate,autoStart});coordinator.setAbilityForeground(true);view.onForeground();view.onShown();return view;};
 /** 窗口平台替身仅提供真实查询与事件；实际Content监听器自行决定如何合成前台，测试不写private gate。 */
 const mountContent=({showing=true,focused=false}={})=>{
  const events=new Map(),stageEvents=new Map(),facts={showing,focused};
  const appWindow={isWindowShowing:()=>facts.showing,isFocused:()=>facts.focused,getWindowProperties:()=>({isKeepScreenOn:false}),async setWindowKeepScreenOn(){},on:(type,listener)=>events.set(type,listener),off:type=>events.delete(type)};
  const stage={getMainWindowSync:()=>appWindow,on:(type,listener)=>stageEvents.set(type,listener),off:type=>stageEvents.delete(type)};
  const wrapper={...context,windowStage:stage};const {SideloadUpdateContent}=load('entry/src/main/ets/components/SideloadUpdateContent.ets');
  const component=new SideloadUpdateContent();component.params={manifest,autoStart:true};component.getUIContext=()=>({getHostContext:()=>wrapper});
  component.aboutToAppear();component.viewModel.onShown();mounted.add(component);
  return{component,view:component.viewModel,facts,stage(event){stageEvents.get('windowStageLifecycleEvent')?.(windowKit.WindowStageLifecycleEventType[event]);},focus(event){events.get('windowEvent')?.(windowKit.WindowEventType[event]);},retry(){component.retryConnection();},dispose(){component.aboutToDisappear();}};
 };
 lifecycle.defer(async()=>{
  // 所有断言已结束才取消宿主模拟任务；安装状态仍由原 owner 处理，清理不伪造安装成功或账本终态。
  closing=true;for(const timer of timers)clearTimeout(timer);timers.clear();
  for(const component of mounted)component.aboutToDisappear();mounted.clear();
  coordinator.setAbilityForeground(false);coordinator.cancel();coordinator.closeLogin();
  // 人工挂起的边界必须先解除，否则连接/签名/导入的真实 finally 永远没有机会释放句柄。
  fetchGate.resolve();signGate.resolve();connectionGate.resolve('A'.repeat(64));closeGate.resolve();
  faults.ledgerGate?.resolve();for(const operation of authBegins)operation.gate.resolve();
  let timeout;try{
   await Promise.race([(async()=>{while(pending.size)await Promise.allSettled([...pending]);})(),
    new Promise((_,reject)=>{timeout=setTimeout(()=>reject(new Error('fixture asynchronous teardown timed out; retained '+physical)),10000);})]);
  }finally{clearTimeout(timeout);}
  // 等待上述链完成后才关闭本 fixture 仍持有的真实文件描述符；Windows 不靠强删绕过打开句柄。
  for(const handle of [...handles.values()])kitfs.closeSync(handle);
  assert.equal(handles.size,0);assert.equal(timers.size,0);assert.equal(pending.size,0);
 });
 return{coordinator,core,load,rows,counters,diagnostics,trialRequests,trialDownloads,signingInputs,faults,fetchGate,signGate,connectionGate,closeGate,authBegins,authSessions,render,mountContent,context,environment,mapped,kitfs,vault,storage,runtimePlanApi,
  // 只移除当前 case 内存中的签名域，登录、下载、云端签名与安装仍由各自边界独立计数。
  loseSigningKey(){assert(keys.delete(signingAlias));},
  revealCreatedCertificate(){assert(generatedId);createdCertificateName='amcl_update_'+generatedId;},
  selectUri(uri,virtual){mapped(virtual);selectedUris.set(uri,virtual);},
  setObservation(v){observation=v;},authorize(index=authBegins.length-1){account='valid';const operation=authBegins[index];if(operation){operation.auth.valid=true;operation.callback(true,'fixture success');}else authObject.valid=true;},expireAccount(){account='expired';authObject.valid=false;}};
}
/** 完整旧持久记录由真实Repository加载；不靠修改Coordinator private字段构造结果。 */
const record=(phase='verified')=>({schema:1,id:oldId,phase,asset:{...target,tag:'v1.5.0',versionCode:phase==='verified'?1:2,versionName:'1.5.0'},
 beforeVersionCode:0,beforeUid:42,sameVersionTest:false,expectedPayloadIdentity:payload,
 unsignedPath:'/sandbox/sideload-update/tasks/'+oldId+'/unsigned.hap',signedPath:'/sandbox/sideload-update/tasks/'+oldId+'/signed.hap',
 signedSha256:'e'.repeat(64),restartNonce:oldNonce,createdAt:1,updatedAt:2,confirmedAt:phase==='verified'?3:0,error:''});


export {fixture,record,deferred,settle,target,manifest,payload,sha};
