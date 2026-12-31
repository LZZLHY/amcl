/** 历史离线与第三方记录的只读保全，以及微软账户在主密钥/独立密钥故障后的恢复。 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

const require = createRequire(import.meta.url);
const argument = process.argv.indexOf('--typescript');
if (argument < 0 || !process.argv[argument + 1]) throw new Error('需要 --typescript <SDK TypeScript 包>');
const ts = require(path.resolve(process.argv[argument + 1]));
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const source = path.join(root, 'account/src/main/ets');
const cache = new Map();
let gameProcess = false;
let currentStore;
const logger = { info() {}, warn() {}, error() {}, debug() {} };

/** 偏好存储替身只提供磁盘边界：真实提交/回滚顺序仍由生产 AccountStorage 执行。 */
class Preferences {
  values = new Map();
  fail = false;
  hold;
  getSync(key, fallback) { return this.values.has(key) ? this.values.get(key) : fallback; }
  putSync(key, value) { if (gameProcess) throw new Error('read-only'); this.values.set(key, value); }
  deleteSync(key) { if (gameProcess) throw new Error('read-only'); this.values.delete(key); }
  async flush() {
    if (this.hold) { const hold = this.hold; this.hold = undefined; await hold; }
    if (this.fail) { this.fail = false; throw new Error('injected flush failure'); }
  }
}

/** 注入当前库清单及删除保护回调，测试账号引用而不重复实现 PNG/文件导入。 */
// 只模拟系统密钥服务的可用性和可逆封装，业务选择、微软记录和旧明文提供者均运行生产实现。
let keyAvailable = true;
let keyExists = true;
const scopedKeys = new Set();
// 与正式密钥接口区分确认缺失和暂时不可查询，缺钥才允许进入人工复核。
class MissingStoredKeyError extends Error {}
class HostKey {
  constructor(alias) { this.alias = alias; }
  async hasExistingKey() {
    if (!keyAvailable) throw new Error('系统密钥暂不可用');
    return this.alias ? scopedKeys.has(this.alias) : keyExists;
  }
  async isAvailable() { return keyAvailable; }
  async encrypt(value, allowCreate = true) {
    if (!keyAvailable || (!await this.hasExistingKey() && !allowCreate)) throw new Error('系统密钥暂不可用');
    if (this.alias) scopedKeys.add(this.alias); else keyExists = true;
    return { iv: this.alias || Buffer.alloc(12).toString('base64'), tag: Buffer.alloc(16).toString('base64'), ciphertext: Buffer.from(value).toString('base64') };
  }
  async decrypt(blob) {
    if (!await this.hasExistingKey()) throw new MissingStoredKeyError();
    if (blob.iv !== (this.alias || Buffer.alloc(12).toString('base64'))) throw new Error('系统密钥暂不可用');
    return Buffer.from(blob.ciphertext, 'base64').toString('utf8');
  }
  async retireLoginRecordKey() { assert.ok(this.alias); scopedKeys.delete(this.alias); }
}
const imports = {
  commons: { AppLogger: logger, LOG_DOMAIN_ACCOUNT: 0, MSA_CLIENT_ID:'active-client',
    decodeStandardBase64: text=>new Uint8Array(Buffer.from(text,'base64')),
    encodeStandardBase64: bytes=>Buffer.from(bytes).toString('base64'),
    ProcessPreferences: { open: () => currentStore, isGameProcess: () => gameProcess } },
  './HuksCryptoProvider': { HuksAesGcm256Provider: HostKey, MissingStoredKeyError },
  './microsoft/HttpClient': { RealHttpClient: class {} },
  './microsoft/MicrosoftOAuth': { MicrosoftOAuth: class {} },
  './microsoft/XboxLiveAuth': { XboxLiveAuth: class {} },
  './microsoft/MinecraftProfileApi': { MinecraftProfileApi: class {} },
};

/** 编译后的模块加载器保持真实模块之间的调用，仅显式替换上方已声明的环境边界。 */
function load(name) {
  if (cache.has(name)) return cache.get(name);
  const text = fs.readFileSync(path.join(source, name + '.ets'), 'utf8');
  const compiled = ts.transpileModule(text, { compilerOptions: {
    module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020,
  } });
  const result = {};
  cache.set(name, result);
  new Function('exports', 'require', compiled.outputText)(result, id => {
    if (id in imports) return imports[id];
    if (id.startsWith('./')) return load(id.slice(2));
    throw new Error('未声明的环境依赖: ' + id);
  });
  return result;
}

