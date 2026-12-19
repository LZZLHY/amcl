/** 对本仓四组 Hypium 业务测试提供宿主适配；HUKS、设备和官方服务不在本检查内。 */
import assert from 'node:assert/strict';
import { createHash, randomBytes } from 'node:crypto';
import { environment } from './lib/ets-runtime-fixture.mjs';
const cases=[];
const hypium={
  describe:(name,body)=>body(),it:(name,_,body)=>cases.push({name,body}),
  expect:x=>({assertTrue:()=>assert.equal(x,true),assertFalse:()=>assert.equal(x,false),
    assertNull:()=>assert.equal(x,null),assertEqual:y=>assert.deepEqual(x,y)})
};
const cryptoFramework={
  createRandom:()=>({generateRandom:async len=>({data:new Uint8Array(randomBytes(len))})}),
  createMd:alg=>{const m=createHash(alg);return {update:async v=>m.update(v.data),digest:async()=>({data:new Uint8Array(m.digest())})};}
};
const account={};
const constants=environment().load('commons/src/main/ets/common/Constants.ets');
const env=environment({commons:constants,imports:{'@ohos/hypium':hypium,'@kit.NetworkKit':{},
  '@kit.CryptoArchitectureKit':{cryptoFramework},account}});
for(const f of ['Account','MicrosoftAccount','microsoft/HttpClient','microsoft/MicrosoftOAuth',
  'microsoft/MinecraftProfileApi','microsoft/XboxLiveAuth'])Object.assign(account,env.load('account/src/main/ets/'+f+'.ets'));
for(const f of ['MicrosoftAccount','MicrosoftOAuth','MinecraftProfileApi','XboxLiveAuth']) env.load('entry/src/test/'+f+'.test.ets').default();
let failed=0;
for(const c of cases)try{await c.body();}catch(e){failed++;console.error(c.name,e);}
assert.ok(cases.length>45);
assert.equal(failed,0);
console.log('PASS '+cases.length+' account/OAuth/Xbox/Minecraft ETS cases via host boundaries');
