/**
 * 用生产Registry、活动owner、历史store、账本及EvidenceIO验证完整接线；只替换SDK边界和
 * 业务producer，禁止复制attempt分配/终态/重试算法。成功后关闭所有timer和本轮独占夹具。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { evidenceRuntime } from './lib/evidence-test-runtime.mjs';

const deferred = () => { let resolve; const promise = new Promise(done => { resolve = done; }); return { promise, resolve }; };
const turn = () => new Promise(resolve => setImmediate(resolve));

async function fixture(imports = {}) {
  const pref = { value: '', fail: false };
  const storage = new Map();
  const runtime = evidenceRuntime({ appStorage: { get: key => storage.get(key), setOrCreate: (key, value) => storage.set(key, value) }, imports: {
    ...imports,
    './DownloadManager': { formatBytes: String },
    '@kit.ArkData': { preferences: { getPreferences: async () => ({
      get: async () => pref.value,
      async put(_key, value) { if (pref.fail) throw new Error('history fixture IO'); pref.value = value; },
      async flush() {},
    }) } },
  } });
  const root = runtime.directory.replaceAll('\\', '/');
  const ledger = runtime.load('commons/src/main/ets/utils/ActivityLedger.ets');
  const scope = { beginMode: 'ok', closeFails: false };
  ledger.setLedgerScopeSink({ begin: () => { throw new Error('sync scope must not run'); },
    async beginAsync() { if (scope.beginMode === 'reject') throw new Error('native scope rejected'); return scope.beginMode !== 'false'; },
    end() {}, async endAsync() { if (scope.closeFails) throw new Error('native close fixture IO'); }, endAll() {} });
  ledger.setLedgerProcessRunNonce('task-owner-fixture');
  ledger.configureLedgerMaintenanceOwner(true); ledger.ledgerBeginMaintenanceBatch(root);
  const history = runtime.load('feature_core/src/main/ets/download/DownloadHistory.ets').getDownloadHistoryStore();
  await history.init(runtime.context);
  const owner = runtime.load('feature_core/src/main/ets/download/TaskActivityOwner.ets').getTaskActivityOwner();
  owner.configure(root, root);
  owner.setForeground(true);
  const model = runtime.load('feature_core/src/main/ets/download/UnifiedDownloadTask.ets');
  const Registry = runtime.load('feature_core/src/main/ets/download/DownloadTaskRegistry.ets').DownloadTaskRegistry;
  // 整合包的确认和放弃走单例入口，每个 runtime 均有自己的模块缓存。
  const registry = Registry.instance();
  return { runtime, root, ledger, history, owner, model, registry, pref, scope,
    manifest: id => ledger.ledgerManifest(root, id),
    async close() {
      // 负对照意外启动异步操作时也先停补写计时器，再释放独占目录。
      owner.setForeground(false);
      await ledger.ledgerEndMaintenanceBatchAsync(root); runtime.close();
    },
    task(id, run = async () => {}) {
      const view = new model.UnifiedTaskView();
      view.id = id; view.title = id; view.category = model.TaskCategory.MOD; view.canCancel = true;
      let attempts = 0;
      const task = { view, async start() { attempts++; await run(view, attempts); view.state = model.UnifiedTaskState.DONE; },
        async retry() { return task.start(); }, async cancel() { view.state = model.UnifiedTaskState.ABORTED; },
        dispose() {}, purgeNativeOwner: () => true,
      };
      return task;
    },
  };
}

/** 只替换归档、持久选择和清理边界。真实任务决定暂停与终态，真实历史页异步读取磁盘账本。 */
async function packFixture() {
  const core = {}, mods = {}, plan = { files: [{ env: 'optional', path: 'mods/extra.jar' }] };
  const session = { id: 'pick', versionName: 'pack', plan, confirmed: false, selectedOptional: [] };
  const stats = { cancels: 0, confirms: 0, clears: 0, installs: 0 };
  const installer = {
    getSession: () => session, beginAttempt() {}, isCancelled: () => false,
    requestCancel() { stats.cancels++; }, async settleNativeOwners() {}, async prepare() { return session; },
    confirm() { stats.confirms++; session.confirmed = true; },
    async execute() { stats.installs++; return { versionName: 'pack', missing: [], warnings: [] }; },
    async discard() { stats.clears++; }, purgeNativeOwners: () => true,
  };
  const f = await fixture({
    feature_core: core, mods, './ModpackManifest': { ModpackEnv: { OPTIONAL: 'optional' }, modpackFileKey: file => file.path },
    './ModpackPackage': {}, './LauncherSkillBus': { LauncherSkillBus: { awaitingUser() {} } },
    './ModpackInstaller': { ModpackInstaller: class { constructor() { return installer; } },
      commitModpackRecoveryAbandonment() {} },
    './ModpackInstallSession': { assertModpackRecoveryAvailable() {}, claimModpackRecoveryDismissal: () => () => {},
      readModpackRecoveryDismissal: () => undefined },
    './ModpackRecoveryTasks': { readModpackRecoveryKind: async () => 'install',
      cleanupModpackRecoveryWork: async () => { stats.clears++; return true; } },
  });
  const load = f.runtime.load, download = 'feature_core/src/main/ets/download/';
  Object.assign(core, f.model, load(download + 'DownloadTaskRegistry.ets'), load(download + 'ProcessActivityCoordinator.ets'));
  const mod = load('mods/src/main/ets/ModpackInstallTask.ets');
  Object.assign(mods, mod, { modpackFileKey: file => file.path });
  const task = new mod.ModpackInstallTask({ sessionId: session.id, title: 'pack', versionName: 'pack',
    mcDir: f.root, filesDir: f.root, existingVersions: [] });
  const page = async id => (await f.history.readSnapshotAsync(() => false)).records.find(row => row.startedAt === id);
  return { ...f, pack: task, stats, installer, session, page,
    abandon: () => mod.abandonModpackRecovery(f.root, session.id, 'install') };
}

