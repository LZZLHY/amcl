/** 真实恢复编排：随包模板、保险库私钥、空证书列表和取消。密码学由Java真实向量验证。 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import crypto from 'node:crypto';
import compiler from './lib/ets-compiler.mjs';
const root=path.resolve(import.meta.dirname,'..'),appId='com.amcl.launcher_fixture';
function compile(name,modules){
 const file=path.join(root,'entry/src/main/ets/sideload',name+'.ets'),exports={};
 const code=compiler.transpileModule(fs.readFileSync(file,'utf8'),{compilerOptions:{module:compiler.ModuleKind.CommonJS,target:compiler.ScriptTarget.ES2020}}).outputText;
 vm.runInNewContext(code,{exports,require:key=>{assert(key in modules,'unexpected '+key);return modules[key];},console,Uint8Array,ArrayBuffer});return exports;
}
const protocol=compile('SigningServiceResponse',{});
const errors=compile('SigningPreparationError',{});
function fixture({certificates=true,invalidSource=false,wrongTeam=false,cancelAfterNative=false,nativeFailure=false,cached=false,reuseFailure=false,missingObject=false,foreignError=false,failedFetch=false,releaseOnly=false}={}){
 const files=new Map(),directories=new Set();let nativeCalls=0,active=true,materialized=0,requests=0;
 const catalog={schema:1,templates:[{provider:'fixture',appIdSha256:crypto.createHash('sha256').update(appId).digest('hex'),privatePem:'fixture-only',csr:'fixture-only'}]};
 const modules={
  '@kit.AbilityKit':{},'@kit.NetworkKit':{http:{RequestMethod:{POST:'POST'}}},
  '@kit.ArkTS':{util:{TextDecoder:class{decodeWithStream(b){return new TextDecoder().decode(b);}},
   Base64Helper:class{encodeToStringSync(b){return Buffer.from(b).toString('base64');}},generateRandomUUID:()=> 'a'.repeat(32)}},
  '@kit.CoreFileKit':{fileIo:{accessSync:p=>files.has(p),readTextSync:p=>files.get(p),unlinkSync:p=>files.delete(p),
   listFileSync:p=>[...files.keys()].filter(name=>name.startsWith(p+'/')),rmdirSync:p=>{assert(![...files.keys()].some(name=>name.startsWith(p+'/')));directories.delete(p);}}},
  '@kit.CryptoArchitectureKit':{cryptoFramework:{createMd(){const h=crypto.createHash('sha256');return{async update(v){h.update(v.data);},async digest(){return{data:new Uint8Array(h.digest())};}};}}},
  'commons':{stringToUtf8:s=>new TextEncoder().encode(s)},'./SigningServiceResponse':protocol,'./SigningPreparationError':errors,
  './SideloadFiles':{SideloadFiles:{ensureDirectory:p=>directories.add(p),write:(p,v)=>files.set(p,v)}},
  'libentry.so':{default:{async sideloadSigningRequest(value){nativeCalls++;
   const req=JSON.parse(value);assert.equal(req.op,'restore');const input=req.request;assert.equal(input.defaultTeamId,'fixture-team');assert.equal(input.certificates.length,certificates&&!reuseFailure&&!missingObject&&!failedFetch&&!releaseOnly?1:0);
   if(certificates&&!reuseFailure&&!missingObject&&!failedFetch&&!releaseOnly)assert.equal(input.certificates[0].teamId,'fixture-team');
   assert.equal(input.provider,cached?'cached-key':'bundled-template');
   assert.equal(input.allowProfileContinuation,cached);assert.equal(input.fingerprint,undefined);
   if(cached)assert.equal(input.saved.p12Base64,'fixture-only');assert.equal(files.size,0);
   const output=nativeFailure?{error:'KEY_RECOVERY_FAILED'}:{teamId:wrongTeam?'foreign-team':'fixture-team',originalAppId:input.appId,
    p12Base64:'fixture-p12',csr:'fixture-csr',keyAlias:'fixture',keyPassword:'fixture-only',storePassword:'fixture-only'};
   if(cancelAfterNative)active=false;return JSON.stringify(output);
  }}},
  './DeveloperAuthSession':{DeveloperAuthSession:{isExpired:()=>false}},
 };
 modules['./NativeSigning']=compile('NativeSigning',modules);
 const {OriginalSigningRecovery:Recovery}=compile('OriginalSigningRecovery',modules);
 const context={filesDir:'/sandbox',resourceManager:{getRawFileContentSync(name){assert(!cached,'cached key needs no public template');assert.equal(name,'sideload/public-signing-templates.json');return new TextEncoder().encode(invalidSource?'bad':JSON.stringify(catalog));}}};
 const auth={teamIds:()=>foreignError?['foreign','fixture-team']:['fixture-team'],preferredTeamId:()=> 'fixture-team',async request(url,method,team){
  requests++;assert(url.endsWith('/cert/list'));if(reuseFailure||team==='foreign')throw Error('reuse unavailable');
  return{certList:certificates?[{id:'fixture-id',certObjectId:missingObject?undefined:'fixture-object',teamId:'untrusted-row-team',certType:releaseOnly?2:undefined}]:[]};}};
 const vault={available:()=>true,async forSigning(){materialized++;return{material:{p12Base64:'fixture-only'},proof:{revision:'4'.repeat(64)}};}};
 const restore=id=>Recovery.restore(context,auth,cached?vault:undefined,'com.amcl.launcher',id,'original-random-identifier',
  async(team,object)=>{assert.equal(team,'fixture-team');assert.equal(object,'fixture-object');if(failedFetch)throw Error('transfer');return new Uint8Array([1,2,3]);},
  ()=>{if(!active)throw Error('cancelled fixture');},cached);
 return{restore,files,directories,nativeCalls:()=>nativeCalls,materialized:()=>materialized,requests:()=>requests};
}
{
 const f=fixture();assert.equal(await f.restore('unknown-key'),undefined);assert.equal(f.nativeCalls(),0);assert.equal(f.requests(),0);
}
for(const options of [{},{certificates:false},{cached:true},{cached:true,certificates:false},{foreignError:true},{releaseOnly:true}]){
 const f=fixture(options),draft=await f.restore(appId);assert.equal(draft.teamId,'fixture-team');assert.equal(draft.appIdentifier,'original-random-identifier');
 assert.equal(draft.originalAppId,appId);assert.equal(f.nativeCalls(),1);assert.equal(f.materialized(),options.cached?1:0);
 assert.equal(f.files.size,0);assert.equal(f.directories.size,0);
}
// 已查明列表为空仍允许正常申请。列表或证书接收不完整不得返回一个可被误作“未找到”的草稿。
for(const options of [{reuseFailure:true},{missingObject:true},{failedFetch:true},{cached:true,reuseFailure:true}]){
 const f=fixture(options);await assert.rejects(f.restore(appId),e=>e.issue==='service'&&e.message.includes('暂停申请'));
 assert.equal(f.files.size,0);assert.equal(f.directories.size,0);
}
for(const [options,issue] of [[{wrongTeam:true},'response'],[{nativeFailure:true},'preparation'],[{invalidSource:true},'preparation']]){
 const f=fixture(options);await assert.rejects(f.restore(appId),e=>e.issue===issue);assert.equal(f.files.size,0);assert.equal(f.directories.size,0);
}
for(const cached of [true,false]){
 const f=fixture({cached,cancelAfterNative:true});await assert.rejects(f.restore(appId),/cancelled/);assert.equal(f.files.size,0);assert.equal(f.directories.size,0);
}
console.log('PASS automatic signing recovery: bundled/saved key, empty certificates, authorized team, errors and cancellation cleanup; no runtime third-party download');

/** 执行真实材料下载边界：仅消费认证API响应，标准URL解析不把CDN变动/默认443误判成来源错误。 */
function downloadFixture(address,{hash='',status=200}={}){
 const calls=[],bytes=Uint8Array.from([1,2,3]);let destroyed=0;
 const modules={
  '@kit.AbilityKit':{},'@kit.CoreFileKit':{},'libentry.so':{default:{}},
  '@kit.ArkTS':{url:{URL:{parseURL:value=>new URL(value)}}},
  '@kit.NetworkKit':{http:{RequestMethod:{GET:'GET',POST:'POST'},HttpDataType:{ARRAY_BUFFER:1},
   createHttp:()=>({destroy(){destroyed++;},async request(target,options){calls.push({target,options});return{responseCode:status,result:bytes.buffer};}})}},
  '@kit.CryptoArchitectureKit':{cryptoFramework:{createMd(){const h=crypto.createHash('sha256');return{async update(v){h.update(v.data);},async digest(){return{data:new Uint8Array(h.digest())};}};}}},
  './SigningServiceResponse':protocol,'./SigningPreparationError':errors,'./SideloadFiles':{},'./OriginalSigningRecovery':{},
  './DeveloperAuthSession':{DeveloperAuthSession:{isExpired:()=>false}}
 };
 modules['./NativeSigning']=compile('NativeSigning',modules);
 const {DeveloperSigningService:Service}=compile('DeveloperSigningService',modules);
 const auth={async request(api,method,team,body){assert.equal(api,'/api/amis/app-manage/v1/objects/url/reapply');
  assert.equal(method,'POST');assert.equal(team,'fixture-team');assert.equal(body.sourceUrls,'fixture-object');return{urlsInfo:[{newUrl:address,sha256:hash}]};}};
 return{run:()=>Service.download(auth,'fixture-team','fixture-object'),Service,modules,calls,destroyed:()=>destroyed};
}
for(const address of ['https://example.huawei.com/cert','https://CDN.example.com:443/cert?signature=fixture-only',
 'https://bucket.obs.cn-north-4.huaweicloud.com/cert']){
 const f=downloadFixture(address);assert.deepEqual(Array.from(await f.run()),[1,2,3]);
 assert.equal(f.calls[0].target,address);assert.equal(f.calls[0].options.header,undefined);assert.equal(f.destroyed(),1);
}
for(const address of ['',{},'http://cdn.example.com/cert','https://u:p@cdn.example.com/cert','https://cdn.example.com:8443/cert',
 'https://127.0.0.1/cert','https://127.1/cert','https://0x7f000001/cert','https://[::1]/cert','https://localhost./cert',
 'https://a.local/cert','https://a.internal./cert','https://cdn.example.com\\@127.0.0.1/cert','https://cdn.example.com/\ncert']){
 const f=downloadFixture(address);await assert.rejects(f.run(),e=>e.issue==='response');assert.equal(f.calls.length,0);
}
{
 const digest=crypto.createHash('sha256').update(Uint8Array.from([1,2,3])).digest('hex');
 await downloadFixture('https://cdn.example.com/cert',{hash:digest}).run();
 for(const options of [{hash:'0'.repeat(64)},{hash:'bad'},{status:503}]){
  const f=downloadFixture('https://cdn.example.com/cert?signature=fixture-only',options);
  await assert.rejects(f.run(),e=>!e.message.includes('fixture-only'));assert.equal(f.destroyed(),1);
 }
}
console.log('PASS material URL: authenticated API source, HTTPS/public host, default port, no account headers and digest verification');

