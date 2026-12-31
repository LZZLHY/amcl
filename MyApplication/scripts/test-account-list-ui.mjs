/**
 * 账号管理重设计的非布局行为回归。
 *
 * 直接装载生产组件的字段、生命周期和动作，仅替换账号管理器及 UIContext 弹窗边缘。
 * 本轮没有大型夹具或后台进程，成功只保存调用者指定的 外部小收据；不替代 SDK 编译、
 * ArkUI Builder 的实际渲染或真机视觉验证。
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { createHash } from 'node:crypto';
import { environment } from './lib/ets-runtime-fixture.mjs';
import { PROJECT_ROOT, assertExternalOutputPath, resolveWorkspacePath } from './lib/workspace-paths.mjs';

const SOURCE = 'entry/src/main/ets/components/AccountListSheet.ets';
const outputIndex = process.argv.indexOf('--output');
const output = assertExternalOutputPath(outputIndex < 0
  ? resolveWorkspacePath('run', 'account-list-ui') : process.argv[outputIndex + 1]);
const files = [SOURCE, 'scripts/test-account-list-ui.mjs'];
const hashes = () => Object.fromEntries(files.map(file => [file,
  createHash('sha256').update(fs.readFileSync(path.join(PROJECT_ROOT, file))).digest('hex')]));
const before = hashes();
const startedAt = new Date().toISOString();
const groups = [];
const pass = label => { groups.push(label); console.log('PASS ' + label); };
const deferred = () => { let resolve; const promise = new Promise(yes => { resolve = yes; }); return { promise, resolve }; };
const settle = async () => { for (let i = 0; i < 16; i++) await Promise.resolve(); };

/** 每个 fixture 独立持有延后凭据结果、账号集合和原生弹窗回调，不共用模块缓存。 */
function fixture(sourceOverrides, recovery, missing = false, login = false) {
  const one = deferred(), two = deferred();
  const account = (id, usable) => ({ id, uuid: 'uuid-' + id, type: 'msa',
    getDisplayName: () => 'Player-' + id, getSkinUrl: () => null, getSkinVariant: () => null,
    getCapeUrl: () => null, getCapeAlias: () => null, isUsable: () => usable.promise,
    serialize: () => { throw new Error('查看身份不能序列化秘密'); } });
  const state = { selected: 'one', accounts: [account('one', one), account('two', two)],
    selectCalls: [], removals: [], dialogs: [], notifications: 0, missing, foreground:true,
    ref:0, choice:0, forgotten:0, ordinaryRetries:0, live:new Set() };
  const manager = { loginMigrationKind: () => "", isReady: () => true, list: () => [...state.accounts], getSelectedId: () => state.selected,
    getAvailableSelection: () => state.accounts.find(item => item.id === state.selected),
    get hasUnavailableAccounts() { return state.missing || recovery !== undefined && !recovery.ready; },
    get unavailableAccountCount(){return this.hasUnavailableAccounts?1:0;},
    loginTarget(id){assert.equal(state.selected,id);return {id,revision:1,username:'Player-'+id};},
    async reviewMissingMicrosoftLogins(){
      const reference=++state.ref;state.live.add(reference);
      return [{reference,username:'Fixture',signedInAgain:true,selectFirst:false}];
    },
    async prepareMissingMicrosoftRemoval(ref,current){
      assert(state.live.has(ref) && current());return ++state.choice;
    },
    dismissMissingMicrosoftLogin(ref){state.live.delete(ref);},
    async removeMissingMicrosoftLogin(ref,choice,current){
      if(state.writing)await state.writing.promise;
      if(!state.live.has(ref)||state.choice!==choice||!current()||state.failure)throw Error('stale');
      state.missing=false;state.forgotten++;
    },
    async reload(onlyUnavailable) {
      assert.equal(onlyUnavailable, true);
      if(state.missing){state.ordinaryRetries++;return;}
      await recovery.promise;
      recovery.ready = true;
      state.selected = 'two';
    },
    findById: id => state.accounts.find(item => item.id === id),
    select: async id => { state.selectCalls.push(id); state.selected = id; },
    remove: async id => { state.removals.push(id); state.accounts = state.accounts.filter(item => item.id !== id); } };
  const env = environment({ sourceOverrides,
    globals:{AppStorage:{get:key=>key==='appInForeground'?state.foreground:undefined}},
    commons: { DeviceForm: { PHONE: 'phone' }, Breakpoint: { SM: 'sm' } },
    imports: { feature_core: { getTaskActivityOwner: () => ({ recordSummary: async () => {} }) },
      account: { getAccountManager: () => manager,
      AccountType: { MICROSOFT: 'msa' } } } });
  const Subject = env.load(SOURCE, true).AccountListSheet;
  const subject = new Subject();
  subject.getUIContext = () => ({ showAlertDialog: options => { state.dialogs.push(options); } });
  subject.openLoginFirst = login;subject.onLoginConsumed=()=>{state.consumed=(state.consumed||0)+1;};
  subject.onAccountsChanged = () => { state.notifications++; };
  subject.aboutToAppear();
  return { subject, state, one, two };
}

