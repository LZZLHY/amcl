/** 执行真实页面的父子交接方法；模拟 OS PID/锁观测，策略仍来自生产纯函数。
 * 验证旧进程活着不能派发、仅新进程重试一次，以及异步出帧后故障不触发重启。
 */
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import compiler from './lib/ets-compiler.mjs';
import { makePureEtsLoader } from './lib/load-pure-ets.mjs';
const registry = makePureEtsLoader()('launch/src/main/ets/GraphicsProfileRegistry.ets');
const policy = makePureEtsLoader({ launch: registry })('entry/src/main/ets/runtime/GraphicsRecoveryPolicy.ets');
/** 按方法边界抽取原文，任何方法改名或边界缺失均显式失败，避免执行手抄的控制流。 */
function methods(file, names, dependencies) {
  const source = fs.readFileSync(new URL('../' + file, import.meta.url), 'utf8').replaceAll('\r\n', '\n');
  const bodies = names.map(name => {
    const match = new RegExp('  private (?:async )?' + name + '\\(').exec(source); assert.ok(match, name);
    const end = source.indexOf('\n  }', match.index); assert.ok(end > match.index);
    return source.slice(match.index, end + 4);
  });
  const js = compiler.transpileModule('class Probe {\n' + bodies.join('\n') + '\n}\nmodule.exports=Probe;',
    { compilerOptions: { target: compiler.ScriptTarget.ES2020 } }).outputText;
  const module = { exports: {} };
  new Function('module', ...Object.keys(dependencies), js)(module, ...Object.values(dependencies));
  return module.exports;
}
const id = '01234567-89ab-cdef-0123-456789abcdef';
const ticket = { id, parentPid: 21, activityId: 100, rootActivityId: 100, attempt: 0, createdAt: 1000,
  version: '26.2', mcDir: '/mc', gameDir: '/mc/world', jdk: '25', xmx: 2048, preferenceStamp: 'auto', retryProfile: '' };
const failure = { id, parentPid: 21, activityId: 100, childPid: 22, createdAt: 1200, profile: 'mobilegl',
  nextProfile: 'mobileglues', stage: 'admission', code: 'vulkan_capability_rejected', presentCount: 0, automatic: true };
