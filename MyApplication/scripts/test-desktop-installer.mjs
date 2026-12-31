// 构建和签名的拒绝路径不需要私钥。维护环境可额外传入真实的公开证书和 Profile 做 SDK 检查。
import assert from 'node:assert/strict';
import { resolve } from 'node:path';
import { desktopFacts, assertInstallerManifest, sha256, desktopSigningFiles, verifyDesktopIdentity,
  installerTools, desktopBundle } from './lib/desktop-installer.mjs';

const revision='a'.repeat(40), digest='b'.repeat(64);
const module={app:{bundleName:desktopBundle,bundleType:'app',versionName:'2.0.1-pre1',versionCode:100,debug:false,buildMode:'release',minAPIVersion:60002022},
  module:{name:'entry',type:'entry',deviceTypes:['2in1']}};
const product={name:'desktop',family:'desktop',developerDiagnostics:false,publishable:true,sourceRevision:revision,
  channel:'sideload',releaseKind:'preview',build:{nativeGlValidation:false}};
const proof={purpose:'desktop-system-gl-build',product:'desktop',mode:'release',nativeGlValidation:false,mask:0,
  hapSha256:digest,sourceStatusSha256:sha256(Buffer.alloc(0)),sourceHead:revision,
  signature:{artifactKind:'signed',result:'valid-signature'},releasable:false};
const facts=desktopFacts(module,product,proof,digest,revision,false);
assert.equal(facts.name,'amcl-v2.0.1-pre1-desktop.app');
// 同号两种直装包保留不同的原件文件名和发布标签。
for(const kind of ['preview','stable']){
  const numeric=desktopFacts({...module,app:{...module.app,versionName:'1.0.11.60'}},{...product,releaseKind:kind},proof,digest,revision,false);
  assert.equal(numeric.tag,'v1.0.11.60'+(kind==='preview'?'-beta':''));
  assert.equal(numeric.name,'amcl-'+numeric.tag+'-desktop.app');
}
for(const bad of [{product:'store'},{sourceHead:'b'.repeat(40)},{sourceStatusSha256:digest},{mode:'debug'},
  {nativeGlValidation:true},{mask:1},{signature:{result:'no-valid-signature'}},{hapSha256:'0'.repeat(64)}]){
  assert.throws(()=>desktopFacts(module,product,{...proof,...bad},digest,revision,false));
}
assert.throws(()=>desktopFacts(module,product,proof,digest,revision,true));
assert.deepEqual(desktopFacts(module,product,{...proof,releasable:true},digest,revision,true),facts);
assert.throws(()=>desktopFacts({...module,module:{...module.module,deviceTypes:['phone','2in1']}},product,proof,digest,revision,false));
assert.throws(()=>desktopFacts(module,{...product,updateTrialProtocol:1},proof,digest,revision,false));
const item={...module.app,coreApp:true,path:'Contents/'+desktopBundle};
const pack={version:1,distributionType:'developer_id',apps:[item]};
assertInstallerManifest(pack,facts);
for(const bad of [{version:2},{distributionType:'app_gallery'},{apps:[]},{apps:[item,item]},
  ...[{path:'Contents/../entry'},{bundleName:'com.other.app'},{coreApp:false},{versionCode:99},
    {versionName:'2.0.1'},{minAPIVersion:1}].map(x=>({apps:[{...item,...x}]}))]){
  assert.throws(()=>assertInstallerManifest({...pack,...bad},facts));
}
if (process.env.AMCL_DEVELOPER_ID_DIR) {
  const tools=installerTools(),dir=resolve(process.env.AMCL_DEVELOPER_ID_DIR);
  const pair=desktopSigningFiles(dir,tools);
  assert.throws(()=>verifyDesktopIdentity(pair.certpath,pair.profile,tools,0),/过期/);
  assert.throws(()=>verifyDesktopIdentity(pair.certpath,pair.certpath,tools),/非已审核/);
  console.log('PASS Developer ID matched SDK-verified Profile, pinned signer, validity and mismatch rejection');
}
console.log('PASS desktop installer product/source/variant/device/manifest boundaries');