/** 先选新账号再返回旧凭据结果，旧结果不得把当前账号改成需要重新登录。 */
async function loginRace(sourceOverrides) {
  const f = fixture(sourceOverrides);
  await f.subject.selectAccount('two');
  f.two.resolve(true); await settle();
  assert.equal(f.subject.currentLoginState, 'usable');
  assert.equal(f.subject.loginStateText_(), '可自动登录');
  f.one.resolve(false); await settle();
  assert.equal(f.subject.currentId, 'two');
  assert.equal(f.subject.currentLoginState, 'usable');
  f.subject.aboutToDisappear();
}
// 持久索引首项暂不可读，页面上的唯一可用账号必须仍是一行可选择的账号。
{
  const { subject, state } = fixture();
  state.selected = '';
  state.accounts.splice(0, 1);
  subject.refresh();
  assert.equal(subject.currentAcc, null);
  assert.deepEqual(Array.from(subject.otherAccs, account => account.id), ['two']);
  await subject.selectAccount('two');
  assert.equal(subject.currentId, 'two');
  assert.deepEqual(state.selectCalls, ['two']);
  subject.aboutToDisappear();
}
await loginRace();
pass('迟到的本地凭据状态不能覆盖新账号，文案不伪称远端令牌有效');

{
  const recovery = deferred();
  const { subject, state } = fixture(undefined, recovery);
  assert.equal(subject.currentId, 'one');
  recovery.resolve(); await settle();
  assert.equal(subject.currentId, 'two');
  assert.equal(state.notifications, 1);
  subject.aboutToDisappear();
  pass('重开账号页后等待密钥恢复结果，并按重新读到的原选择同步首页');
}

for(const stateName of ['accepted','selection-changed','background','closed']){
  const recovery=stateName==='selection-changed'?deferred():undefined;
  const {subject,state}=fixture(undefined,recovery,false,true);
  assert.equal(state.consumed,1);assert.equal(subject.showAddSheet,false);
  if(recovery)recovery.resolve();
  if(stateName==='background')state.foreground=false;
  if(stateName==='closed')subject.aboutToDisappear();
  await settle();
  assert.equal(subject.showAddSheet,stateName==='accepted',stateName);
  if(stateName==='accepted'){
    assert.equal(subject.loginTarget_.id,'one');assert.equal(subject.directLogin_,true);
    assert.equal(subject.openLogin_('one'),false,'禁止重复打开');
  }
  if(stateName!=='closed')subject.aboutToDisappear();
}
pass('点击提醒仅为原玩家打开一次设备授权，等待时切号、返回后台或离页都不自动授权');

// 运行面板的真实二次确认及离页保护。仅用管理器替身控制队列等待点，持久提交由存储回归另验。
for(const scenario of ['success','cancel','background','disposed','rejected']){
  const {subject,state}=fixture(undefined,undefined,true);
  await settle();
  assert.equal(state.ordinaryRetries,1);assert.equal(subject.unavailableCount_,1);
  const row=subject.missingLogins_[0];assert(row.signedInAgain);
  await subject.confirmMissing_(row.reference);assert.equal(state.forgotten,0);
  await subject.prepareMissing_(row.reference);assert.equal(subject.missingConfirmation_,row.reference);
  if(scenario==='cancel'){
    subject.cancelMissing_(row.reference);await settle();
    await subject.confirmMissing_(row.reference);assert.equal(state.forgotten,0);
    assert.equal(subject.missingConfirmation_,0);assert.notEqual(subject.missingLogins_[0].reference,row.reference);
  }else{
    state.failure=scenario==='rejected';
    state.writing=deferred();
    const done=subject.confirmMissing_(row.reference);
    await subject.confirmMissing_(row.reference);
    if(scenario==='disposed')subject.aboutToDisappear();
    if(scenario==='background')state.foreground=false;
    state.writing.resolve();await done;
    assert.equal(state.forgotten,scenario==='success'?1:0);
    assert.equal(state.notifications,scenario==='success'?2:1);
    if(scenario==='success')assert.equal(subject.unavailableCount_,0);
  }
  assert.deepEqual(state.removals,[]);assert.deepEqual(state.selectCalls,[]);
  if(scenario!=='disposed')subject.aboutToDisappear();
  assert.equal(state.live.size,0);
}
pass('重开先重试，失效微软记录仅由前台明确确认移除，取消、后台、退役与保存失败均保留');

