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
function fixture(options={}) {
  const records=[],notices=[],operations=[],pending=deferred(),save=deferred(),exchange=deferred();
  class MicrosoftOAuth {
    async authorizeDevice(display) {
      display('https://microsoft.com/link','DEMO-CODE',Date.now()+90000);
      return pending.promise;
    }
  }
  class AccountError extends Error {constructor(code){super('private detail');this.code=code;}}
  const manager={async acceptMicrosoftLogin(a,target){operations.push('persist');await save.promise;if(options.mismatch)throw new AccountError('PLAYER_MISMATCH');return target?.id??a.id;}};
  const pasted=[],links=[],clock=[];
  const pasteboard={MIMETYPE_TEXT_PLAIN:'text/plain',ShareOption:{LOCALDEVICE:1},createData:(type,text)=>({
    type,text,property:{},getProperty(){return this.property;},setProperty(prop){this.property=prop;}}),
    getSystemPasteboard:()=>({setData:async data=>{if(options.failCopy)throw Error('not allowed');pasted.push(data);
      if(options.copyGate)await options.copyGate.promise;}})};
  const context={startAbility:async want=>{if(options.failOpen)throw Error('not supported');links.push(want);}};
  const env=environment({commons:{DistributionPolicy:{isStore:()=>!!options.store},MSA_DISPLAY_NAME:'AMCL Launcher'},
    globals:{AppStorage:{get:()=>options.noContext?undefined:context}},
    imports:{'@kit.BasicServicesKit':{pasteboard},
    feature_core:{reserveTaskActivityId:()=>154,ActivityCategory:{ACCOUNT:'account'},
      ActivityStatus:{SUCCESS:'success',FAILED:'failed',ABORTED:'aborted'},getTaskActivityOwner:()=>({recordSummary:(...args)=>records.push(args)})},
    account:{AccountError,MicrosoftOAuth, RealHttpClient:class{}, OAuthError:class extends Error{}, MinecraftAuthError:class extends Error{},
      getAccountManager:()=>manager,completeMicrosoftLogin:async()=>{operations.push('exchange');return exchange.promise;},
      MicrosoftAccount:{fromInteractiveLogin:a=>a}}}});
  const Form=env.load('entry/src/main/ets/components/AddAccountSheet.ets',true).AddAccountSheet;
  const page=new Form();page.loginTarget=options.target;page.onSuccess=()=>notices.push('success');page.onClose=()=>notices.push('close');
  page.aboutToAppear();
  assert.equal(page.startMicrosoftLogin(),true);
  assert.equal(page.startMicrosoftLogin(),false);
  assert.equal(page.userCode,'DEMO-CODE');
  return {page,records,notices,operations,pending,save,exchange,pasted,links,env};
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

test('整码仅在点按后写本机剪贴板，复制后打开微软不携带码，商店渠道保持手动登录',async()=>{
  for(const store of [true,false]){
    const f=fixture({store});assert.equal(f.pasted.length,0);assert.equal(f.links.length,0);
    await f.page.copyCode_(true);assert.equal(f.pasted.length,1);
    assert.equal(f.pasted[0].text,'DEMO-CODE');assert.equal(f.pasted[0].property.shareOption,1);
    assert.equal(f.page.copied_,true);assert.deepEqual(f.links.map(l=>l.uri),store?[]:['https://microsoft.com/link']);
    assert.doesNotMatch(JSON.stringify(f.links),/DEMO-CODE/);
    f.page.aboutToDisappear();assert.equal(f.env.timer.size,0);
  }
});
test('剪贴板拒绝或复制中取消时不会唤起浏览器，也不误报成功',async()=>{
  const a=fixture({failCopy:true});await a.page.copyCode_(true);
  assert.match(a.page.errorMsg,/手动输入/);assert.equal(a.page.copied_,false);
  assert.deepEqual(a.links,[]);a.page.aboutToDisappear();
  const gate=deferred(),b=fixture({copyGate:gate});
  const first=b.page.copyCode_(true);await b.page.copyCode_(true);assert.equal(b.pasted.length,1);
  b.page.cancel_();gate.resolve();await first;assert.equal(b.links.length,0);assert.equal(b.page.userCode,'');
});
test('后台返回已过期的码不能复制，旧授权迟到不影响下一次',async()=>{
  const f=fixture();f.page.expires_=Date.now()-1;await f.page.copyCode_(true);
  assert.equal(f.page.codeExpired_,true);assert.equal(f.page.busy,false);assert.equal(f.page.userCode,'');
  assert.equal(f.pasted.length+f.links.length,0);assert.equal(f.records.length,1);
  assert.equal(f.page.startMicrosoftLogin(),true);assert.equal(f.page.codeExpired_,false);
  f.page.aboutToDisappear();f.pending.resolve({});await settle();assert.equal(f.operations.length,0);
  assert.doesNotMatch(JSON.stringify(f.records),/DEMO-CODE|microsoft\.com/);
});
test('绑定原玩家重登时选错账号，保留原记录提示且不触发成功回调',async()=>{
  const f=fixture({mismatch:true,target:{id:'old',username:'Old',revision:1}});
  f.pending.resolve({});await settle();f.exchange.resolve({id:'new'});await settle();f.save.resolve();await settle();
  assert.match(f.page.errorMsg,/原玩家/);assert.deepEqual(f.notices,[]);assert.equal(f.records[0][2],'failed');
  assert.doesNotMatch(JSON.stringify(f.records),/private detail|DEMO-CODE/);
});

test('登录面板根据实际宽高选择单列或并排，短屏保留原玩家提示',()=>{
  const f=fixture({target:{id:'one',username:'Alex',revision:1}});
  for(const [width,compact,wide] of [[320,false,false],[390,true,false],[447,true,false],[448,true,true],[500,false,false],[520,false,true],[600,false,true]]){
    Object.assign(f.page,{contentWidth_:width,compactHeight_:compact});
    assert.equal(f.page.twoColumns_(),wide);
    assert.equal(f.page.loginTitle_(),compact&&width>=400?'重新登录 · Alex':'重新登录');
  }
  f.page.aboutToDisappear();
});
test('复制成功但系统浏览器不可用时保留短码和手动打开说明',async()=>{
  for(const flags of [{failOpen:true},{noContext:true}]){
    const f=fixture(flags);await f.page.copyCode_(true);
    assert.equal(f.page.userCode,'DEMO-CODE');assert.equal(f.page.copied_,true);
    assert.equal(f.links.length,0);assert.match(f.page.errorMsg,/手动打开/);
    f.page.aboutToDisappear();assert.equal(f.env.timer.size,0);
  }
});