const { AccountType } = load('Account');
const { AccountManager } = load('AccountManager');
let checks = 0;
async function check(name, operation) { await operation(); checks++; process.stdout.write('PASS ' + name + '\n'); }
let manager;
async function start(store = new Preferences()) {
  currentStore = store;
  manager = new AccountManager();
  await manager.init({});
  return manager;
}

await check('空列表或历史账户均不可作为启动身份，升级不写入、解密或删除旧记录', async () => {
  await start();
  assert.equal(manager.getSelected(),undefined);
  assert.throws(()=>manager.getSelectedForLaunch(), e=>e.code==='LICENSE_REQUIRED');
  const store = currentStore;
  const old = {id:'local',type:'legacy',username:'old',uuid:'old-uuid',retiredData:{cape:{id:'retained'}}};
  const third = {id:'third',type:'mojang',username:'third',encrypted:{iv:'unavailable',ciphertext:'retained',tag:'tag'}};
  for (const a of [old,third]) store.values.set('account_'+a.id,JSON.stringify(a));
  store.values.set('accounts_list',JSON.stringify([old.id,third.id]));
  store.values.set('selected_account_id',old.id);
  const before=[...store.values];
  await start(store);
  assert.equal(manager.list().length,0); assert.equal(manager.hasUnavailableAccounts,false);
  for (const a of [old,third]) {
    await assert.rejects(manager.select(a.id));
    await assert.rejects(manager.add(a));
    await assert.rejects(manager.persistOne(a));
  }
  assert.throws(()=>manager.getSelectedForLaunch());
  assert.deepEqual([...store.values],before);
  // 新登录也不能丢失两个不可用旧身份或其原始外观。
  const online=load('MicrosoftAccount').MicrosoftAccount.fromInteractiveLogin({ id:'new-player',username:'Player',
    uuid:'c3f9ee0c-f426-46b8-9a74-19611f152ad0',createdAt:1,refreshToken:'rt',mcAccessToken:'mc',mcExpiresAt:2 });
  await manager.acceptMicrosoftLogin(online);
  assert.deepEqual(JSON.parse(store.values.get('accounts_list')),['local','third','new-player']);
  for(const a of [old,third]) assert.equal(store.values.get('account_'+a.id),JSON.stringify(a));
  await manager.remove('new-player');assert.throws(()=>manager.getSelectedForLaunch());
  assert.deepEqual(JSON.parse(store.values.get('accounts_list')),['local','third']);
});

const { MicrosoftAccount } = load('MicrosoftAccount');
function microsoft(id) {
  return MicrosoftAccount.fromInteractiveLogin({ id, username: id, uuid: id, createdAt: 1,
    refreshToken: 'fixture-refresh-' + id, mcAccessToken: 'fixture-access-' + id, mcExpiresAt: 1 });
}

await check('密钥故障后不覆盖原账号或选择，密钥恢复后仍可重试',async()=>{
  await start();
  const store=currentStore,old=microsoft('old');
  await manager.add(old);await manager.select(old.id);
  const original=[...store.values];
  keyAvailable=false;await start(store);
  await assert.rejects(manager.add(microsoft('new')));
  await assert.rejects(manager.add(microsoft(old.id)), /暂不可读/);
  assert.throws(()=>manager.getSelectedForLaunch());
  assert.deepEqual([...store.values],original);
  keyAvailable=true;await manager.init({});
  const loaded=manager.getSelectedForLaunch();assert.equal(loaded.id,old.id);
  keyAvailable=false;await assert.rejects(manager.persistOne(loaded));
  assert.deepEqual([...store.values],original);
  keyAvailable=true;await manager.persistOne(loaded);
});

await check('旧版明文账号只在安全写入确认后恢复，迁移失败保留原字节；游戏只读进程不写', async () => {
  const store = new Preferences(), old = microsoft('legacy'), record = old.serialize();
  record.encrypted.iv = 'PLAINTEXT_V1';
  const raw = JSON.stringify(record);
  store.values.set('account_legacy', raw); store.values.set('accounts_list', '["legacy"]');
  store.values.set('selected_account_id', old.id);
  gameProcess = true;
  try { await start(store); assert.equal(store.getSync('account_legacy', ''), raw); }
  finally { gameProcess = false; }
  keyAvailable = false; await start(store);
  assert.equal(manager.findById(old.id), undefined); assert.equal(store.getSync('account_legacy', ''), raw);
  keyAvailable = true; store.fail = true; await manager.init({});
  assert.equal(manager.findById(old.id), undefined); assert.equal(store.getSync('account_legacy', ''), raw);
  await manager.init({});
  assert.equal(manager.getSelectedForLaunch().id, old.id);
  const migrated = store.getSync('account_legacy', '');
  assert.ok(!migrated.includes('fixture-refresh-') && !migrated.includes('PLAINTEXT_V1'));
  await start(store); assert.equal(manager.getSelectedForLaunch().id, old.id);
  keyExists = false; await start(store);
  await assert.rejects(manager.add(microsoft('another')));
  assert.equal(keyExists, false, '有历史密文时不能创建替代密钥');
  assert.equal(store.getSync('account_legacy', ''), migrated);
  keyExists = true;
});