await assert.rejects(() => loginRace({ [SOURCE]: source => source.replaceAll(
  'if (this.alive && epoch === this.loginStateEpoch && acc.id === this.currentId)', 'if (this.alive)') }),
assert.AssertionError);
pass('撤回凭据状态世代和身份屏障的负控会被真实组件断言识别');

{
  const { subject, one } = fixture();
  subject.aboutToDisappear();
  one.resolve(false); await settle();
  assert.equal(subject.currentLoginState, 'checking');
  pass('关闭后的本地凭据结果不再发布页面状态');
}

{
  const { subject, state } = fixture();
  subject.armDelete('one');
  assert.equal(state.removals.length, 0);
  const cancelled = state.dialogs.at(-1);
  cancelled.primaryButton.action(); cancelled.secondaryButton.action(); await settle();
  assert.deepEqual(state.removals, []);
  subject.armDelete('one');
  const replaced = state.dialogs.at(-1);
  subject.armDelete('one');
  const stale = state.dialogs.at(-1);
  replaced.secondaryButton.action(); await settle();
  assert.deepEqual(state.removals, [], '旧弹窗不能借用同账号的新确认世代');
  await subject.selectAccount('two');
  stale.secondaryButton.action(); await settle();
  assert.deepEqual(state.removals, []);
  subject.armDelete('one');
  const retired = state.dialogs.at(-1);
  subject.aboutToDisappear(); retired.secondaryButton.action(); await settle();
  assert.deepEqual(state.removals, []);
  pass('取消、切换账号及关闭后原删除确认均不能派发删除');
}

{
  const { subject, state } = fixture();
  subject.armDelete('one'); state.dialogs.at(-1).secondaryButton.action(); await settle();
  assert.deepEqual(state.removals, ['one']);
  assert.equal(state.notifications, 1);
  assert.equal(subject.accounts.length, 1);
  subject.aboutToDisappear();
  pass('明确第二次确认才进入原删除队列并通知父页面一次');
}

{
  const { subject, state } = fixture();
  subject.refreshingId = 'one';
  await subject.selectAccount('two');
  subject.armDelete('two');
  assert.deepEqual(state.selectCalls, []);
  assert.equal(state.dialogs.length, 0);
  subject.refreshingId = '';
  subject.showAccountInformation_();
  assert.match(state.dialogs.at(-1).message, /uuid-one/);
  assert.doesNotMatch(state.dialogs.at(-1).message, /token|encrypted|ciphertext/);
  subject.aboutToDisappear();
  pass('刷新忙态阻止切换和移除，完整身份查看不触碰账号秘密序列化');
}

/**
 * 登录刷新和角色切换使用独立延后门；生产方法本身控制互斥、持久化与页面发布。
 * 所有门都是内存Promise，fixture没有真实网络、计时器或需要回收的大文件。
 */
function operationFixture() {
  const state = { refreshCalls: 0, persistCalls: 0, notifications: 0,
    name: 'Player-one', refreshError: null, persistError: null,
    refreshGate: deferred(), persistGate: deferred() };
  const account = { id: 'one', uuid: 'uuid-one', type: 'msa',
    getDisplayName: () => state.name, getSkinUrl: () => null, getSkinVariant: () => null,
    getCapeUrl: () => null, getCapeAlias: () => null, isUsable: async () => true,
    refresh: async () => {
      state.refreshCalls++; await state.refreshGate.promise;
      if (state.refreshError) throw state.refreshError;
      state.name = 'Refreshed';
    } };
  const manager = { loginMigrationKind: () => "", isReady: () => true, list: () => [account], getSelectedId: () => 'one', getAvailableSelection: () => account,
    persistOne: async () => {
      state.persistCalls++; await state.persistGate.promise;
      if (state.persistError) throw state.persistError;
    } };
  const env = environment({ commons: { DeviceForm: { PHONE: 'phone' }, Breakpoint: { SM: 'sm' } },
    imports: { feature_core: { getTaskActivityOwner: () => ({ recordSummary: async () => {} }) },
      account: { getAccountManager: () => manager,
      AccountType: { MICROSOFT: 'msa' } } } });
  const Subject = env.load(SOURCE, true).AccountListSheet;
  const subject = new Subject();
  subject.onAccountsChanged = () => { state.notifications++; };
  subject.aboutToAppear();
  return { subject, state, account, env };
}

