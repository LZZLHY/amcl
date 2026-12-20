/** 通过真实的设备授权表单检验取消、失败、持久化等待和活动摘要的保密边界。 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { environment } from './lib/ets-runtime-fixture.mjs';
function deferred() {
  let resolve, reject;
  const promise = new Promise((ok, fail) => { resolve=ok;reject=fail; });
  return {promise,resolve,reject};
}
const settle=async()=>{for(let i=0;i<18;i++) await Promise.resolve();};
function fixture() {
  const records=[],notices=[],operations=[],pending=deferred(),save=deferred(),exchange=deferred();
  class MicrosoftOAuth {
    async authorizeDevice(display) {
      display('https://microsoft.com/link','DEMO-CODE');
      return pending.promise;
    }
  }
  const manager={async acceptMicrosoftLogin(){operations.push('persist');await save.promise;}};
  const env=environment({imports:{
    feature_core:{reserveTaskActivityId:()=>154,ActivityCategory:{ACCOUNT:'account'},
      ActivityStatus:{SUCCESS:'success',FAILED:'failed',ABORTED:'aborted'},getTaskActivityOwner:()=>({recordSummary:(...args)=>records.push(args)})},
    account:{MicrosoftOAuth, RealHttpClient:class{}, OAuthError:class extends Error{}, MinecraftAuthError:class extends Error{},
      getAccountManager:()=>manager,completeMicrosoftLogin:async()=>{operations.push('exchange');return exchange.promise;},
      MicrosoftAccount:{fromInteractiveLogin:a=>a}}}});
  const Form=env.load('entry/src/main/ets/components/AddAccountSheet.ets',true).AddAccountSheet;
  const page=new Form();page.onSuccess=()=>notices.push('success');page.onClose=()=>notices.push('close');
  page.aboutToAppear();
  assert.equal(page.startMicrosoftLogin(),true);
  assert.equal(page.startMicrosoftLogin(),false);
  assert.equal(page.userCode,'DEMO-CODE');
  return {page,records,notices,operations,pending,save,exchange};
}
test('取消等待不接受迟到令牌，活动只记一次，登录码不传宿主',async()=>{
  const f=fixture(); f.page.requestAccountClose_();f.page.aboutToDisappear();
  f.pending.resolve({accessToken:'sensitive'});await settle();
  assert.equal(f.records.length,1);assert.equal(f.records[0][2],'aborted');assert.equal(f.records[0][4],154);
  assert.deepEqual(f.operations,[]);assert.equal(f.page.userCode,'');assert.equal(f.page.address,'');
  assert.doesNotMatch(JSON.stringify(f.records),/DEMO-CODE|sensitive|microsoft\.com/);
});
test('档案查询中关闭后，迟到的成功结果不能落库',async()=>{
  const f=fixture(); f.pending.resolve({});await settle();f.page.aboutToDisappear();f.exchange.resolve({id:'id'});await settle();
  assert.deepEqual(f.operations,['exchange']);assert.equal(f.records[0][2],'aborted');
});
test('正在持久化时关闭不能误报取消或重复通知',async()=>{
  const f=fixture(); f.pending.resolve({});await settle();f.exchange.resolve({id:'id'});await settle();
  assert.deepEqual(f.operations,['exchange','persist']);f.page.requestAccountClose_();f.page.aboutToDisappear();
  assert.equal(f.records.length,0);f.save.resolve();await settle();assert.equal(f.records.length,1);
  assert.equal(f.records[0][2],'success');assert.deepEqual(f.notices,[]);
});
test('授权错误只写安全摘要，不公开原始服务器信息',async()=>{
  const f=fixture(); f.pending.reject(new Error('sensitive'));await settle();
  assert.equal(f.records.length,1);assert.equal(f.records[0][2],'failed');assert.equal(f.page.busy,false);
  assert.doesNotMatch(JSON.stringify([f.records,f.page.errorMsg]),/sensitive|DEMO-CODE/);
});