test('可选文件暂停后放弃、清理和保留三种取消均封账，历史页与磁盘一致', async () => {
  for (const mode of ['abandon', 'clear', 'retain']) {
    const f = await packFixture();
    try {
      await f.registry.enqueue(f.pack);
      const v = f.pack.view, id = v.startedAtMs;
      assert.equal(v.state, 'paused'); assert.equal(v.requiresConfirmation, true);
      assert.equal((await f.page(id)).status, 'running');
      if (mode === 'abandon') assert.equal(await f.abandon(), true);
      else await f.registry.cancel(v.id, mode === 'clear');
      assert.equal(v.state, 'aborted'); assert.equal((await f.page(id)).status, 'aborted', mode);
      assert.equal(f.manifest(id).state, f.ledger.LedgerState.ABORTED);
      assert.equal(f.owner.attempts_.size, 0); assert.equal(f.owner.pending_.size, 0);
      assert.equal(f.stats.clears, mode === 'retain' ? 0 : 1);
      assert.equal(v.canResume, mode === 'retain'); assert.equal(f.stats.installs, 0);
      if (mode !== 'retain') {
        await f.registry.resume(v.id); assert.equal(f.stats.installs, 0); continue;
      }
      // 原选择入口保留，旧取消回执不被新安装覆盖。活动号必须在出队后回报。
      let actual;
      await f.pack.confirmAndResume(f.registry, undefined, adapter => { actual = adapter.view.startedAtMs; });
      assert.equal(v.state, 'done'); assert.equal(actual, v.startedAtMs); assert(actual > id);
      assert.equal((await f.page(id)).status, 'aborted');
      const current = await f.page(actual);
      assert.equal(current.status, 'success'); assert.equal(current.parentActivityId, id);
      assert.equal(current.relation, 'retry'); assert.equal(f.stats.installs, 1);
      assert.equal(f.history.listStored().length, 2);
    } finally { await f.close(); }
  }
});