{
  const { subject, state, account } = operationFixture();
  const refreshing = subject.refreshAccount(account);
  assert.equal(await subject.refreshAccount(account), false, '忙态不重复刷新');
  assert.equal(state.refreshCalls, 1);
  state.refreshGate.resolve(); state.persistGate.resolve(); await refreshing;
  assert.equal(state.notifications, 1);
  assert.equal(subject.refreshingId, '');
  assert.equal(await subject.refreshAccount({...account,type:'mojang'}), false);
  assert.equal(state.refreshCalls, 1, '历史第三方角色不能再调用刷新服务');
  subject.aboutToDisappear();
  pass('阻止重复刷新，旧版第三方账号不能刷新');
}

{
  const { subject, state, account } = operationFixture();
  await settle();
  const pending = subject.refreshAccount(account);
  const gate = state.refreshGate;
  gate.resolve(); await settle();
  assert.equal(state.persistCalls, 1);
  subject.aboutToDisappear();
  const snapshot = { name: subject.currentName, error: subject.refreshErrorMsg,
    refreshing: subject.refreshingId };
  state.persistGate.resolve(); await pending;
  assert.deepEqual({ name: subject.currentName, error: subject.refreshErrorMsg,
    refreshing: subject.refreshingId }, snapshot);
  assert.equal(state.notifications, 1, '持久化已确认，退休页面仍须通知原父owner');
  await subject.refreshAccount(account);
  assert.equal(state.refreshCalls, 1);
}
pass('刷新保存期间退出时不更新旧页面，只通知父页面一次');

{
  const { subject, state, account } = operationFixture();
  await settle();
  const pending = subject.refreshAccount(account);
  subject.currentId = 'two'; subject.currentName = 'Other player';
  const gate = state.refreshGate;
  gate.resolve(); state.persistGate.resolve(); await pending;
  assert.equal(subject.currentName, 'Other player');
  assert.equal(state.notifications, 1);
  subject.aboutToDisappear();
}
pass('异步操作对象已变化时不重读覆盖新身份，仍通知已确认持久化结果');

{
  const { subject, state, account, env } = operationFixture();
  state.refreshError = new Error('same failure');
  const first = subject.refreshAccount(account); state.refreshGate.resolve(); await first;
  const oldTimer = [...env.timer.values()][0].fn;
  const second = subject.refreshAccount(account); await second;
  assert.equal(subject.refreshErrorMsg, '刷新失败，请稍后重试');
  oldTimer();
  assert.equal(subject.refreshErrorMsg, '刷新失败，请稍后重试', '上一轮同名错误计时器不能清除新错误');
  const currentTimer = [...env.timer.values()].at(-1).fn;
  subject.aboutToDisappear(); currentTimer();
  assert.equal(subject.refreshErrorMsg, '刷新失败，请稍后重试', '退休后计时器不能写本地状态');
  pass('错误计时器按操作世代及页面存活围栏，旧同名错误不误清新错误');
}

{
  const { subject, state, account } = operationFixture();
  state.persistError = new Error('disk rejected');
  const pending = subject.refreshAccount(account);
  state.refreshGate.resolve(); state.persistGate.resolve(); await pending;
  assert.equal(state.notifications, 0);
  assert.match(subject.refreshErrorMsg, /刷新失败/);
  assert.doesNotMatch(subject.refreshErrorMsg,/disk rejected/,'原始服务错误不可暴露在账号面板');
  assert.equal(subject.refreshingId, '');
  subject.aboutToDisappear();
  pass('刷新凭据持久化失败不广播成功，原页面显示失败并释放忙态');
}

assert.deepEqual(hashes(), before, '运行期间源码保持稳定');
fs.mkdirSync(output, { recursive: true });
fs.writeFileSync(path.join(output, 'receipt.json'), JSON.stringify({ schemaVersion: 1, startedAt,
  completedAt: new Date().toISOString(), status: 'PASS', groups, sourceHashes: before,
  limitations: ['未执行ArkUI Builder', '未执行SDK编译或设备视觉验证'] }, null, 2) + '\n');
console.log('PASS account list UI host regressions; receipt=' + path.join(output, 'receipt.json'));