/** 真实prepare在未注册设备上提交官方类型码，并将查回的云端记录ID交给Profile；已注册设备不重复新增。 */
for(const alreadyRegistered of [false,true]){
 const f=downloadFixture('https://cdn.example.com/cert');let registered=alreadyRegistered,addCount=0,profileCount=0;
 f.modules['@kit.AbilityKit'].bundleManager={BundleFlag:{GET_BUNDLE_INFO_WITH_SIGNATURE_INFO:1},
  getBundleInfoForSelfSync:()=>({name:'com.amcl.launcher',signatureInfo:{appId:'fixture-app',appIdentifier:'fixture-identifier'}})};
 // 材料下载已由上方独立真实边界验证，本例只替换二进制边界以观察注册请求，不创建密码学材料。
 f.Service.download=async()=>Uint8Array.from([1,2,3]);
 const draft={id:'fixture',appIdentifier:'fixture-identifier',teamId:'fixture-team',originalAppId:'fixture-app',
  originalCertificateId:'fixture-cert',originalCertificateValidFrom:1,originalCertificateValidUntil:Date.now()+60000};
 const auth={teamIds:()=>['fixture-team'],preferredTeamId:()=> 'fixture-team',async request(api,method,team,body){
  assert.equal(team,'fixture-team');
  if(api.endsWith('/cert/list'))return{certList:[{id:'fixture-cert',certObjectId:'fixture-object'}]};
  if(api.includes('/device/list?'))return{list:registered?[{udid:'fixture-udid',id:'cloud-device-id'}]:[]};
  if(api.endsWith('/device/add')){assert.equal(body.deviceType,'4');assert.equal(body.udid,'fixture-udid');registered=true;addCount++;return{};}
  assert(api.endsWith('/ide/test/provision/add'));assert.deepEqual(Array.from(body.deviceList),['cloud-device-id']);
  profileCount++;throw Error('fixture reached profile');
 }};
 await assert.rejects(f.Service.prepare({},auth,{async readDraft(){return draft;},async saveDraft(){}},
  'fixture-udid',()=>{}),/fixture reached profile/);
 assert.equal(addCount,alreadyRegistered?0:1);assert.equal(profileCount,1);
}
console.log('PASS device registration: actual prepare uses official phone/tablet type and cloud device ID, existing registration reused');