test('仍在等待选择时直接继续复用原活动，已取消的确认再次排队再取消保留两条结局', async () => {
  for (const cancelled of [false, true]) {
    const f = await packFixture(), gate = deferred(); let running;
    try {
      await f.registry.enqueue(f.pack);
      const v = f.pack.view, first = v.startedAtMs;
      if (!cancelled) {
        await f.pack.confirmAndResume(f.registry);
        assert.equal(v.startedAtMs, first); assert.equal((await f.page(first)).status, 'success');
        assert.equal(f.history.listStored().length, 1); continue;
      }
      await f.registry.cancel(v.id, false);
      f.registry.maxConcurrent = 1;
      running = f.registry.enqueue(f.task('blocker', async () => gate.promise));
      const queued = f.pack.confirmAndResume(f.registry).catch(error => error);
      assert.equal(v.state, 'waiting'); assert.equal(v.startedAtMs, first); assert.equal(v.parentActivityId, first);
      let notified, purged, retained;
      await f.registry.cancel(v.id, false, adapter => {
        notified = adapter.view.startedAtMs;
        purged = f.registry.purgeFinished();
        retained = f.registry.getAdapter(v.id);
      });
      assert.equal(purged, 0); assert.equal(retained, f.pack);
      assert.equal(notified, v.startedAtMs); assert.match((await queued).message, /已取消/);
      assert(v.startedAtMs > first); assert.equal(f.manifest(v.startedAtMs).parentActivityId, first);
      for (const id of [first, v.startedAtMs]) assert.equal((await f.page(id)).status, 'aborted');
      assert.equal(f.stats.installs, 0);
    } finally { gate.resolve(); if (running) await running; await f.close(); }
  }
});

test('取消暂停任务期间合并重复请求，阻止重入确认、清理与同号替换，历史写失败只重试原结局', async () => {
  const f = await packFixture(), entered = deferred(), stop = deferred(); let cancel;
  try {
    await f.registry.enqueue(f.pack);
    const v = f.pack.view, id = v.startedAtMs;
    f.installer.settleNativeOwners = async () => { entered.resolve(); await stop.promise; };
    f.pref.fail = true;
    cancel = f.registry.cancel(v.id, false); await entered.promise;
    const repeat = f.registry.cancel(v.id, false);
    await assert.rejects(async () => f.pack.confirmAndResume(f.registry), /取消|停止/);
    await assert.rejects(f.registry.enqueue(f.task(v.id)), /结束/);
    assert.throws(() => f.registry.acquireReplacementLease(), /尚未结束/);
    assert.equal(f.stats.confirms, 0); assert.equal(f.stats.cancels, 1);
    assert.equal(f.manifest(id).state, f.ledger.LedgerState.RUNNING);
    // 适配器同步公布 ABORTED 时，注册表仍须保护原尝试，直到账本收尾已接管。
    let checked = false;
    const notify = f.registry.notifyChange.bind(f.registry);
    f.registry.notifyChange = () => {
      if (v.state === 'aborted' && !checked) {
        checked = true; assert.equal(f.registry.purgeFinished(), 0); f.registry.remove(v.id);
        assert.equal(f.registry.getAdapter(v.id), f.pack);
      }
      notify();
    };
    stop.resolve(); await Promise.all([cancel, repeat]); assert(checked);
    assert.equal(f.owner.pending_.size, 1); assert.equal(f.owner.attempts_.size, 0);
    await f.pack.confirmAndResume(f.registry); assert(v.startedAtMs > id);
    f.pref.fail = false; await f.owner.flushPending();
    assert.equal((await f.page(id)).status, 'aborted'); assert.equal((await f.page(v.startedAtMs)).status, 'success');
    assert.equal(f.stats.installs, 1); assert.equal(f.stats.cancels, 1);
    assert.equal(f.owner.pending_.size, 0); assert.equal(f.registry.purgeFinished(), 1);
  } finally { stop.resolve(); if (cancel) await cancel; await f.close(); }
});