await check('混有无效项的旧索引保留原顺序和可用账号，正常添加及删除只改自己的 ID', async () => {
  await start();
  const old = {id:'retired',type:'legacy'}, other = microsoft('other');
  const store = currentStore;
  store.values.set('account_'+old.id,JSON.stringify(old));
  store.values.set('accounts_list', JSON.stringify(['', 'orphan-id', old.id, null]));
  await start(store);
  assert.throws(()=>manager.getSelectedForLaunch());
  await manager.add(other);
  assert.deepEqual(JSON.parse(store.values.get('accounts_list')), ['', 'orphan-id', old.id, null, other.id]);
  await manager.remove(other.id);
  assert.deepEqual(JSON.parse(store.values.get('accounts_list')), ['', 'orphan-id', old.id, null]);
  keyExists = false;
  store.values.set('account_orphan-id','{');
  await assert.rejects(manager.add(microsoft('first-online')));
  assert.equal(keyExists,false);
  store.values.delete('account_orphan-id');
  await manager.add(microsoft('first-online'));
  assert.equal(keyExists,true);
  assert.deepEqual(JSON.parse(store.values.get('accounts_list')), ['', 'orphan-id', old.id, null, 'first-online']);
});

await check('微软重新授权可以独立保存并冷启动，旧密文、原密钥和选中态按事务处理', async () => {
  keyAvailable = true; keyExists = true; scopedKeys.clear();
  await start();
  const store = currentStore, old = microsoft('old-online');
  await manager.add(old); await manager.select(old.id);
  const oldBlob = store.getSync('account_' + old.id, '');
  const id = '11111111-2222-4333-8444-555555555555';
  const fresh = microsoft(id);
  keyExists = false; await start(store);
  assert.equal(manager.findById(old.id), undefined);
  const priorIndex = store.getSync('accounts_list', '');
  keyAvailable = false;
  await assert.rejects(manager.acceptMicrosoftLogin(fresh));
  assert.equal(scopedKeys.size, 0, '暂态查询错误不触发建钥');
  keyAvailable = true; store.fail = true;
  await assert.rejects(manager.acceptMicrosoftLogin(fresh));
  assert.equal(store.getSync('accounts_list', ''), priorIndex);
  assert.equal(store.getSync('selected_account_id', ''), old.id);
  assert.equal(store.getSync('account_' + id, ''), '');
  assert.equal(manager.findById(id), undefined);
  await manager.acceptMicrosoftLogin(fresh);
  const sealed = store.getSync('account_' + id, '');
  assert.equal(JSON.parse(sealed).encrypted.keyScope, 'record-v1');
  assert.ok(!sealed.includes('fixture-refresh-') && !sealed.includes('fixture-access-'));
  assert.equal(keyExists, false, '未生成替代旧主密钥');
  assert.equal(scopedKeys.size, 1);
  assert.equal(store.getSync('account_' + old.id, ''), oldBlob);
  assert.deepEqual(JSON.parse(store.getSync('accounts_list', '')), [old.id, id]);
  assert.equal(manager.getSelectedForLaunch().id, id);
  await start(store);
  assert.equal(manager.getSelectedForLaunch().id, id);
  await manager.persistOne(manager.getSelectedForLaunch());
  assert.equal(JSON.parse(store.getSync('account_' + id, '')).encrypted.keyScope, 'record-v1');
  const scopedAlias = [...scopedKeys][0];
  scopedKeys.delete(scopedAlias);
  const protectedBlob = store.getSync('account_' + id, '');
  await assert.rejects(manager.persistOne(manager.getSelectedForLaunch()));
  assert.equal(scopedKeys.size, 0, '刷新不能重建已绑定的独立密钥');
  assert.equal(store.getSync('account_' + id, ''), protectedBlob);
  scopedKeys.add(scopedAlias);
  keyExists = true; await manager.init({});
  assert.equal(manager.findById(old.id).id, old.id, '旧主密钥重新可用时旧记录仍能恢复');
  assert.equal(manager.getSelectedForLaunch().id, id);
  // 未识别的密钥范围不能退回原密钥或旧明文提供者。
  const modified = JSON.parse(store.getSync('account_' + id, ''));
  modified.encrypted.keyScope = 'unknown'; store.values.set('account_' + id, JSON.stringify(modified));
  await start(store); assert.equal(manager.findById(id), undefined);
  store.values.set('account_' + id, sealed); await start(store);
  store.fail = true; await assert.rejects(manager.remove(id)); assert.equal(scopedKeys.size, 1);
  await manager.remove(id);
  assert.equal(scopedKeys.size, 0); assert.equal(keyExists, true);
  assert.equal(store.getSync('account_' + old.id, ''), oldBlob);
});

