/** 执行生产登录、游戏资格、档案和派发证明。网络返回值均为离线夹具。 */
import test from 'node:test';
import assert from 'node:assert/strict';
import {environment} from './lib/ets-runtime-fixture.mjs';
const constants=environment().load('commons/src/main/ets/common/Constants.ets');
const clientId=constants.MSA_CLIENT_ID;
const log=[];
const env=environment({commons:{...constants,AppLogger:{info:(...v)=>log.push(v),warn:(...v)=>log.push(v),error:(...v)=>log.push(v)}},
  imports:{'@kit.NetworkKit':{},'@kit.CryptoArchitectureKit':{}}});
const base='account/src/main/ets/';
const {MicrosoftAccount,completeMicrosoftLogin}=env.load(base+'MicrosoftAccount.ets');
const {MinecraftProfileApi}=env.load(base+'microsoft/MinecraftProfileApi.ets');
const {MicrosoftOAuth}=env.load(base+'microsoft/MicrosoftOAuth.ets');
const {XboxLiveAuth}=env.load(base+'microsoft/XboxLiveAuth.ets');
const {AccountType}=env.load(base+'Account.ets');
const uuid='069a79f4-44e9-4726-a5be-fca90e38aaf5';
const official={id:uuid.replaceAll('-',''),name:'Steve',capes:[{id:'owned',url:'https://textures.minecraft.net/texture/abcdef',alias:'Test',state:'ACTIVE'}]};
const store=constants.MC_ENTITLEMENTS_URL,profile=constants.MC_PROFILE_URL;
const ok=body=>({statusCode:200,body:JSON.stringify(body)});
const java=ok({items:[{name:'product_minecraft'},{name:'game_minecraft'}]});
function fixture(license=java,player=ok(official)) {
  const calls=[];
  const responses=new Map([[store,license],[profile,player],
    [constants.MSA_TOKEN_URL,ok({access_token:'fixture-ms',refresh_token:'renewed',expires_in:3600})],
    [constants.XBL_AUTH_URL,ok({Token:'x',DisplayClaims:{xui:[{uhs:'user'}]}})],
    [constants.XSTS_AUTH_URL,ok({Token:'s',DisplayClaims:{xui:[{uhs:'user'}]}})],
    [constants.MC_BEARER_URL,ok({access_token:'fresh-mc',expires_in:86400})]]);
  const call=async(url,value)=>{calls.push([url,value]);assert.ok(responses.has(url),'unexpected '+url);return responses.get(url);};
  const http={get:call,postForm:call,postJson:call,putJson:async(url,value)=>{calls.push([url,value]);return ok(official);}};
  const deps={oauth:new MicrosoftOAuth(http),xbl:new XboxLiveAuth(http),mc:new MinecraftProfileApi(http)};
  const args={id:'local-ref',username:'Steve',uuid,createdAt:1,refreshToken:'fixture-refresh',mcAccessToken:'fixture-mc',mcExpiresAt:Date.now()+3600000};
  return {calls,responses,deps,args,account:MicrosoftAccount.fromInteractiveLogin(args,deps)};
}
test('新版使用独立 ID，刷新令牌、令牌交换与设备授权不混用旧 ID',async()=>{
  assert.equal(clientId,'51d114e8-f13f-4442-a4d0-f6b8a15dbd3b');
  const {account,deps,calls}=fixture();const rec=account.serialize();
  rec.capeUrl='amcl-texture:account-textures/old';rec.ownedCapes=[{id:'legacy',url:rec.capeUrl,alias:'old',isActive:true}];const payload=JSON.parse(rec.encrypted.ciphertext);
  assert.equal(payload.clientId,clientId);
  for(const previous of [undefined,'old-client']) {
    const a=MicrosoftAccount.fromRecord({...rec,encrypted:{...rec.encrypted,ciphertext:JSON.stringify({...payload,clientId:previous})}},deps);
    assert.equal(a.requiresSignIn(),true);assert.equal(a.getCapeUrl(),null);
    assert.equal(await a.isUsable(),false);await assert.rejects(a.verifyForLaunch());await assert.rejects(a.getAccessToken());
    assert.equal(calls.length,0);
  }
  assert.equal(rec.type,AccountType.MICROSOFT);
  await deps.oauth.refreshAccessToken('fixture-refresh');assert.equal(new URLSearchParams(calls[0][1]).get('client_id'),clientId);
});
test('没有 Java 版许可时，新登录和持有缓存令牌的启动都必须阻断',async()=>{
  for(const response of [ok({items:[]}),ok({items:[{name:'game_minecraft_bedrock'}]}),ok({items:[{name:'product_game_pass_pc'}]}),
    ok({items:[{name:'game_minecraft_extra'}]}),ok({items:'game_minecraft'}),ok(null),{statusCode:200,body:'{'},{statusCode:401,body:'sensitive'},
    {statusCode:403,body:'sensitive'},{statusCode:500,body:'sensitive'}]){
    const {account,deps,calls}=fixture(response);await assert.rejects(account.verifyForLaunch());
    assert.equal(calls.length,1);assert.equal(calls[0][0],store);assert.throws(()=>account.consumeLaunch(0));
    await assert.rejects(completeMicrosoftLogin({accessToken:'fixture-ms',refreshToken:'fixture-refresh',expiresAt:Date.now()+900000},'new',deps));
    assert.equal(calls.at(-1)[0],store);
  }
});
test('许可查询异常、档案丢失、UUID 或名称不匹配时，不能用上一次许可进入游戏',async()=>{
  for(const v of [{statusCode:404,body:'sensitive'},ok({...official,id:'bad'}),ok({...official,id:'0'.repeat(32)}),ok({...official,name:'Other'})]){
    const f=fixture(); const old=await f.account.verifyForLaunch();
    f.responses.set(profile,v);await assert.rejects(f.account.verifyForLaunch());assert.throws(()=>f.account.consumeLaunch(old));
  }
  const f=fixture(); f.deps.mc.http.get=async()=>{throw new Error('network unavailable');};await assert.rejects(f.account.verifyForLaunch());
});
test('每次重新核验同一个令牌和玩家，证明只能用一次且不可跨次复用',async()=>{
  const {calls,account}=fixture();
  const proof=await account.verifyForLaunch();assert.deepEqual(calls,[[store,'fixture-mc'],[profile,'fixture-mc']]);
  account.consumeLaunch(proof);assert.throws(()=>account.consumeLaunch(proof));
  const first=await account.verifyForLaunch(),second=await account.verifyForLaunch();
  assert.throws(()=>account.consumeLaunch(first));account.consumeLaunch(second);
  const id=await account.verifyForLaunch();account.verifiedUntil=0;assert.throws(()=>account.consumeLaunch(id));
});
test('过期的令牌重新经过微软和 Xbox，许可失败时不发布新游戏令牌',async()=>{
  const f=fixture();f.account.mcExpiresAt=0;
  await f.account.verifyForLaunch();assert.deepEqual(f.calls.slice(-2),[[store,'fresh-mc'],[profile,'fresh-mc']]);
  const g=fixture(ok({items:[]}));g.account.mcExpiresAt=0;await assert.rejects(g.account.verifyForLaunch());
  assert.equal(g.account.mcAccessToken,'fixture-mc');
});
test('仅限已拥有的官方披风，第三方或过期披风不产生写入',async()=>{
  const {account,calls}=fixture();
  await assert.rejects(account.setActiveCape('not-owned'));assert.deepEqual(calls.map(c=>c[0]),[store,profile]);
  await account.setActiveCape('owned');assert.equal(calls.at(-1)[0],constants.MC_ACTIVE_CAPE_URL);
});
test('授权轮询遵循间隔和降速，登录码不被拼进 URL 或日志',async()=>{
  const result=[{statusCode:400,body:'{"error":"authorization_pending"}'},{statusCode:400,body:'{"error":"slow_down"}'},
    ok({access_token:'ms',refresh_token:'new',expires_in:3600})];
  const display=[],wait=[];const http={postForm:async(url,params)=>{
    const form=new URLSearchParams(params);assert.equal(form.get('client_id'),clientId);
    if(url===constants.MSA_DEVICE_CODE_URL)return ok({device_code:'sensitive',user_code:'DEMO-TEST',
      verification_uri:'https://www.microsoft.com/link',interval:5,expires_in:180});
    assert.equal(url,constants.MSA_TOKEN_URL);assert.equal(form.get('device_code'),'sensitive');return result.shift();}};
  const token=await new MicrosoftOAuth(http).authorizeDevice((...v)=>display.push(v),()=>true,async ms=>wait.push(ms));
  assert.equal(token.accessToken,'ms');assert.deepEqual(wait,[5000,5000,10000]);assert.deepEqual(display,[['https://www.microsoft.com/link','DEMO-TEST']]);
  assert.doesNotMatch(JSON.stringify(log),/DEMO-TEST|sensitive|fixture-refresh|fixture-mc/);
});
test('过期、拒绝、伪造站点与取消均不得形成账号',async()=>{
  const device={device_code:'private',user_code:'ABCD-EFGH',verification_uri:'https://microsoft.com/link',interval:5,expires_in:60};
  for(const change of [{verification_uri:'http://microsoft.com/link'},{verification_uri:'https://microsoft.com.example.invalid/link'},
    {verification_uri:'https://microsoft.com/link?otc=code'},{interval:-5},{expires_in:-8},{user_code:'!'}]){
    let shown=0;
    await assert.rejects(new MicrosoftOAuth({postForm:async()=>ok({...device,...change})}).authorizeDevice(()=>shown++,()=>true,async()=>{}));
    assert.equal(shown,0);
  }
  for(const code of ['authorization_declined','expired_token','bad_verification_code']){
    const oauth=new MicrosoftOAuth({postForm:async url=>url===constants.MSA_DEVICE_CODE_URL?ok(device):
      {statusCode:400,body:JSON.stringify({error:code,error_description:'sensitive'})}});
    await assert.rejects(oauth.authorizeDevice(()=>{},()=>true,async()=>{}));
  }
  let live=true,calls=0;
  const a=await new MicrosoftOAuth({postForm:async()=>{calls++;return ok(device);}}).authorizeDevice(()=>{},()=>live,async()=>{live=false;});
  assert.equal(a,null);assert.equal(calls,1);assert.doesNotMatch(JSON.stringify(log),/sensitive|ABCD-EFGH/);
});

test('空微软刷新令牌、过期授权和许可网络失败都不产生可保存的登录结果',async()=>{
  const f=fixture();
  for(const token of [{refreshToken:'',expiresAt:Date.now()+2000},{refreshToken:'x',expiresAt:0}]) {
    await assert.rejects(completeMicrosoftLogin({...token,accessToken:'fixture-ms'},'id',f.deps));
  }
  assert.equal(f.calls.length,0);
  const next=await completeMicrosoftLogin({refreshToken:'fixture-refresh',accessToken:'fixture-ms',expiresAt:Date.now()+15000},'id',f.deps);
  assert.equal(next.uuid,uuid);assert.equal(next.username,official.name);
  assert.deepEqual(f.calls.slice(-2),[[store,'fresh-mc'],[profile,'fresh-mc']]);
});
test('后发核验胜出，先发请求迟到不能恢复上一次证明',async()=>{
  const f=fixture();let done;
  const pending=new Promise(ok=>{done=ok;}); f.responses.set(store,pending);
  const earlier=f.account.verifyForLaunch();f.responses.set(store,java);
  const current=await f.account.verifyForLaunch();done(java);await assert.rejects(earlier);
  f.account.consumeLaunch(current);assert.throws(()=>f.account.consumeLaunch(current));
});