test('具名操作取消后不得重放旧确认票，新确认回报新的活动号，重复请求不重装', async () => {
  const f = await packFixture();
  try {
    const { TaskPanelSkill } = f.runtime.load('entry/src/main/ets/launcherskill/TaskPanelSkill.ets');
    const { TaskControlOperations } = f.runtime.load('entry/src/main/ets/launcherskill/TaskControlOperations.ets');
    const panel = new TaskPanelSkill(f.registry, { active: () => true, confirm: async () => true });
    const offer = async () => {
      const ref = (await panel.run('listDownloadQueue', {})).tasks[0].ref;
      const choice = await panel.run('getModpackChoices', { ref });
      return { ref, choiceRef: choice.choiceRef };
    };
    await f.registry.enqueue(f.pack);
    const old = f.pack.view.startedAtMs, previous = await offer();
    await f.registry.cancel(f.pack.view.id, false);
    const stale = await panel.run('confirmModpackChoices', previous);
    if (stale.state === 'accepted') {
      // 旧实现会错误地执行安装，先等它完成，避免测试失败后仍有历史写入。
      const limit = Date.now() + 5000;
      while (TaskControlOperations.read(stale.operationRef, f.registry).outcome === 'pending' && Date.now() < limit) await turn();
    }
    assert.equal(stale.state, 'failed'); assert.equal(stale.reason, 'choiceChanged');
    assert.equal(f.stats.confirms, 0);
    const request = await offer(), reply = await panel.run('confirmModpackChoices', request);
    let result;
    const deadline = Date.now() + 5000;
    do {
      await turn(); result = TaskControlOperations.read(reply.operationRef, f.registry);
    } while (result.outcome === 'pending' && Date.now() < deadline);
    assert.equal(result.state, 'ready'); assert.equal(result.phase, 'done'); assert.equal(result.originalActivityId, old);
    assert(result.activityId > old); assert.equal(result.activityId, f.pack.view.startedAtMs);
    assert.equal((await panel.run('confirmModpackChoices', request)).activityId, result.activityId);
    assert.equal(f.stats.installs, 1); assert.equal((await f.page(old)).status, 'aborted');
  } finally { await f.close(); }
});

test('归档解析失败后重选客户端，第二轮可选文件只暂停新尝试，迟到取消不回写成功', async () => {
  const f = await packFixture();
  try {
    const {session, installer, pack, registry} = f;
    session.versionName = ''; session.packageOrigins = [{}, {}];
    installer.prepare = async () => { throw Error('包内客户端不可用'); };
    await assert.rejects(registry.enqueue(pack), /不可用/);
    const failed = pack.view.startedAtMs;
    installer.restartPackageSelection = () => { session.packageReady = false; session.selectedPackageId = 'good'; };
    installer.selectPackage = () => { session.packageReady = true; };
    installer.prepare = async () => session;
    pack.chooseOtherPackage(); await pack.confirmAndResume(registry);
    const second = pack.view.startedAtMs;
    assert(second > failed); assert.equal(pack.view.state, 'paused');
    assert.equal((await f.page(failed)).status, 'failed'); assert.equal((await f.page(second)).status, 'running');
    await pack.confirmAndResume(registry);
    assert.equal(pack.view.startedAtMs, second); assert.equal((await f.page(second)).parentActivityId, failed);
    await registry.cancel(pack.view.id, true);
    assert.equal(pack.view.state, 'done'); assert.equal((await f.page(second)).status, 'success');
    assert.equal(f.stats.clears, 0); assert.equal(f.stats.installs, 1);
  } finally { await f.close(); }
});

test('等待原生停止失败可以重新取消，停止后清理失败则保留真实取消及清理告警', async () => {
  const f = await packFixture();
  try {
    await f.registry.enqueue(f.pack);
    const v = f.pack.view, id = v.startedAtMs;
    f.installer.settleNativeOwners = async () => { throw Error('仍在写入'); };
    await assert.rejects(f.registry.cancel(v.id, true), /仍在写入/);
    assert.equal(v.canCancel, true); assert.equal(f.registry.isCancelling(v.id), false);
    assert.equal(v.state, 'paused'); assert.equal((await f.page(id)).status, 'running');
    f.installer.settleNativeOwners = async () => {};
    f.installer.discard = async () => { throw Error('目录被占用'); };
    await assert.rejects(f.registry.cancel(v.id, true), /目录被占用/);
    assert.equal(v.state, 'aborted'); assert.equal((await f.page(id)).status, 'aborted');
    assert.equal(v.requiresConfirmation, false); assert.equal(v.canResume, false);
    assert.match((await f.page(id)).errorMessage, /清理/);
    assert.equal(f.owner.attempts_.size, 0);
  } finally { await f.close(); }
});