// 完整微软记录才有资格进一步查密钥。未知字段或不同账号类型不会产生可清理快照。
await check('需要人工复核的记录仅接受已知微软结构，额外数据原样保留', async () => {
  currentStore=new Preferences();
  const storage=new (load('AccountStorage').AccountStorage)({});
  const id='01234567-89ab-4def-8abc-0123456789ab';
  const body={version:1,id,type:'msa',username:'Player',uuid:'ab'.repeat(16),createdAt:1,ownedCapes:[],
    encrypted:{iv:Buffer.alloc(12).toString('base64'),tag:Buffer.alloc(16).toString('base64'),ciphertext:'QUJD'}};
  currentStore.values.set('accounts_list',JSON.stringify([id]));
  for(const [extra,accepted] of [[{},true],[{unknownProperty:true},false],[{type:'legacy'},false],[{type:'mojang'},false]]) {
    const encoded=JSON.stringify({...body,...extra});
    currentStore.values.set('account_'+id,encoded);
    assert.equal(!!storage.microsoftSnapshot(id),accepted);
    assert.equal(currentStore.getSync('account_'+id,''),encoded);
  }
  // 读取完整记录再发起复核，覆盖真正调用进程检查的分支。不可查询与游戏进程均不授予清理资格。
  currentStore.values.set('account_'+id,JSON.stringify(body));
  const previous=keyExists;
  try {
    keyExists=false;
    await start(currentStore);
    const rows=await manager.reviewMissingMicrosoftLogins();
    assert.equal(rows.length,1);
    assert.equal(rows[0].username,body.username);
    assert.equal(rows[0].signedInAgain,false);
    gameProcess=true;
    assert.equal((await manager.reviewMissingMicrosoftLogins()).length,0);
    gameProcess=false;keyAvailable=false;
    assert.equal((await manager.reviewMissingMicrosoftLogins()).length,0);
    assert.equal(currentStore.getSync('account_'+id,''),JSON.stringify(body));
  } finally {keyExists=previous;gameProcess=false;keyAvailable=true;}
});


// 升级夹具覆盖两个历史客户端及无标记的 1.0.8 载荷，模拟系统边缘，配对、加密和提交走生产代码。
const originalId='12345678-1234-4567-8abc-112233445566', newId='12345678-1234-4567-8abc-998877665544';
const sameUuid='c3f9ee0c-f426-46b8-9a74-19611f152ad0';
const player=(uuid=sameUuid,name='UpdatedName')=>MicrosoftAccount.fromInteractiveLogin({
  id:newId,username:name,uuid,createdAt:999,refreshToken:'fixture-current-refresh',mcAccessToken:'fixture-current-mc',mcExpiresAt:Date.now()+3600000});