/** 两次打开之间只带回已保存草稿，验证响应丢失不会因重启、切团队或强制换证丢掉申请身份。 */
for (const mode of ['lost','accepted','empty','empty-code','null-code','accepted-gone','accepted-restored','quota','partial-list','empty-total','null-total','bad-item','persist-failed','before-request-cancel','other-team']) {
 const {Service,modules}=downloadFixture('https://fixture.example/cert');
 modules['@kit.AbilityKit'].bundleManager={BundleFlag:{},getBundleInfoForSelfSync:()=>({name:'com.amcl.launcher',signatureInfo:{appIdentifier:'test',appId:'self'}})};
 let draft={schema:1,id:'d'.repeat(32),teamId:'fixture-team',appIdentifier:'test',originalAppId:'self',csr:'fixture-csr'};
 let active=true,adds=0,queries=0,writes=0,team='fixture-team',published=false;
 const requestName='amcl_update_'+draft.id;
 const stored={
  async readDraft(){return structuredClone(draft);},
  async saveDraft(value,guard){guard();writes++;if(mode==='persist-failed'&&value.certificateRequestAt)throw Error('full');draft=structuredClone(value);if(mode==='before-request-cancel'&&value.certificateRequestAt)active=false;},
  retireDraft(){throw Error('unknown certificate must not be discarded');}
 };
 const auth={preferredTeamId:()=>team,teamIds:()=>[team],async request(url,method,who,body){
  assert.equal(who,team);
  if(url.endsWith('/cert/list')){
   queries++;if(mode==='partial-list')return {certList:[],total:1};
   if(mode==='empty-total'||mode==='null-total')return {certList:[],total:mode==='empty-total'?'':null};
   if(mode==='bad-item')return{certList:[{id:'other',certObjectId:'test'}]};
   return {certList:published?[{certName:requestName,id:'one',certObjectId:'test'}]:[]};
  }
  if(url.endsWith('/cert/add')){
   assert.equal(body.certName,requestName);assert.equal(body.csr,'fixture-csr');assert.equal(draft.certificateRequestTeam,team);
   assert.equal(draft.certificateAccepted,false);assert(draft.certificateRequestAt>0);adds++;
   if(mode==='quota')throw new errors.SigningPreparationError('quota','quota');
   if(mode.startsWith('accepted'))return {ret:{code:mode==='accepted'?0:'0'}};
   if(mode==='empty')return {};
   if(mode==='empty-code'||mode==='null-code')return {ret:{code:mode==='empty-code'?'':null}};
   throw new errors.SigningPreparationError('service','lost-response');
  }
  assert(url.endsWith('/url/reapply')&&published);
  throw Error('found existing certificate');
 }};
 const run=(refresh,retryKey)=>Service.prepare({},auth,stored,'test',()=>{if(!active)throw Error('cancelled');},refresh,false,undefined,retryKey);
 if(['empty','empty-code','null-code'].includes(mode)){
  await assert.rejects(run(false),e=>e.issue==='response'&&e.message.includes('尚未确认'));
  assert.equal(draft.certificateAccepted,false);
  await assert.rejects(run(true),/尚未确认/);assert.equal(adds,1);
  published=true;await assert.rejects(run(true),/found existing certificate/);
  assert.equal(adds,1);assert.equal(draft.certificateAccepted,true);
 }else if(mode==='accepted-gone'||mode==='accepted-restored'){
  await assert.rejects(run(false),/已受理/);
  published=true;await assert.rejects(run(true),/found existing certificate/);
  assert.equal(draft.certificateObservedId,'one');
  published=false;await assert.rejects(run(true),/已受理/);assert.equal(adds,1);
  draft.certificateRequestAt-=360000;draft.certificateFirstMissingAt-=360000;
  let offer='';
  await assert.rejects(run(false),e=>{offer=e.retryKey;return e.issue==='response'&&!!offer&&e.message.includes('重试更新');});
  await assert.rejects(run(true,'unrelated'),/重试更新/);assert.equal(adds,1);
  if(mode==='accepted-restored')published=true;
  await assert.rejects(run(true,offer),published?/found existing certificate/:/已受理/);
  assert.equal(adds,published?1:2);
  if(!published)await assert.rejects(run(true,offer),/已受理/);
  assert.equal(adds,published?1:2);
 }else if(mode==='lost'||mode==='accepted'||mode==='other-team'){
  await assert.rejects(run(false),mode==='accepted'?/已受理/:/lost-response/);
  assert.equal(adds,1);assert.equal(draft.certificateAccepted,mode==='accepted');
  if(mode==='other-team'){team='foreign';await assert.rejects(run(true),/团队已变化/);assert.equal(adds,1);continue;}
  await assert.rejects(run(true),/证书申请/);await assert.rejects(run(false),/证书申请/);assert.equal(adds,1);
  if(mode==='accepted'){
   draft.certificateRequestAt-=3600000;
   await assert.rejects(run(false),/已受理/);assert.equal(adds,1);
  } else {
   assert(draft.certificateFirstMissingAt>=draft.certificateRequestAt);
   draft.certificateRequestAt-=360000;draft.certificateFirstMissingAt-=360000;
   await assert.rejects(run(false),/lost-response/);assert.equal(adds,2);
  }
  published=true;const before=adds;await assert.rejects(run(true),/found existing certificate/);assert.equal(adds,before);
 } else if(mode==='quota'){
  await assert.rejects(run(false),/quota/);assert.equal(draft.certificateRequestAt,undefined);assert.equal(adds,1);
 } else {
  await assert.rejects(run(false));assert.equal(adds,0);
 }
}
console.log('PASS persistent same-draft deduplication, late visibility, definite rejection, cancelled transfer and partial inventories');