test('版本安装跨暂停等待真实结局，释放执行槽后能继续，取消后不继承后续重试', async () => {
  for (const cancel of [false, true]) {
    const f = await fixture();
    try {
      const task = f.task('version');
      const v = task.view;
      v.category = f.model.TaskCategory.MC_VERSION;
      const paused = deferred();
      task.start = async () => { v.state = 'paused'; v.canResume = true; paused.resolve(); };
      task.resume = async () => { v.state = 'done'; };
      let done = false;
      const completed = f.registry.enqueueVersionInstall(task).then(() => { done = true; return 'success'; },
        error => { done = true; return error.message; });
      await paused.promise; await turn();
      const id = v.startedAtMs;
      assert.equal(f.registry.runningIds_.length, 0);
      assert.equal(done, false); assert.equal(f.manifest(id).state, f.ledger.LedgerState.RUNNING);
      if (cancel) {
        await f.registry.cancel(v.id);
        assert.match(await completed, /取消/);
        v.canResume = true; await f.registry.resume(v.id);
        assert(v.startedAtMs > id); assert.equal((await f.history.readSnapshotAsync(() => false)).records.length, 2);
        assert.equal(f.manifest(id).state, f.ledger.LedgerState.ABORTED);
      } else {
        await f.registry.resume(v.id);
        assert.equal(await completed, 'success'); assert.equal(v.startedAtMs, id);
      }
      assert.equal(f.manifest(v.startedAtMs).state, f.ledger.LedgerState.SUCCESS);
      assert.equal(f.owner.attempts_.size, 0); assert.equal(f.registry.listeners_.length, 0);
    } finally { await f.close(); }
  }
});

test('无页面listener时也在producer前开账，同一ID进入Native输入、历史和固定终态', async () => {
  const f = await fixture();
  try {
    let nativeId = 0;
    const task = f.task('mod-install', async view => {
      nativeId = view.startedAtMs;
      assert.equal(f.manifest(nativeId).state, f.ledger.LedgerState.RUNNING);
    });
    await f.registry.enqueue(task);
    assert.equal(nativeId, task.view.startedAtMs);
    assert.equal(f.manifest(nativeId).state, f.ledger.LedgerState.SUCCESS);
    assert.equal(f.history.listStored()[0].startedAt, nativeId);
    const receipt = JSON.parse(fs.readFileSync(f.ledger.ledgerDirOf(f.root, nativeId) + '/task-terminal.json'));
    assert.equal(receipt.schema, 2); assert.equal(receipt.producerPid, f.manifest(nativeId).ownerPid);
    assert.equal(receipt.outcome.source, 'task.owner'); assert.equal(receipt.runNonce, 'task-owner-fixture');
    assert.equal(f.owner.attempts_.size, 0); assert.equal(f.owner.pending_.size, 0);
  } finally { await f.close(); }
});

test('通用长业务保留返回值及异常，轻摘要使用真实开始时刻且不创建证据目录', async () => {
  const f = await fixture();
  try {
    const value = await f.owner.run({ category: 'jdk', title: '本地导入' }, async activity => {
      assert.equal(f.manifest(activity.id).state, f.ledger.LedgerState.RUNNING);
      return { ok: false, message: 'invalid archive' };
    }, result => ({ state: result.ok ? f.ledger.LedgerState.SUCCESS : f.ledger.LedgerState.FAILED, summary: result.message }));
    assert.equal(value.ok, false); assert.equal(f.history.listStored()[0].status, 'failed');
    await assert.rejects(f.owner.run({ category: 'diagnostic', title: '诊断' }, async () => { throw new Error('probe IO'); },
      () => ({ state: f.ledger.LedgerState.SUCCESS, summary: 'done' })), /probe IO/);
    assert.equal(f.history.listStored()[0].errorMessage, 'probe IO');
    const startedAt = Date.now() - 1234;
    await f.owner.recordSummary('account', '登录', 'aborted', '用户取消', startedAt);
    const summary = f.history.listStored()[0];
    assert.equal(summary.startedAt, startedAt); assert(summary.durationMs >= 1234);
    assert.equal(fs.existsSync(f.ledger.ledgerDirOf(f.root, startedAt)), false);
  } finally { await f.close(); }
});

