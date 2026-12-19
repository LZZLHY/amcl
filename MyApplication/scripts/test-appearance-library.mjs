/** 已撤销本地游戏外观，直接执行生产加载器，验证历史资源、第三方地址均不可恢复为玩家纹理。 */
import test from 'node:test';
import assert from 'node:assert/strict';
import {environment} from './lib/ets-runtime-fixture.mjs';
const seen=[];
const {loadAccountTexture,isLocalAccountTexture}=environment({imports:{'@kit.ImageKit':{}},
  commons:{getRemotePixelMap:async url=>{seen.push(url);return 'pixel';}}}).load('entry/src/main/ets/components/AccountTextureLoader.ets');
const path='textures.minecraft.net/texture/'+'a'.repeat(64);
test('本机旧外观不可访问，也不触发替代站点查询',async()=>{
  const old='amcl-texture:account-textures/cape.png';
  assert.equal(isLocalAccountTexture(old),true);
  for(const url of [old,'file:///private/example.png','https://textures.minecraft.net.example.invalid/texture/'+'f'.repeat(64),
    'https://example.invalid/cape.png','https://'+path+'?target=other','https://'+path+'/extra','']) {
    assert.equal(await loadAccountTexture(url),null);
  }
  assert.deepEqual(seen,[]);
});
test('只从官方纹理服务使用 HTTPS 获取玩家皮肤或披风',async()=>{
  for(const protocol of ['https','http'])assert.equal(await loadAccountTexture(protocol+'://'+path),'pixel');
  assert.deepEqual(seen,['https://'+path,'https://'+path]);
});