for (const scenario of ['dead', 'waiting', 'alive', 'unknown', 'new-selection', 'explicit', 'account', 'isolation', 'jdk', 'slot', 'memory', 'jvm', 'process']) {
  let now = 1500, iterations = 0, claimed = 0; const dispatches = [];
  let subject;
  // 初始状态先由生产方法生成摘要，再单独改变每种实际启动条件。摘要值不在夹具里伪造。
  const player = { id:'private-id', uuid:'private-uuid' };
  const Probe = methods('entry/src/main/ets/pages/Index.ets', ['recoverGraphics_', 'graphicsLaunchStamp_', 'assertGraphicsRetry_', 'launchScopeKey_'], {
    getAccountManager: () => ({ getSelectedId:()=>player.id, getSelectedForLaunch:()=>player }),
    resolveInstanceGameDir: (_root,_version,isolation) => isolation ? '/mc/world' : '/mc',
    ProductInputProfile: { selection:()=>({isolatedGameProcess:subject.isolated}) },
    ...policy, Date: { now: () => now },
    // 原图形恢复矩阵运行于default：新增store授权比较不能替代既有PID/锁/候选判据。
    GameRunAdmission: { isAllowed: () => true, assertToken() {} },
    setTimeout: fn => { now += 100; iterations++; if (scenario === 'new-selection') subject.pendingGraphicsRecoveryId_ = 'new'; fn(); },
    testNapi: { desktopProcessId: () => 21,
      desktopGameProcessState: () => scenario === 'unknown' ? -1 : scenario === 'waiting' && iterations < 2 ? 1 : 0,
      desktopProcessAlive: () => ['alive', 'new-selection'].includes(scenario) ? 1 : scenario === 'waiting' && iterations < 2 ? 1 : 0 },
    GraphicsHistoryStore: { outcome: () => undefined },
    GraphicsRecoveryStore: { preferenceHash: text => createHash('sha256').update(text).digest('hex'),
      ticket: () => ticket, failure: () => failure, claim: () => { claimed++; return true; } },
    DesktopLaunchSnapshot: { discard() {} }, AppLogger: { warn() {} }, TAG: 'test', LOG_DOMAIN_LAUNCH: 1,
  });
  subject = new Probe();
  Object.assign(subject, { graphicsRecoveryPolling_: false, pendingGraphicsRecoveryId_: id, context: { filesDir: '/sandbox' },
    pendingRunAdmission_: '',
    mcVersion: '26.2', mcRoot: () => '/mc', graphicsPreferenceStamp_: () => subject.setting,
    versionIsolation:true, isolated:true, selectedJdkVersion:'auto', slot:'25:1', selected:'25', memory:2048, setting:'auto',
    getPrefManager_:()=>({resolveLaunch:()=>({jdkVersion:'',xmx:subject.memory})}),
    getLaunchCoordinator_:()=>({resolveJdk:()=>subject.selected}),
    getJdkManager_:()=>({installedSlotIdentity:()=>subject.slot}),
    safeToast_() {}, performLaunch: async retry => {
      assert.ok(scenario === 'dead' || iterations >= 2); dispatches.push(retry);
    } });
  ticket.preferenceStamp=subject.graphicsLaunchStamp_(ticket.gameDir,ticket.jdk,ticket.xmx);
  assert.match(ticket.preferenceStamp,/^[a-f0-9]{64}$/);
  assert(!JSON.stringify(ticket).includes('private-'));
  if (scenario==='account') player.uuid='other-player';
  if (scenario==='isolation') subject.versionIsolation=false;
  if (scenario==='jdk') subject.selected='17';
  if (scenario==='slot') subject.slot='25:2';
  if (scenario==='memory') subject.memory=4096;
  if (scenario==='jvm') subject.setting='different JVM flags';
  if (scenario==='explicit') subject.setting='mobilegl';
  if (scenario==='process') subject.isolated=false;
  await subject.recoverGraphics_();
  assert.equal(subject.graphicsRecoveryPolling_, false);
  if (['dead', 'waiting'].includes(scenario)) {
    assert.deepEqual(dispatches, [{ rootActivityId: 100, attempt: 1, profile: 'mobileglues', launchStamp:ticket.preferenceStamp }]);
    assert.doesNotThrow(()=>subject.assertGraphicsRetry_(dispatches[0]));
    player.id='late-change';
    assert.throws(()=>subject.assertGraphicsRetry_(dispatches[0]),/手动重新启动/);
    await subject.recoverGraphics_(); assert.equal(claimed, 1, '不能重复消费故障');
    assert.equal(subject.preLaunchGameDir, ticket.gameDir);
  } else { assert.equal(dispatches.length, 0, scenario); assert.equal(claimed, 0, scenario); }
}
// 原生产recordLaunchFailure_现以Promise<boolean>确认耐久保存。控制该边界兑现，
// 核实保存前绝不能report/exit，保存失败仍保留故障而不派发恢复，重复心跳只入一次。
for (const [frames, saved] of [0, 1, 400].flatMap(frames => [true, false].map(saved => [frames, saved]))) {
  const reports = []; let exits = 0, records = 0;
  let finishSaving;
  const saveJob = new Promise(resolve => { finishSaving = resolve; });
  const state = { schemaVersion: 1, pid: 22, profile: 'mobilegl', provider: 'GLFW', presentCount: frames,
    failureSequence: 1, failureStage: 'window-create-failed', failureCode: 0x3003, failurePresentCount: frames, surfaceGeneration: 1 };
  const Probe = methods('entry/src/main/ets/pages/McGamePage.ets', ['requestGraphicsRecovery_', 'pollGraphicsFailure_'], {
    ...policy, testNapi: { desktopProcessId: () => 22, mcGetGraphicsRuntimeFailure: () => JSON.stringify(state) },
    GraphicsRecoveryStore: { report: (_files, report) => reports.push(report) },
    AppStorage: { get: () => true }, AppLogger: { flush() {} }, TAG: 'test', LOG_DOMAIN_LAUNCH: 1,
  });
  const subject = new Probe();
  Object.assign(subject, { graphicsRecoveryTicket_: ticket, graphicsRecoveryAutomatic_: true, graphicsRecoveryNext_: 'mobileglues',
    graphicsCurrentProfile_: 'mobilegl', graphicsCurrentVersion_: '26.2', graphicsFaultHandled_: false, mcStarted: true,
    context: { filesDir: '/sandbox' }, launchLogger_: () => ({ warn() {} }),
    recordLaunchFailure_: () => { records++; return saveJob; },
    reportGraphicsHistory_: () => {}, requestExit_: () => exits++ });
  subject.pollGraphicsFailure_(); subject.pollGraphicsFailure_();
  assert.equal(records, 1, '重复心跳只记录一次');
  assert.equal(reports.length, 0, '耐久保存完成前不能向父进程报告恢复');
  assert.equal(exits, 0, '耐久保存完成前不能退出故障进程');
  finishSaving(saved); await saveJob; await Promise.resolve();
  assert.equal(reports.length, saved && frames === 0 ? 1 : 0);
  assert.equal(exits, saved && frames === 0 ? 1 : 0);
  if (saved && !frames) assert.equal(reports[0].childPid, 22);
  if (saved) { subject.pollGraphicsFailure_(); assert.equal(records, 1, '已保存故障不能重复handoff'); }
  else {
    assert.equal(subject.graphicsFaultHandled_, false, '保存失败须保留后续重试资格');
    subject.pollGraphicsFailure_(); assert.equal(records, 2, '下一次明确心跳仍可重试保存');
    await Promise.resolve(); assert.equal(reports.length, 0); assert.equal(exits, 0);
  }
}
console.log('graphics-recovery-handoff PASS: actual parent wait/claim/dispatch; 6 child frame/save cases verify durable-before-handoff, failure retry and post-frame refusal');