test('首次业务终态同时冻结record/outcome统计和同活动导出任务id，历史失败原件仍可恢复', async () => {
  const f = await fixture();
  try {
    const activity = await f.owner.begin({ category: 'game_export', title: '导出统计' });
    const exportId = activity.id + '-fixture-export'; activity.setExportTaskId(exportId);
    assert.throws(() => activity.setExportTaskId('123-other'), /身份/);
    f.pref.fail = true;
    assert.equal(await f.owner.finishSafely(activity, f.ledger.LedgerState.SUCCESS, 'saved', 321, 7), false);
    const receipt = JSON.parse(fs.readFileSync(f.ledger.ledgerDirOf(f.root, activity.id) + '/task-terminal.json'));
    assert.deepEqual(receipt.outcome.taskFacts, { totalBytes: 321, fileCount: 7, exportTaskId: exportId });
    assert.equal(receipt.record.totalBytes, 321); assert.equal(receipt.record.fileCount, 7); assert.equal(receipt.record.exportTaskId, exportId);
    f.pref.fail = false; await f.owner.flushPending(true);
    assert.equal(f.history.listStored()[0].exportTaskId, exportId);
  } finally { await f.close(); }
});

test('scope false或reject均禁止producer，并为已创建的RUNNING基线固定FAILED义务', async () => {
  for (const mode of ['false', 'reject']) {
    const f = await fixture();
    try {
      f.scope.beginMode = mode;
      let invoked = false;
      const task = f.task('scope-' + mode, async () => { invoked = true; });
      await assert.rejects(f.registry.enqueue(task), /账本|scope rejected/);
      assert.equal(invoked, false); assert.equal(task.view.state, f.model.UnifiedTaskState.ERROR);
      assert.equal(f.manifest(task.view.startedAtMs).state, f.ledger.LedgerState.FAILED);
      assert.equal(f.history.listStored()[0].status, 'failed');
      assert.equal(f.owner.pending_.size, 0);
    } finally { await f.close(); }
  }
});

test('历史已提交而canonical关闭失败时只补关闭，不重复追加LRU或改结束时刻', async () => {
  const f = await fixture();
  try {
    f.scope.closeFails = true;
    const task = f.task('close-retry'); await f.registry.enqueue(task);
    assert.equal(f.history.listStored().length, 1); assert.equal(f.owner.pending_.size, 1);
    const endedAt = f.history.listStored()[0].endedAt;
    f.scope.closeFails = false; await f.owner.flushPending();
    assert.equal(f.history.listStored().length, 1); assert.equal(f.owner.pending_.size, 0);
    assert.equal(f.manifest(task.view.startedAtMs).state, f.ledger.LedgerState.SUCCESS);
    assert.equal(f.manifest(task.view.startedAtMs).endedAt, endedAt);
  } finally { await f.close(); }
});

test('安装终态的活动和历史保存已验证的总量，不能取最后一个在途分支的空计数', async () => {
  const f=await fixture();
  try {
    const task=f.task('mc:completed-counts',async view=>{
      view.phaseWeighted=true;view.verifiedBytes=590430866;view.verifiedFiles=5452;
      view.bytesDone=0;view.filesDone=0;
    });
    task.view.category=f.model.TaskCategory.MC_VERSION;
    await f.registry.enqueue(task);
    const record=f.history.listStored()[0], manifest=f.manifest(task.view.startedAtMs);
    assert.equal(record.totalBytes,590430866);assert.equal(record.fileCount,5452);
    assert.equal(manifest.taskFacts.totalBytes,590430866);assert.equal(manifest.taskFacts.fileCount,5452);
  }finally{await f.close();}
});

test('卡片重试独立分配attempt并关联失败前次，普通资源和更新入口无需页面记历史', async () => {
  const f = await fixture();
  try {
    const task = f.task('resource-update', async (view, attempt) => {
      if (attempt === 1) { view.state = f.model.UnifiedTaskState.ERROR; view.canRetry = true; throw new Error('business failed'); }
    });
    task.view.activityCategory = 'resource_manage'; task.view.activityMcDir = '/fixed-instance';
    await assert.rejects(f.registry.enqueue(task), /business failed/);
    const first = task.view.startedAtMs;
    await f.registry.retry(task.view.id);
    const second = task.view.startedAtMs;
    assert(second > first); assert.equal(f.manifest(first).state, f.ledger.LedgerState.FAILED);
    assert.equal(f.manifest(second).state, f.ledger.LedgerState.SUCCESS);
    assert.equal(f.manifest(second).parentActivityId, first); assert.equal(f.manifest(second).relation, 'retry');
    assert.equal(f.manifest(second).mcDir, '/fixed-instance');
    assert.equal(f.history.listStored().length, 2);
  } finally { await f.close(); }
});