async function previousLogin(client,extra={}) {
  keyExists=true;keyAvailable=true;
  const prefs=new Preferences();
  const rec={version:1,id:originalId,username:'PreviousName',uuid:sameUuid.replaceAll('-','').toUpperCase(),createdAt:123,type:'msa',...extra};
  const payload={clientId:client,refreshToken:'old-credential',mcAccessToken:'legacy-mc',mcExpiresAt:Date.now()+86400000};
  rec.encrypted={iv:Buffer.alloc(12).toString('base64'),tag:Buffer.alloc(16).toString('base64'),
    ciphertext:Buffer.from(JSON.stringify(payload)).toString('base64')};
  prefs.values.set('account_'+originalId,JSON.stringify(rec));
  prefs.values.set('account_retired',JSON.stringify({id:'retired',type:'legacy',uuid:'other'}));
  prefs.values.set('accounts_list',JSON.stringify(['retired',originalId]));
  prefs.values.set('selected_account_id',originalId);
  await start(prefs);return prefs;
}
await check('原微软玩家按档案 UUID 就地续登，复用记录、创建时间和选择，旧凭据不能启动',async()=>{
  for(const client of [undefined,'2d7924e2-a949-4c00-88e1-bcb612b42745','another-registration-for-reauth-test']){
    const prefs=await previousLogin(client), before=new Map(prefs.values);
    assert.equal(manager.loginMigrationKind(),'microsoft');
    assert.throws(()=>manager.getSelectedForLaunch(),e=>e.code==='LOGIN_REQUIRED');
    assert.equal(manager.getSelected().getDisplayName(),'PreviousName');
    const target=manager.loginTarget(originalId);
    const stored=await manager.acceptMicrosoftLogin(player(),target);
    assert.equal(stored,originalId);assert.equal(manager.loginMigrationKind(),'');
    const next=manager.getSelectedForLaunch();assert.equal(next.createdAt,123);assert.equal(next.username,'UpdatedName');
    assert.equal(next.id,originalId);assert.equal(manager.list().length,1);
    for(const k of ['account_retired','accounts_list','selected_account_id'])assert.equal(prefs.values.get(k),before.get(k));
    assert(!prefs.values.has('account_'+newId));assert(!prefs.values.get('account_'+originalId).includes('fixture-current-refresh'));
    await start(prefs);assert.equal(manager.getSelectedForLaunch().id,originalId);
    assert.equal(manager.loginMigrationKind(),'');
  }
});
await check('选错玩家、取消、持久化失败或切号后再切回均不能覆盖旧微软记录',async()=>{
  const prefs=await previousLogin(undefined), before=[...prefs.values],target=manager.loginTarget(originalId);
  await assert.rejects(manager.acceptMicrosoftLogin(player('aaaaaaaa-1234-4321-8abc-000000000111','PreviousName'),target),e=>e.code==='PLAYER_MISMATCH');
  assert.deepEqual([...prefs.values],before);
  await assert.rejects(manager.acceptMicrosoftLogin(player(),target,()=>false),e=>e.code==='LOGIN_CANCELLED');
  assert.deepEqual([...prefs.values],before);
  prefs.fail=true;await assert.rejects(manager.acceptMicrosoftLogin(player(),target));
  assert.deepEqual([...prefs.values],before);assert.equal(manager.loginMigrationKind(),'microsoft');
  await manager.select('');await manager.select(originalId);
  await assert.rejects(manager.acceptMicrosoftLogin(player(),target),e=>e.code==='ACCOUNT_CHANGED');
  assert.deepEqual([...prefs.values],before);
});
await check('浏览器往返期间同一记录被外部重写，即使玩家与昵称没变也保留后来版本',async()=>{
  const prefs=await previousLogin('retired'),target=manager.loginTarget(originalId);
  assert.deepEqual(Object.keys(target).sort(),['id','revision','username']);
  const key='account_'+originalId, updated={...JSON.parse(prefs.values.get(key)),createdAt:456};
  prefs.values.set(key,JSON.stringify(updated));
  const before=[...prefs.values];
  await assert.rejects(manager.acceptMicrosoftLogin(player(),target),e=>e.code==='ACCOUNT_CHANGED');
  assert.deepEqual([...prefs.values],before);
});
await check('普通添加遇到同一微软档案不会生成重复行，未知扩展记录不得被覆盖',async()=>{
  let prefs=await previousLogin('retired');assert.equal(await manager.acceptMicrosoftLogin(player()),originalId);
  assert.equal(manager.list().length,1);
  prefs=await previousLogin('retired',{futureField:'keep'});const before=[...prefs.values];
  await assert.rejects(manager.acceptMicrosoftLogin(player(),manager.loginTarget(originalId)),e=>e.code==='ACCOUNT_CHANGED');
  assert.deepEqual([...prefs.values],before);
  await start();assert.equal(manager.loginMigrationKind(),'');
  const old={id:'legacy',type:'legacy'};currentStore.values.set('account_legacy',JSON.stringify(old));
  currentStore.values.set('accounts_list','["legacy"]');currentStore.values.set('selected_account_id','legacy');
  await start(currentStore);assert.equal(manager.loginMigrationKind(),'retired');assert.throws(()=>manager.getSelectedForLaunch());
});

process.stdout.write(JSON.stringify({ status: 'PASS', checks, source: 'production ETS', boundary: 'host SDK/preferences only' }) + '\n');