// 调用真实页面采集器，证明5秒节流、倒退时钟、退出强制快照和PID/后端身份拒绝。
// 只替换NAPI与日志系统边界，JSON校验继续执行生产解析器。
{
  let now = 10000, reads = 0;
  const logs = [];
  const state = { schemaVersion: 1, pid: 22, profile: 'mobilegl', provider: 'SDL3', apiFamily: 'OPENGL',
    presentCount: 17, failureSequence: 0, failureStage: '', failureCode: 0, failurePresentCount: 0, surfaceGeneration: 3,
    samplesEnabled: true };
  const Probe = methods('entry/src/main/ets/pages/McGamePage.ets', ['collectGraphicsMetrics_'], {
    ...policy, Date: { now: () => now }, testNapi: { desktopProcessId: () => 22,
      mcGetGraphicsRuntimeState: () => { reads++; return JSON.stringify(state); } }, TAG: 'test', LOG_DOMAIN_LAUNCH: 1,
  });
  const subject = new Probe();
  Object.assign(subject, { mcStarted: true, graphicsFirstPresentAt_: 0, reportGraphicsHistory_: () => {}, graphicsCurrentProfile_: 'mobilegl', graphicsMetricsAt_: 0,
    launchLogger_: () => ({ info: (_tag, text) => logs.push(text), warn() {} }) });
  subject.collectGraphicsMetrics_();
  assert.equal(reads, 1); assert.match(logs[1], /present_count=17/);
  now += 4999; subject.collectGraphicsMetrics_(); assert.equal(reads, 1);
  now++; state.presentCount = 18; subject.collectGraphicsMetrics_(); assert.equal(reads, 2);
  subject.collectGraphicsMetrics_(true); assert.equal(reads, 3);
  now = 1; subject.collectGraphicsMetrics_(); assert.equal(reads, 4, '墙钟倒退不能无限停止采集');
  state.pid = 23; subject.collectGraphicsMetrics_(true); assert.equal(logs.length, 8);
  state.pid = 22; state.profile = 'mobileglues'; subject.collectGraphicsMetrics_(true); assert.equal(logs.length, 8);
  subject.mcStarted = false; subject.collectGraphicsMetrics_(true); assert.equal(reads, 6);
}
console.log('graphics-observation collector PASS: production page scheduling, final snapshot, identity guards');

// 静默模式必须同时保住一次自动候选历史回执，并在回执完成后停止取样和日志。
// 未提供samplesEnabled的旧JSON也不能默认获得持续诊断资格。
for (const explicit of [false, undefined]) {
  let now = 10000, reads = 0, outcomes = 0;
  const logs = [];
  const state = { schemaVersion: 1, pid: 22, profile: 'mobilegl', provider: 'SDL3', apiFamily: 'OPENGL',
    presentCount: 300, failureSequence: 0, failureStage: '', failureCode: 0, failurePresentCount: 0,
    surfaceGeneration: 3, samplesEnabled: explicit };
  const Probe = methods('entry/src/main/ets/pages/McGamePage.ets', ['collectGraphicsMetrics_'], {
    ...policy, Date: { now: () => now }, testNapi: { desktopProcessId: () => 22,
      mcGetGraphicsRuntimeState: () => { reads++; return JSON.stringify(state); } }, TAG: 'test', LOG_DOMAIN_LAUNCH: 1,
  });
  const subject = new Probe();
  Object.assign(subject, { mcStarted: true, graphicsFirstPresentAt_: 0, graphicsCurrentProfile_: 'mobilegl',
    graphicsMetricsAt_: 0, graphicsRecoveryTicket_: {}, graphicsRecoveryAutomatic_: true,
    graphicsHistoryScope_: 'scope', graphicsOutcomeSent_: false,
    reportGraphicsHistory_: () => { outcomes++; subject.graphicsOutcomeSent_ = true; },
    launchLogger_: () => ({ info: (_tag, text) => logs.push(text), warn() {} }) });
  subject.collectGraphicsMetrics_(); assert.equal(reads, 1); assert.equal(outcomes, 0);
  now += 10000; subject.collectGraphicsMetrics_(); assert.equal(reads, 2); assert.equal(outcomes, 1);
  now += 10000; subject.collectGraphicsMetrics_(); subject.collectGraphicsMetrics_(true);
  assert.equal(reads, 2, '静默且无回执待办时不再取快照，退出也不复活采样');
  assert.deepEqual(logs, [], '必要历史观察不能悄悄恢复周期日志');
}
console.log('graphics-observation quiet PASS: history retained, old JSON fails silent, no steady-state collection');