test('排队取消建立ABORTED账本但不调用producer，清理后再提交终态', async () => {
  const f = await fixture();
  const gate = deferred();
  try {
    f.registry.maxConcurrent = 1;
    const blocker = f.task('blocker', async () => gate.promise);
    const running = f.registry.enqueue(blocker);
    let invoked = false;
    const queued = f.task('queued-jdk', async () => { invoked = true; }); queued.view.category = f.model.TaskCategory.JDK;
    const queuedResult = f.registry.enqueue(queued).catch(error => error);
    await f.registry.cancel(queued.view.id);
    assert.match((await queuedResult).message, /已取消/);
    assert.equal(invoked, false); assert(queued.view.startedAtMs > 0);
    assert.equal(f.manifest(queued.view.startedAtMs).state, f.ledger.LedgerState.ABORTED);
    assert.equal(f.history.listStored()[0].status, 'aborted');
    gate.resolve(); await running;
  } finally { gate.resolve(); await f.close(); }
});

test('失败任务的重试在队列中取消也分配新身份，不覆写原FAILED或丢retry关系', async () => {
  const f = await fixture(); const gate = deferred(); let running;
  try {
    const task = f.task('retry-cancel', async view => { view.state = f.model.UnifiedTaskState.ERROR; view.canRetry = true; throw new Error('first failure'); });
    await assert.rejects(f.registry.enqueue(task), /first failure/); const original = task.view.startedAtMs;
    f.registry.maxConcurrent = 1; running = f.registry.enqueue(f.task('blocker', async () => gate.promise));
    const retry = f.registry.retry(task.view.id);
    await f.registry.cancel(task.view.id); await retry;
    const cancelled = task.view.startedAtMs;
    assert(cancelled > original); assert.equal(f.manifest(original).state, f.ledger.LedgerState.FAILED);
    assert.equal(f.manifest(cancelled).state, f.ledger.LedgerState.ABORTED);
    assert.equal(f.manifest(cancelled).parentActivityId, original); assert.equal(f.manifest(cancelled).relation, 'retry');
    gate.resolve(); await running;
  } finally { gate.resolve(); if (running) await running; await f.close(); }
});

test('开账期间取消不会被适配器start复位；耐久历史故障只补IO，不改业务SUCCESS', async () => {
  const f = await fixture();
  try {
    const opening = deferred(), began = deferred();
    const realBegin = f.owner.beginTask.bind(f.owner);
    f.owner.beginTask = async view => { await realBegin(view); began.resolve(); await opening.promise; };
    let invoked = false;
    const cancelled = f.task('opening-cancel', async () => { invoked = true; });
    const result = f.registry.enqueue(cancelled).catch(error => error);
    await began.promise; await f.registry.cancel(cancelled.view.id); opening.resolve();
    assert.match((await result).message, /已取消/); assert.equal(invoked, false);
    assert.equal(f.manifest(cancelled.view.startedAtMs).state, f.ledger.LedgerState.ABORTED);
    f.owner.beginTask = realBegin;
    f.pref.fail = true;
    const success = f.task('fixed-success'); await f.registry.enqueue(success);
    assert.equal(success.view.state, f.model.UnifiedTaskState.DONE); assert.equal(f.owner.pending_.size, 1);
    const receiptPath = f.ledger.ledgerDirOf(f.root, success.view.startedAtMs) + '/task-terminal.json';
    const before = JSON.parse(fs.readFileSync(receiptPath));
    assert.equal(before.outcome.state, f.ledger.LedgerState.SUCCESS);
    f.pref.fail = false; await f.owner.flushPending();
    assert.equal(f.owner.pending_.size, 0); assert.equal(f.manifest(success.view.startedAtMs).state, f.ledger.LedgerState.SUCCESS);
    assert.equal(f.manifest(success.view.startedAtMs).endedAt, before.outcome.endedAt);
    assert.equal(f.history.listStored().find(row => row.startedAt === success.view.startedAtMs).status, 'success');
    await turn();
  } finally { await f.close(); }
});
