/** 平板派发/返回控制面和活动行更新的宿主回归；不把 AbilityResult 当 JVM 退出码。 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import compiler from './lib/ets-compiler.mjs';
import { makePureEtsLoader } from './lib/load-pure-ets.mjs';

const rejectedQa = new Proxy({}, {get: (_target, name) => assert.fail('普通返回Want误入JDK资格探针：' + String(name))});
const jdkWant = makePureEtsLoader({
  commons: {DiagnosticPolicy: {hasTestHooks: () => true}},
  '@kit.AbilityKit': rejectedQa, '@kit.CoreFileKit': rejectedQa, feature_system: rejectedQa,
  './NativeProbeRegistry': rejectedQa, './ProbeRegistryModel': rejectedQa,
})('entry/src/main/ets/devtools/JdkQualificationWant.ets');

const index = fs.readFileSync(new URL('../entry/src/main/ets/pages/Index.ets', import.meta.url), 'utf8');
// 派发和设置保存现经同一个惰性偏好 getter。使用 SDK AST 按真实成员边界提取，
// 保留 getter 的缓存及构造判据；各场景只把既有偏好端口放入真实缓存字段。
const indexAst = compiler.createSourceFile('Index.ets', index, compiler.ScriptTarget.Latest, true);
const indexComponent = indexAst.statements.find(node => node.members?.some(member => member.name?.getText(indexAst) === 'getPrefManager_'));
// 仅依赖组件成员的语法边界，保留字段初始化与其后方法，注释及缩进不参与定位。
const first = indexComponent.members.find(m => m.name?.getText(indexAst) === 'desktopPreparing');
const next = indexComponent.members.find(m => m.name?.getText(indexAst) === 'jumpToDownloadSub');
assert.ok(first?.initializer && next?.body && next.pos > first.pos);
const start = first.name.getStart(indexAst), finish = next.pos;
const prefGetter = indexComponent?.members.find(member => member.name?.getText(indexAst) === 'getPrefManager_');
assert.ok(prefGetter?.body, '必须提取生产偏好 getter，不能用夹具方法替代惰性访问');
const observeDispatch = indexComponent.members.find(member => member.name?.getText(indexAst) === 'observeGameDispatch_');
// 使用真实重试围栏，夹具只提供原启动快照的可控摘要。
const retryGuard = indexComponent.members.find(member => member.name?.getText(indexAst) === 'assertGraphicsRetry_');
const compiled = compiler.transpileModule('class Probe {\n' + prefGetter.getText(indexAst) + '\n' + observeDispatch.getText(indexAst) + '\n' + retryGuard.getText(indexAst) + '\n' + index.slice(start, finish)
  + '\n}\nmodule.exports=Probe;', { compilerOptions: { target: compiler.ScriptTarget.ES2020 } }).outputText;

for (const combination of [{ state: 0, desktop: false }, { state: 1, desktop: false },
  { state: 1, desktop: false, enabled: false }, { state: 0, desktop: true },
  { state: 0, desktop: false, ticketFailure: true }]) {
  let callback;
  let currentState = combination.state;
  const starts = [];
  const recoveryTickets = [];
  const recoveryOwners = [];
  const intents = [];
  const module = { exports: {} };
  const values = { ProductInputProfile: { selection: () => ({ isolatedGameProcess: combination.enabled !== false, desktopWindow: combination.desktop }),
      canChooseTabletProcess: () => !combination.desktop },
    // default控制面没有商店门控；Host明确为空闲，保留原PID/锁状态组合的真实分支。
    getGameSessionHost: () => ({ isRunning: () => false }),
    GameRunAdmission: { assertToken() {}, installTicket() {} },
    // 系统UUID和父恢复登记是运输边界；冻结token并记录实际派发前的原活动身份。
    util: { generateRandomUUID: () => 'A1234567-1234-4123-8123-123456789ABC' },
    SessionRecoveryRuntime: { coordinator: () => ({ trackLaunch: async (activity, token) => intents.push({ activity, token }) }) },
    GameLayoutJournal: { importPending: async () => ({ imported: 0, pending: 0, deferred: false, conflicts: [] }) },
    DesktopLaunchSnapshot: { pending: () => false, prepare: async () => ({ id: 'snapshot', account: 'account' }), discard() {} },
    getGraphicsRecoveryOwner: () => ({ replace: (id, admission) => { recoveryOwners.push({ id, admission }); } }),
    GraphicsRecoveryStore: { create: (_files, ticket) => {
      recoveryTickets.push(ticket); if (combination.ticketFailure) throw Error('injected ticket write failure');
    } },
    testNapi: { desktopProcessId: () => 100, desktopGameProcessState: () => {
      if (currentState === 'throw') throw new Error('lock query failed'); return currentState;
    } },
    AppLogger: { info() {}, warn() {}, error() {} }, TAG: 'test', LOG_DOMAIN_LAUNCH: 1,
    AppStorage: { setOrCreate() {} } };
  new Function('module', ...Object.keys(values), compiled)(module, ...Object.values(values));
  const subject = new module.exports();
  subject.context = { filesDir: '/sandbox', startAbility: async want => { starts.push(want); },
    startAbilityForResult: (want, fn) => { callback = fn; starts.push({ ...want, mode: 'for-result' }); } };
  subject.prefManager_ = {};
  // 本回归观察可操作首页的启动/返回，开屏前输入门禁由启动专项验证。
  subject.startupFinished_ = true;
  // 测试没有实际图形窗口，保留派发前的壁纸释放边界。
  subject.shoreInput_ = { stopForGame() { subject.wallpaperRetired = true; } };
  subject.pendingRunAdmission_ = '';
  subject.graphicsLaunchStamp_ = () => 'fixture-preference-stamp';
  subject.mcRoot = () => '/mc'; subject.mcVersion = '1.16.5'; subject.preLaunchGameDir = '/mc/game';
  subject.preLaunchJdkVersion = '8'; subject.preLaunchXmx = 1024;
  await subject.performLaunch();
  assert.equal(Boolean(subject.wallpaperRetired), combination.state === 0);
  assert.equal(intents.length, combination.state === 0 ? 1 : 0);
  if (intents.length) {
    assert.equal(intents[0].activity, starts[0].parameters.activityId);
    assert.equal(intents[0].token, 'a1234567-1234-4123-8123-123456789abc');
  }
  assert.equal(subject.desktopPreparing, false, '派发不能等待游戏终局才释放准备态');
  assert.equal(recoveryTickets.length, combination.state === 0 ? 1 : 0);
  if (recoveryTickets.length) {
    assert.equal(recoveryTickets[0].attempt, 0);
    assert.equal(recoveryTickets[0].parentPid, 100);
    assert.equal(recoveryTickets[0].preferenceStamp, 'fixture-preference-stamp');
  }
  if (recoveryTickets.length && !combination.ticketFailure) {
    assert.equal(recoveryOwners.at(-1)?.id, recoveryTickets[0].id, '只把真实落盘的原始票据交给恢复所有者');
    assert.equal(recoveryOwners.filter(record => record.id).length, 1);
  }
  if (combination.ticketFailure) {
    assert.equal(recoveryOwners.at(-1)?.id, '', '可选恢复不可用仍须正常派发首次启动');
    assert.ok(recoveryOwners.every(record => record.id === ''), '票据创建失败不能占用下一次恢复资格');
    const startCount = starts.length;
    await assert.rejects(() => subject.performLaunch({ rootActivityId: 100, attempt: 1, profile: 'mobileglues', launchStamp:'fixture-preference-stamp' }),
      /injected ticket write/, '重试票据丢失必须拒绝，不能重选原自动后端');
    assert.equal(starts.length, startCount);
  }
  if (combination.state === 0 && !combination.desktop) {
    assert.equal(typeof callback, 'function', '真正新建平板游戏必须登记结果callback');
    assert.equal(starts[0].mode, 'for-result');
    callback({ code: 0 }, { resultCode: -1 });
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(starts[1].abilityName, 'EntryAbility');
    assert.equal(starts[1].parameters.gameExitActivityId, starts[0].parameters.activityId);
    for (const blocked of [1, -1, -2, -3, 'throw']) {
      currentState = blocked;
      callback({ code: 0 }, { resultCode: -1 });
      await new Promise(resolve => setImmediate(resolve));
      assert.equal(starts.length, 2, '锁活跃或查询不可靠时，不因旧回调抢前台：' + blocked);
    }
  } else {
    assert.equal(callback, undefined, '桌面和聚焦既有游戏仍用普通startAbility');
    assert.equal(starts[0].abilityName, 'GameAbility');
  }
}
console.log('PASS: production tablet dispatch returns immediately; result callback requests host, never classifies JVM outcome');

// 真实保存方法不改变当前路线，必须等到持久化确认；并发点击和失败不可留下假“已保存”。
{
  let resolveSave, rejectSave, saves = 0;
  const module = { exports: {} };
  const values = { ProductInputProfile: { canChooseTabletProcess: () => true },
    AppLogger: { warn() {} }, TAG: 'test', LOG_DOMAIN_LAUNCH: 1 };
  new Function('module', ...Object.keys(values), compiled)(module, ...Object.values(values));
  const subject = new module.exports();
  subject.tabletIndependentGameProcess = true;
  subject.prefManager_ = { tabletIndependentGameProcess:true, saveTabletIndependentGameProcess(requested) {
    saves++;
    return new Promise((resolve, reject) => { resolveSave = () => { this.tabletIndependentGameProcess=requested; resolve(); }; rejectSave = reject; });
  } };
  const first = subject.changeTabletProcess_(false);
  assert.equal(subject.tabletProcessSaving, true);
  await subject.changeTabletProcess_(true);
  assert.equal(saves, 1);
  rejectSave(new Error('disk failure'));
  await first;
  assert.equal(subject.tabletIndependentGameProcess, true);
  assert.equal(subject.tabletProcessSaving, false);
  assert.match(subject.tabletProcessMessage, /保存失败/);
  const second = subject.changeTabletProcess_(false);
  resolveSave();
  await second;
  assert.equal(subject.tabletIndependentGameProcess, false);
  assert.match(subject.tabletProcessMessage, /重启启动器/);
}
console.log('PASS: setting persistence waits, concurrent saves excluded, failures restore visible choice');

const home = fs.readFileSync(new URL('../entry/src/main/ets/pages/tabs/HomeTab.ets', import.meta.url), 'utf8');
const keys = [...home.matchAll(/\(rec: ActivityRecord, idx: number\) => ([^\r\n]+)\)/g)];
assert.equal(keys.length, 2, '横竖屏各一条最近活动ForEach');
for (const match of keys) {
  const key = new Function('rec', 'idx', 'return ' + match[1]);
  assert.notEqual(key({ startedAt: 55, status: 'aborted' }, 0), key({ startedAt: 55, status: 'success' }, 0),
    '同一活动从RUNNING回退显示取消后，终态成功必须更新builder身份');
  assert.notEqual(key({ startedAt: 55, status: 'success' }, 0), key({ startedAt: 55, status: 'crashed' }, 0));
}
console.log('PASS: both production activity row keys change for canceled/success/crashed transitions');

// 确认返回 Want 接上 Entry 的同一恢复入口；参数只用于唤醒，不传递成功/失败结局。
const entry = fs.readFileSync(new URL('../entry/src/main/ets/entryability/EntryAbility.ets', import.meta.url), 'utf8');
const entryStart = entry.indexOf('  onNewWant(want: Want,');
const entryEnd = entry.indexOf('\n  /**', entryStart);
assert.ok(entryStart > 0 && entryEnd > entryStart);
const entryCompiled = compiler.transpileModule('class Probe {\n' + entry.slice(entryStart, entryEnd)
  + '\n}\nmodule.exports=Probe;', { compilerOptions: { target: compiler.ScriptTarget.ES2020 } }).outputText;
// 正式商店与侧载均经过原游戏退出身份守卫；只有侧载产品消费更新恢复参数。
// 参数边界替身只记录真实调用，恢复结局仍由被抽取的生产onNewWant判定。
for (const distribution of ['none', 'app_gallery', 'developer_id']) for (const value of [55, 0, -1, '55', 1.5, undefined]) {
  // 同一前后台/返回事件应继续恢复游戏，只有原自签渠道能继续调试更新。
    const storeChannel=distribution==='app_gallery';
    const {DistributionPolicy,DistributionChannel}=makePureEtsLoader()('commons/src/main/ets/common/DistributionPolicy.ets');
    DistributionPolicy.configure(storeChannel?DistributionChannel.Store:DistributionChannel.Sideload,distribution);
    const module = { exports: {} }; let recoveries = 0, updateRecoveries = 0, internalReturns = 0;
  const context = { filesDir: '/sandbox' };
  const want = { parameters: { gameExitActivityId: value,
    amclSideloadUpdateTransaction: 'fixture-transaction', amclSideloadUpdateNonce: 'fixture-nonce' } };
  const values = {
    // 回流标志只抑制本机使用计数，不能替代游戏活动号和更新身份校验。
    MessageLifecycle:{internalReturn(){internalReturns++;}},
    ProductQa: { activate: () => false }, runJdkQualificationWant: jdkWant.runJdkQualificationWant,
    AppLogger: { info() {} }, TAG: 'test', LOG_DOMAIN_LAUNCH: 1,
    AppStorage: { setOrCreate() {} }, ProductBuildProfile: { storeChannel }, DistributionPolicy,
    SideloadUpdateService: { get(actualContext) {
      assert.equal(actualContext, context);
      return { recover(id, nonce) { assert.equal(id, 'fixture-transaction'); assert.equal(nonce, 'fixture-nonce'); updateRecoveries++; } };
    } },
  };
  new Function('module', ...Object.keys(values), entryCompiled)(module, ...Object.values(values));
  const subject = new module.exports();
  subject.context = context;
  subject.consumeDesktopLaunchWant = () => {};
  subject.consumeNotificationWant = () => {};
  subject.extractImportUri = () => '';
  subject.recoverExitedGameSessions_ = () => { recoveries++; };
  subject.onNewWant(want, {});
  assert.equal(internalReturns,1,'所有夹具都带有本机更新回流参数');
  assert.equal(recoveries, value === 55 ? 1 : 0);
  assert.equal(updateRecoveries, distribution==='none' ? 1 : 0, '产品守卫必须实际隔离更新恢复');
}
console.log('PASS: production Entry return Want invokes the existing guarded recovery entry');
