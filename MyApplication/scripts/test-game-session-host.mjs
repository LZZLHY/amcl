/**
 * 完整执行生产GameSessionHost，系统时钟、NAPI、Window和来源端口均显式注入。
 * 不复制宿主状态机；检查原租约、迟到窗口、无前端维护及退出、故障后继续和重复停止。
 * 这些是事件线程/平台边界的宿主证明，不代替真实Surface、JVM或设备最终ABI轨迹。
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { environment } from './lib/ets-runtime-fixture.mjs';
import { makePureEtsLoader } from './lib/load-pure-ets.mjs';
import compiler from './lib/ets-compiler.mjs';

const plan = makePureEtsLoader()('launch/src/main/ets/ResolvedInputPlan.ets');
const wire = 'v=v1;abi=LWJGL2;slot=LWJGL2;window=GLFW;binding=liblwjgl_v2.so;policy=l2-pull';
const noop = () => {};
const flush = async () => { for (let index = 0; index < 15; index++) await Promise.resolve(); };
function deferred() { let resolve, reject; const promise = new Promise((yes, no) => { resolve = yes; reject = no; }); return { promise, resolve, reject }; }

/** 只替换宿主依赖的系统/子系统边缘；所有生命周期决策由实际Host类执行。 */
function fixture({ isolated = false, realSources = false, hostSource = undefined, sharedLook = undefined,
  timerFaults = false, touchApi = undefined, keepScreenOn = true, initialKeepScreenOn = false,
  deviceType = 'phone', api = 26 } = {}) {

  const calls = [];
  const state = { running: true, grab: false, now: 0, throwOn: new Set(), deferredEnter: undefined, deferredRestore: undefined,
    keepScreenOn, deferredKeepScreenOn: undefined };
  const record = (name, ...values) => { calls.push([name, ...values]); if (state.throwOn.has(name)) throw new Error('fault:' + name); };
  const windows = [];
  class Window {
    constructor() { this.id = windows.length + 1; windows.push(this); }
    inputWindow() { return mainWindow; }
    enter() { record('window-enter', this.id); const pending = state.deferredEnter; state.deferredEnter = undefined;
      return pending ? pending.promise : Promise.resolve(this.snapshot()); }
    snapshot() { return { windowId: this.id, contextGeneration: this.id, width: 1200, height: 800 }; }
    restore() { record('window-restore', this.id); const pending = state.deferredRestore; state.deferredRestore = undefined;
      return pending ? pending.promise : Promise.resolve(); }
  }
  class Runtime {
    constructor(_pad, _clock, _reset, _beforeSample, suspended, foreground) { this.suspended = suspended; this.foreground = foreground; this.live = true; }
    start(store) { if (this.store === store) return; this.store = store; record('runtime-start'); }
    stop() { this.store = undefined; record('runtime-stop'); }
    setState(active, grabbed) { this.active = active; this.grabbed = grabbed; record('runtime-state', active, grabbed); }
    resumeAfterLifecycle() { this.live = true; record('runtime-resume'); }
    isLifecycleActive() { return this.live; }
    reconcile() { record('runtime-reconcile'); }
  }
  class Configuration {
    prepareStatus(store, activity) { record('configuration-report-prepare', store, activity); }
    bindSession(activity) { record('configuration-bind', activity); return this.store !== undefined; }
    start(store) { if (this.store === store) return; this.store = store; record('configuration-start'); }
    stop() { this.store = undefined; record('configuration-stop'); }
    reconcile() { record('configuration-reconcile'); }
  }
  /** 文本子系统边界仅返回受控回执；Host读取/异步步骤更新仍执行真实生产逻辑。 */
  class TextRuntime {
    listeners = new Set();
    start() { record('text-start'); }
    maintain() { record('text-reconcile'); }
    bindFieldDemandReader(read) { this.readFieldDemand=read; }
    bindPhysicalDemandReader(read) { this.readPhysicalDemand=read; }
    setPhysicalDemandIdentity(identity) { this.physicalDemandIdentity=identity; record('text-demand',identity); }
    stop() { record('text-stop'); return this.snapshot(); }
    snapshot() { return { stopOutcome: state.textStopOutcome ?? 'Completed', failure: '',
      callbackFenced: true, localLeaseClosed: true, platformDetachResolved: true }; }
    addStopOutcomeListener(callback) { this.listeners.add(callback); }
    removeStopOutcomeListener(callback) { this.listeners.delete(callback); }
    emitOutcome(snapshot) { for (const listener of this.listeners) listener(snapshot); }
  }
  class Gamepad {
    constructor(_config, emitter) { this.mapped = true; this.emitter = emitter; }
    setMappedOutputEnabled(value) { if (!value && state.rejectMappedRetirement) return;
      this.mapped = value; record('mapped-choice', value); }
    isMappedOutputEnabled() { return this.mapped; }
    // 该子系统边缘只确认维护调用与原对象转交；原连接持有/退休算法由realSources分支的真实Manager验证。
    reconcileConnectionCleanup() { record('mapped-connection-reconcile'); return true; }
    releaseConnection(connection) { record('mapped-connection-retire', connection); return this.emitter.releaseConnectionControls(connection); }
  }
  const ends = new Set();
  let registry = { register: end => { ends.add(end); record('source-register'); }, unregister: end => { ends.delete(end); record('source-unregister'); },
    releaseAllEnds: reason => record('source-release', reason), releaseEndsOfSource: (source, reason) => record('source-grab-release', source, reason) };
  const pointer = { sync: (...values) => record('pointer-sync', ...values), tick: () => record('pointer-tick'), restore: () => record('pointer-restore') };
  const native = { configureInputProduct: () => { record('product-configure'); return state.sourceOwnerUnavailable ? 5 : 0; },
    sendSourceKeyEvent: () => true, sendSourceMouseEvent: () => true, sendSourceScrollEvent: () => true, sendSourceCursorSample: () => true,
    setCursorLocked: (...values) => record('cursor-lock', ...values), desktopGamepadFocus: (focus, routed) => record('pad-focus', focus, routed),
    noteCursorLockFocusLost: () => record('window-focus-lost'),
    desktopSetGamepadNativeMode: enabled => { record('pad-capture',enabled); return !enabled || state.nativeGamepadCaptureReady === true; },
    onGrabChange: callback => { record(callback ? 'grab-subscribe' : 'grab-unsubscribe'); state.grabCallback = callback; },
    peekSdlTextInputDemand: () => { record('sdl-text-read'); return state.sdlTextIdentity??''; },
    onSdlTextInputDemandChange: callback => {
      record(callback ? 'sdl-text-subscribe' : 'sdl-text-unsubscribe'); state.sdlTextCallback=callback; return true;
    },
    cancelAllInput: () => record('native-cancel'), uninstallWindowInputFilters: id => record('filter-retire', id),
    isGrabbed: () => { record('grab-read'); return state.grab; }, cursorLockWatchdogTick: () => false,
    mcMaintainResolution: (...args) => { record('drawable-maintain', ...args); return true; },
    inputInvariantTick: () => record('invariant'), mcIsRunning: () => state.running, mcForceExit: () => record('force-exit'),
    mcLauncherRestartPending: () => state.phoneExitPending === true,
    mcPrepareLauncherRestart: async () => {
      record('prepare-restart');
      if (state.restartPreparation !== undefined) await state.restartPreparation.promise;
      return state.handoffExpired !== true;
    },
    mcDeclineLauncherRestart: () => record('decline-restart'),
    gameGuiStartSession: activity => { record('gui-start', activity); return 17; },
    gameGuiStopSession: scope => { record('gui-stop', scope); return true; },
    setOhosFrameRateForeground: (...values) => record('ability-foreground', ...values) };
  if (sharedLook !== undefined) native.sharedLookExecutionSupported = () => { record('look-cold-contract'); return sharedLook; };
  class Logger { constructor(activityId) { this.activityId = activityId; } info(_tag, text) { record('log', text); } }
  const windowEvents = { WINDOW_SHOWN: 1, WINDOW_ACTIVE: 2, WINDOW_INACTIVE: 3, WINDOW_HIDDEN: 4 };
  const mainWindow = {
    showing: true,
    focused: true,
    isFocused() { record('window-focus-read'); return this.focused; },
    getUIContext() { return {enableEventPassthrough: (enabled, type) => record('mouse-direct',enabled,type)}; },
    keepScreenOn: initialKeepScreenOn,
    listeners: new Set(),
    getWindowProperties() { return { isKeepScreenOn: this.keepScreenOn }; },
    isWindowShowing() { return this.showing; },
    on(event, listener) { assert.equal(event, 'windowEvent'); this.listeners.add(listener); },
    off(event, listener) { assert.equal(event, 'windowEvent'); this.listeners.delete(listener); },
    emit(event) {
      if (event === windowEvents.WINDOW_INACTIVE) this.focused = false;
      if (event === windowEvents.WINDOW_ACTIVE) this.focused = true;
      if (event === windowEvents.WINDOW_SHOWN) this.showing = true;
      if (event === windowEvents.WINDOW_HIDDEN) this.showing = false;
      for (const listener of this.listeners) listener(event);
    },
    async setWindowKeepScreenOn(value) {
      record('window-keep-screen-on', value);
      const pending = state.deferredKeepScreenOn;
      state.deferredKeepScreenOn = undefined;
      if (pending !== undefined) await pending.promise;
      this.keepScreenOn = value;
    },
  };
  const context = { windowStage: { getMainWindowSync: () => mainWindow },
    restartApp: async want => { record('ui-restart', want); },
    getApplicationContext: () => ({ restartApp: want => record('app-restart', want) }),
    startAbility: async want => { record('return-ability', want.parameters.gameExitActivityId);
    if (state.handoffCallback !== undefined) state.handoffCallback();
    if (state.handoff !== undefined) await state.handoff.promise; } };
  const gamecontrol = { GamepadManager: Gamepad, GameInputRuntime: Runtime, InputConfigurationRuntime: Configuration,
    AmclInputSource: { Gamepad: 2 }, GLFW_PRESS: 1, getInputSourceRegistry: () => registry,
    getInputDeviceMonitor: () => deviceMonitor, getPointerVisibility: () => pointer };
  let deviceMonitor;
  let deviceConnections;
  const hostPath = 'entry/src/main/ets/runtime/GameSessionHost.ets';
  // 修复前原文只用于撤回负控；当前源码仍是默认的被测生产实现，证据文件留在外部run目录。
  const sourceOverrides = hostSource !== undefined && hostSource !== fs.readFileSync(new URL('../' + hostPath, import.meta.url), 'utf8')
    ? { [hostPath]: () => hostSource } : undefined;
  // 仅故障组替换系统timer边缘；回调仍为真实Host闭包，timer登记格式与原fixture一致。
  let timerSerial=10000;
  const timerEdges=timerFaults?{
    setTimeout(fn,delay=0){if(state.failTimerSchedule)throw Error('controlled schedule failure');
      const id=++timerSerial;env.timer.set(id,{fn,delay});return id;},
    clearTimeout(id){if(state.failTimerClear)throw Error('controlled clear failure');env.timer.delete(id);},
  }:{};
  const env = environment({ commons: { ActivityLogger: Logger, LOG_DOMAIN_LAUNCH: 1,
    // 记录真实Host的故障出口及原错误，仅作为诊断oracle，不改变异常和清理政策。
    AppLogger: { warn: (_tag,text,error) => record('fault',text,error?.message ?? String(error)),
      error: noop, info: (tag) => { if (tag === 'GameSession') record('restart-log'); },
      debug: noop, flush: () => record('log-flush') } }, sourceOverrides,
    globals: { ...timerEdges, RawInputEventType:{MOUSE:1,TOUCH:0}, AppStorage: { get: key => key === 'desktopGameProcess' ? isolated : undefined } },
    imports: {
      // 会话现在跨页面持有图形票据模块。仅替代本组未调用的系统摘要能力。
      '@kit.CryptoArchitectureKit': { cryptoFramework: {} },
      '@kit.AbilityKit': {},
      '@kit.BasicServicesKit': { systemDateTime: { TimeType: { ACTIVE: 1 }, getUptime: () => { if(state.clockThrows)throw Error('controlled clock failure'); return state.now; } } },
      '@ohos.deviceInfo': { default: { deviceType, sdkApiVersion: api } },
      '@kit.ArkUI': { window: { WindowEventType: windowEvents } },
      'feature_system': { PreferenceManager: class { get gameKeepScreenOn() { return state.keepScreenOn; }
        get desktopNativeGamepad() { record('pad-setting-read'); return state.nativeGamepadRequested === true; } } },

      'gamecontrol': gamecontrol,
      'launch': { ...plan, saveGraphicsRuntimeFailure: async (...args) => {
        record('graphics-save', ...args);
        return state.persistGraphics ? state.persistGraphics(...args) : true;
      } }, 'libentry.so': { default: native },
      'entry/ProductInputProfile': { ProductInputProfile: { freeze: () => record('product-freeze'),
        canChooseNativeGamepad: () => deviceType === '2in1' || api >= 21,
        current: () => ({ productKind: 0, runtimeApi: api, supportsCursorLock: true }), selection: () => ({ desktopWindow: isolated }) } },
      'entry/ProductGameWindowCoordinator': { ProductGameWindowCoordinator: Window },
      // 只替换Native发回token/释放回执的边缘，Client journal和原lease准入使用完整生产类；不声称consumer Ready。
      '../components/EntrySourceControlClient': { createEntrySourceControlClient: () => {
        const { SourceControlClient } = env.load('gamecontrol/src/main/ets/SourceControlClient.ets');
        let nextToken = 1;
        return new SourceControlClient(2, {
          acquire: (source, device, control, codes) => { record('control-acquire', source, device, control, [...codes]); return String(nextToken++); },
          // 只控制Native单次回执，不在夹具里复制持有/退休FSM；false由真实Client保原墓碑。
          release: token => { record('control-release', token); return state.rejectControlRelease !== true; },
        }, deviceConnections.reader);
      } },
      '../components/EntryInputSessionCoordinator': { reconcileEntryInputSession: () => record('reset-reconcile') },
      './EntryTextInputRuntime': { EntryTextInputRuntime: TextRuntime },
      '../components/EntryTouchInputMaintenance': {
        startEntryTouchInputMaintenance: () => { record('touch-start'); return {}; },
        reconcileEntryTouchInputMaintenance: () => { record('touch-reconcile'); return true; },
        stopEntryTouchInputMaintenance: () => {
          record('touch-stop');
          // 明确受控边缘返回原stop receipt；生产Host决定Pending/截止，不拿void当完成。
          return {complete:()=>state.touchPending!==true,waiting:()=>state.touchPending===true,
            reconcile:()=>{record('touch-stop-retry');return state.touchPending!==true;}};
        },
        reconcileEntryTouchInputMaintenanceCleanup: () => { record('touch-cleanup-maintain'); return true; },
      },
      ...(touchApi ? { '../components/EntryTouchInputMaintenance': touchApi } : {}),
    } });
  // Monitor只提供受控的实时add/remove发布边缘；连接身份、known0/compat0和sameid退休由真实Registry拥有。
  const { InputDeviceConnectionRegistry } = env.load('gamecontrol/src/main/ets/InputDeviceConnectionLease.ets');
  deviceConnections = new InputDeviceConnectionRegistry();
  const connectionListeners = new Set();
  const publishConnection = event => { for (const listener of [...connectionListeners]) listener(event); return event; };
  deviceMonitor = { hasMouse: () => true, connectionReader: () => deviceConnections.reader,
    addConnectionListener: listener => { connectionListeners.add(listener); record('device-subscribe'); },
    removeConnectionListener: listener => { connectionListeners.delete(listener); record('device-unsubscribe'); },
    add: rawId => publishConnection(deviceConnections.observeAdd(rawId)),
    remove: rawId => publishConnection(deviceConnections.retireCurrent(rawId)) };
  // 前后台用真实来源运行体和注册表组合；只把Native/时钟/配置仓库边缘留在fixture。
  if (realSources) {
    Object.assign(gamecontrol, env.load('gamecontrol/src/main/ets/GameInputRuntime.ets'),
      env.load('gamecontrol/src/main/ets/InputSourceRegistry.ets'));
    registry = gamecontrol.getInputSourceRegistry();
  }
  const module = env.load('entry/src/main/ets/runtime/GameSessionHost.ets');
  const host = module.getGameSessionHost();
  assert.equal(module.getGameSessionHost(), host, '同进程只保存一个会话宿主');
  const run = delay => { const items = [...env.timer].filter(([, timer]) => timer.delay === delay);
    for (const [id, timer] of items) { env.timer.delete(id); timer.fn(); } };
  const count = name => calls.filter(call => call[0] === name).length;
  const attach = (activity = 100, frontend = { onState: noop, onMaintenance: noop, onLog: noop }) => host.attach(context, activity, frontend);
  const store = realSources ? { addInputConfigurationListener: callback => callback(env.load('gamecontrol/src/main/ets/ControlLayout.ets').getDefaultLayout(), 1),
    removeInputConfigurationListener: noop, reconcileInputConfiguration: noop } : {};
  const prepare = () => { host.configureProduct(); host.prepare(store); host.bindPlan(wire); };
  return { host, env, calls, state, windows, context, count, run, attach, prepare, module, ends, registry, native, store,
    deviceConnections, deviceMonitor, connectionListeners, publishConnection, mainWindow, windowEvents };
}

// 同一组生产 Host、图形所有者和维护时钟。只替换外部进程、持久化与驱动观察边缘。
// 跨页保持本局最早呈现事实。即便最早闭锁回执先落盘，在途成功、退出和未知仍能否决新启动。
for (const condition of ['presented','inflight','unknown','stopping','wrong-pid','wrong-profile','retry','peer','shared','aux']) {
  const f=fixture({isolated:condition!=='shared'});
  const lease=f.attach(); f.prepare();
  const wait=deferred();let saves=0, exits=0, history=0, reports=0;
  const messages=[];
  const ticket={id:'01234567-89ab-cdef-0123-456789abcdef',parentPid:22,activityId:100,rootActivityId:100,
    attempt:0,createdAt:5000,version:'26.4.1',mcDir:'/mc',gameDir:'/mc/w',jdk:'25',xmx:1536,preferenceStamp:'same'};
  const make=(count, failed)=>({schemaVersion:1,pid:71,apiFamily:'OPENGL',profile:'nativegl',provider:'GLFW',
    presentCount:count,qualifiedPresentCount:0,samplesEnabled:false,failureSequence:failed?1:0,
    failureCode:0,failureStage:failed?(condition==='aux'?'window-create-failed':'initial-window-create-failed'):'',
    failurePresentCount:0,surfaceGeneration:3});
  let failure='',snapshot=JSON.stringify(make(condition==='presented'?417:0,false));
  Object.assign(f.native,{desktopProcessId:()=>71,mcGetGraphicsRuntimeFailure:()=>failure,
    mcGetGraphicsRuntimeState:()=>snapshot});
  f.state.persistGraphics=async(...args)=>{
    assert.equal(args[1],100);assert.equal(args[2],71);assert.equal(args[3],'nativegl');
    assert.equal(args[7],condition==='presented'?417:0);++saves;
    return wait.promise;
  };
  const store=f.env.load('entry/src/main/ets/runtime/GraphicsRecoveryStore.ets').GraphicsRecoveryStore;
  const learn=f.env.load('entry/src/main/ets/runtime/GraphicsHistoryStore.ets').GraphicsHistoryStore;
  store.report=(_,fact)=>{assert.equal(fact.activityId,100);assert.equal(fact.id,ticket.id);++reports;};
  learn.outcome=()=>condition==='peer'?{status:'presented',profile:'nativegl',childPid:71,presentCount:310}:undefined;
  learn.report=()=>{++history;};
  f.host.requestExit=async()=>{++exits;};
  await f.host.runLaunch(lease,async()=>{
    f.host.armGraphics(lease,{activityId:100,filesDir:'/unit',profile:'nativegl',automatic:true,next:'mobileglues',
      historyScope:'a'.repeat(64),isolated:condition!=='shared',ticket:{...ticket}});
  });
  f.host.markRunning();f.run(250);await flush();
  f.host.detach(lease);
  const fault=make(0,true);
  if(condition==='wrong-pid')fault.pid=72;
  if(condition==='wrong-profile')fault.profile='mobileglues';
  failure=JSON.stringify(fault);
  f.run(250);f.run(250);await flush();
  const ignored=['wrong-pid','wrong-profile'].includes(condition);
  assert.equal(saves,ignored?0:1,'无前端时仍按原尝试采集一次 '+condition);
  f.attach(100,{onState:noop,onMaintenance:noop,onLog:noop,onGraphicsMessage:message=>messages.push(message)});
  assert.equal(f.host.graphicsMessage().length>0,!ignored,'故障在新页面可读 '+condition);
  if(condition==='inflight')failure=JSON.stringify(make(1,true));
  if(condition==='unknown')failure='{';
  if(condition==='stopping')f.host.stop('explicit-stop');
  wait.resolve(true);await flush();f.run(250);await flush();
  assert.deepEqual([history,reports,exits],condition==='retry'?[1,1,1]:[0,0,0],condition);
  assert.equal(saves,ignored?0:1);
  f.host.stop('graphics-close');await flush();
  assert.equal(f.env.timer.size,0);
}
console.log('PASS production graphics owner: no frontend, late success, unknown, identity, stop, prior history, sole retry and no shared retry');

// 同一真实Host验证主动通知，平台只交换状态/唤醒；失焦、抓取与手机兼容分开覆盖。
{
  const sdlWire='v=v1;abi=SDL3;slot=LWJGL3;window=SDL3;binding=libSDL3.so;policy=sdl-present-1';
  for (const [desktop, planWire] of [[true,sdlWire],[true,wire],[false,sdlWire],[false,wire]]) {
    const f=fixture({isolated:desktop}); const lease=f.attach();
    f.host.configureProduct(); f.host.prepare(f.store); f.host.bindPlan(planWire); f.host.bindPlan(planWire);
    f.host.markRunning(); f.host.setFrontendState(lease,true,9);
    assert.equal(typeof f.host.textInputRuntime.readFieldDemand,planWire===sdlWire?'function':'undefined');
    if (planWire===sdlWire) {
      f.state.sdlTextIdentity='37';
      assert.equal(f.host.textInputRuntime.readFieldDemand(),'37','软键盘读取真实 SDL 需求');
      f.state.sdlTextIdentity='';
    }
    if (planWire===sdlWire) {
      assert.equal(f.count('sdl-text-subscribe'),1,'单会话单注册');
      const wake=f.state.sdlTextCallback;
      assert.equal(f.host.textInputRuntime.physicalDemandIdentity,'');
      f.state.sdlTextIdentity='2'; wake();
      assert.equal(f.host.textInputRuntime.physicalDemandIdentity,'2','无需时钟即可通知打开');
      f.state.sdlTextIdentity='';
      assert.equal(f.host.textInputRuntime.readPhysicalDemand(),'','回调直接读取实际需求');
      wake(); assert.equal(f.host.textInputRuntime.physicalDemandIdentity,'');
      f.state.sdlTextIdentity='2'; wake();
      f.host.setFrontendState(lease,false,9);
      wake(); assert.equal(f.host.textInputRuntime.physicalDemandIdentity,'','SDL请求不能盖掉失焦');
      f.host.setFrontendState(lease,true,9);
      assert.equal(f.host.textInputRuntime.physicalDemandIdentity,'2');
      f.state.grabCallback(true);
      wake(); assert.equal(f.host.textInputRuntime.physicalDemandIdentity,'','SDL请求不能盖掉抓取');
      f.host.stop('text-test'); await flush();
      const reads=f.count('sdl-text-read');
      wake(); assert.equal(f.count('sdl-text-read'),reads,'旧JS通知不得借退场会话读回状态');
      assert.equal(f.count('sdl-text-unsubscribe'),1);
    } else {
      assert.equal(f.count('sdl-text-subscribe'),0);
      assert.equal(f.count('text-demand'),0,'非 SDL 保持原来的物理键盘兼容接线');
      f.host.stop('text-test'); await flush();
    }
  }
}
console.log('PASS actual Host mobile and desktop SDL text-demand subscription, focus/grab fences, and compatible routes');

{
  const f = fixture(); let starts = 0;
  const first = f.attach(); f.prepare();
  f.host.scheduleStart(first, async () => { starts++; });
  const late = [...f.env.timer.values()].find(timer => timer.delay === 500).fn;
  f.host.detach(first); const second = f.attach();
  late(); f.run(500); await flush();
  assert.equal(starts, 0, '已经进入投递队列的旧启动闭包也必须核原租约');
  assert.equal(f.host.accepts(first), false); assert.equal(f.host.accepts(second), true);
  f.host.scheduleStart(second, async () => { starts++; }); f.run(500); await flush(); assert.equal(starts, 1);
  f.host.stop('test-stop'); await flush(); assert.equal(f.env.timer.size, 0);
  assert.throws(() => f.attach(), /retired/, '停止墓碑不得被UI重建解除');
  assert.throws(() => f.host.bindPlan(wire), /retired/);
  console.log('PASS host frontend: stable owner, attach/detach/rebind, queued old startup, stop tombstone');
}

{
  const f = fixture(); const first = f.attach(); f.prepare();
  const original = deferred(); f.state.deferredEnter = original;
  const entering = f.host.enterWindow(first, 71);
  const firstCoordinator = f.windows.at(-1);
  const rejected = assert.rejects(entering, /retired/);
  f.host.detach(first); const second = f.attach();
  const rebound = f.host.enterWindow(second, 72);
  original.resolve(firstCoordinator.snapshot()); await rejected;
  const snapshot = await rebound;
  assert.notEqual(snapshot.windowId, firstCoordinator.id);
  await assert.rejects(f.host.enterWindow(second,71),/belongs to this Stage/);
  await assert.rejects(f.host.enterWindow(second,0),/Stage is unavailable/);
  assert.equal((await f.host.enterWindow(second,72)).windowId,snapshot.windowId,'同内容源复用已有窗口');
  assert.equal(f.calls.filter(call => call[0] === 'window-restore' && call[1] === firstCoordinator.id).length, 1);
  assert.equal(f.host.accepts(second), true);
  assert.equal(f.host.retireWindow(first, snapshot.windowId), false, '迟到旧页不能解锁当前窗口');
  f.host.stop('test-stop'); await flush();
  console.log('PASS host window: late old enter restored, rebind serialized, old lease cannot retire new window');
}

{
  const f = fixture(); const lease = f.attach(); f.prepare();
  const pending = deferred(); f.state.deferredEnter = pending;
  const entering = f.host.enterWindow(lease, 71); const coordinator = f.windows.at(-1);
  const rejected = assert.rejects(entering, /retired/);
  f.host.stop('during-enter'); pending.resolve(coordinator.snapshot()); await rejected; await flush();
  assert.equal(f.host.isEnded(), true); assert.equal(f.env.timer.size, 0);
  assert.equal(f.host.accepts(lease), false);
  assert.ok(f.calls.some(call => call[0] === 'window-restore' && call[1] === coordinator.id));
  console.log('PASS host stop: pending window enter cannot reopen ended session');
}

// 使用真实Host和常亮控制器，只模拟系统窗口事件、窗口属性及异步调用回执。
for (const isolated of [false, true]) {
  const f = fixture({ isolated });
  const lease = f.attach();
  f.prepare();
  await f.host.enterWindow(lease, 71);
  assert.equal(f.count('window-keep-screen-on'), 0, '尚未启动成功的游戏窗口不持有常亮');
  f.host.markRunning(); await flush();
  assert.equal(f.mainWindow.keepScreenOn, true);
  assert.equal(f.mainWindow.listeners.size, 2,'窗口输入与常亮分别拥有监听，失焦不同于隐藏');
  f.mainWindow.emit(f.windowEvents.WINDOW_INACTIVE); await flush();
  assert.equal(f.mainWindow.keepScreenOn, true, '窗口失焦不等同于切到后台');
  f.mainWindow.emit(f.windowEvents.WINDOW_HIDDEN); await flush();
  assert.equal(f.mainWindow.keepScreenOn, false);
  f.mainWindow.emit(f.windowEvents.WINDOW_SHOWN); await flush();
  assert.equal(f.mainWindow.keepScreenOn, true);
  await f.host.restoreWindow(f.host.windowCoordinator);
  assert.equal(f.mainWindow.keepScreenOn, false);
  assert.equal(f.mainWindow.listeners.size, 0);
  f.state.keepScreenOn = false;
  await f.host.enterWindow(lease, 71); await flush();
  assert.equal(f.mainWindow.keepScreenOn, true, '同一局重新进入时沿用启动时的选择');
  f.host.stop('test-keep-screen-on'); await flush();
  assert.equal(f.mainWindow.keepScreenOn, false);
  assert.equal(f.mainWindow.listeners.size, 0);
  assert.deepEqual(f.calls.filter(row => row[0] === 'window-keep-screen-on').map(row => row[1]),
    [true, false, true, false, true, false]);
}
console.log('PASS game keep screen on: embedded/isolated, foreground/background, focus, re-entry and exit');

// 同一主窗口可见但失焦时，游戏仍在运行。核实当前窗口、原租约与鼠标直通分别成对收回。
for (const api of [24,26]) {
  const f=fixture({api,keepScreenOn:false});let refocus=0;
  const lease=f.attach(100,{onState:noop,onMaintenance:noop,onLog:noop,onWindowFocus:()=>refocus++});
  f.prepare();f.host.markRunning();f.state.grab=true;
  f.mainWindow.focused=false;
  const win=await f.host.enterWindow(lease,71);
  f.host.setFrontendState(lease,true,win.windowId);
  f.run(250);
  const locks=()=>f.calls.filter(e=>e[0]==='cursor-lock');
  const direct=()=>f.calls.filter(e=>e[0]==='mouse-direct').map(e=>e.slice(1));
  assert.equal(f.host.active(),false);assert.equal(locks().at(-1)[2],false);
  const oldListener=[...f.mainWindow.listeners][0];assert.ok(oldListener);
  f.mainWindow.emit(f.windowEvents.WINDOW_ACTIVE);f.mainWindow.emit(f.windowEvents.WINDOW_ACTIVE);
  assert.equal(refocus,1);assert.equal(locks().at(-1)[2],true);
  for(let i=0;i<8;i++)f.run(250);
  assert.deepEqual(direct(),api===26?[[true,1]]:[],'只对支持的鼠标打开一次直通');
  f.mainWindow.emit(f.windowEvents.WINDOW_INACTIVE);
  assert.equal(f.host.active(),false);assert.equal(locks().at(-1)[2],false);
  assert.equal(f.count('window-focus-lost'),2,'初值失焦和真实窗口失焦各一次');
  f.mainWindow.focused=true;
  for(let i=0;i<4;i++)f.run(250);
  assert.equal(f.host.active(),true);assert.equal(refocus,2,'一次漏通知由原心跳补回');
  f.state.grab=false;f.run(250);
  assert.deepEqual(direct(),api===26?[[true,1],[false,1],[true,1],[false,1]]:[]);
  f.state.grab=true;f.run(250);
  f.host.retireWindow(lease,win.windowId);
  assert.equal(f.mainWindow.listeners.size,0);
  assert.deepEqual(direct().at(-1),api===26?[false,1]:undefined);
  const before=f.count('window-focus-lost');oldListener(f.windowEvents.WINDOW_INACTIVE);
  assert.equal(f.count('window-focus-lost'),before,'注销后迟到事件不触碰新窗口');
  f.host.stop('focus-recovery');await flush();
}
console.log('PASS real game window input: inactive/active, missed event, API 24/26 mouse passthrough and cleanup');

// 平台调用可同步报告失焦。外层的旧 active 不能重新打开页面输入、把指针藏回去或请求焦点。
{
  const f=fixture({keepScreenOn:false});let focusRequests=0;
  const states=[];
  const lease=f.attach(100,{onState:(_grab,active)=>states.push(active),onMaintenance:noop,onLog:noop,
    onWindowFocus:()=>focusRequests++});
  f.prepare();f.host.markRunning();f.mainWindow.focused=false;
  const win=await f.host.enterWindow(lease,71);
  f.host.setFrontendState(lease,true,win.windowId);f.state.grab=true;f.run(250);
  const calls=[];
  f.mainWindow.getUIContext=()=>({enableEventPassthrough(enabled){
    calls.push(enabled);
    if(enabled&&calls.length===1)f.mainWindow.emit(f.windowEvents.WINDOW_INACTIVE);
  }});
  f.mainWindow.emit(f.windowEvents.WINDOW_ACTIVE);
  assert.deepEqual(calls,[true,false]);
  assert.equal(f.host.active(),false);
  assert.equal(states.at(-1),false,'失焦后不能被旧调用重新投影为前台');
  assert.equal(f.calls.filter(row=>row[0]==='pointer-sync').at(-1)[1],false);
  assert.equal(focusRequests,0);
  f.mainWindow.emit(f.windowEvents.WINDOW_ACTIVE);
  assert.equal(states.at(-1),true);assert.equal(focusRequests,1);
  f.host.stop('focus-reentry');await flush();
  assert.deepEqual(calls,[true,false,true,false]);
}

// 打开直通的同步回调中，窗口仍获焦，但游戏已返回菜单。不能等下次心跳才撤回。
{
  const f=fixture({keepScreenOn:false});const lease=f.attach();f.prepare();f.host.markRunning();
  const win=await f.host.enterWindow(lease,71);f.host.setFrontendState(lease,true,win.windowId);
  const calls=[];
  f.mainWindow.getUIContext=()=>({enableEventPassthrough(enabled){
    calls.push(enabled);
    if(calls.length===1){
      f.host.setFrontendState(lease,true,win.windowId);
      f.state.grabCallback(false);
    }
  }});
  f.state.grabCallback(true);
  assert.deepEqual(calls,[true,false],'同步返回菜单时只启用一次并立即关闭直通');
  assert.equal(f.calls.filter(row=>row[0]==='cursor-lock').at(-1)[2],false);
  f.host.stop('menu-reentry');await flush();
  assert.deepEqual(calls,[true,false]);
}

// 关闭失败区别于开启失败。菜单内恢复、销毁时短暂失败、同一窗口接手均应最终归还。
for(const mode of ['menu','one-failure','next-owner']){
  const f=fixture({keepScreenOn:false});const lease=f.attach();f.prepare();f.host.markRunning();
  const win=await f.host.enterWindow(lease,71);f.host.setFrontendState(lease,true,win.windowId);
  let enabled=false,remaining=0;
  f.mainWindow.getUIContext=()=>({enableEventPassthrough(value){
    if(!value&&remaining>0){remaining--;throw Error('temporary');}
    enabled=value;
  }});
  f.state.grab=true;f.run(250);assert.equal(enabled,true);
  remaining=mode==='menu'?3:mode==='one-failure'?1:2;
  if(mode==='menu'){
    f.state.grab=false;
    for(let n=0;n<12;n++)f.run(250);
  }else{
    const a=f.host.windowInput;
    a.close();
    if(mode==='next-owner'){
      assert.equal(enabled,true);
      const next=new a.constructor(f.mainWindow,noop,noop);next.start();next.syncMouse(false);
      assert.equal(enabled,false);next.syncMouse(true);a.syncMouse(false);assert.equal(enabled,true);
      next.close();
    }
  }
  assert.equal(enabled,false,mode);f.host.stop('release-test');await flush();
}
// 直通接口不可用时仍请求系统锁。一个意图最多重试三次，回到菜单再抓取后可以重试。
{
  const f=fixture({keepScreenOn:false});const lease=f.attach();f.prepare();f.host.markRunning();
  const win=await f.host.enterWindow(lease,71);f.host.setFrontendState(lease,true,win.windowId);
  f.state.throwOn.add('mouse-direct');f.state.grab=true;
  for(let i=0;i<12;i++)f.run(250);
  assert.equal(f.count('mouse-direct'),3);
  assert.equal(f.calls.filter(r=>r[0]==='cursor-lock').at(-1)[2],true);
  f.state.throwOn.delete('mouse-direct');f.state.grab=false;f.run(250);
  f.state.grab=true;f.run(250);assert.equal(f.count('mouse-direct'),4);
  f.host.stop('passthrough-fallback');await flush();
  assert.equal(f.count('mouse-direct'),5);assert.equal(f.mainWindow.listeners.size,0);
}

for (const options of [{ keepScreenOn: false }, { initialKeepScreenOn: true }]) {
  const f = fixture(options);
  const lease = f.attach();
  f.prepare();
  f.host.markRunning();
  await f.host.enterWindow(lease, 71); await flush();
  f.mainWindow.emit(f.windowEvents.WINDOW_HIDDEN);
  f.mainWindow.emit(f.windowEvents.WINDOW_SHOWN);
  f.host.stop('test-keep-screen-on-policy'); await flush();
  assert.equal(f.mainWindow.keepScreenOn, options.initialKeepScreenOn ?? false);
  assert.equal(f.count('window-keep-screen-on'), 0, '关闭开关或窗口已有常亮请求时不改窗口属性');
  assert.equal(f.mainWindow.listeners.size, 0);
}
console.log('PASS game keep screen on: disabled and prior window setting preserved');

{
  const f = fixture();
  const lease = f.attach();
  f.prepare();
  f.host.markRunning();
  const pending = deferred();
  f.state.deferredKeepScreenOn = pending;
  await f.host.enterWindow(lease, 71); await flush();
  assert.equal(f.count('window-keep-screen-on'), 1);
  const lateWindowEvent = [...f.mainWindow.listeners][0];
  f.host.stop('test-pending-keep-screen-on'); await flush();
  assert.equal(f.mainWindow.listeners.size, 0);
  assert.equal(f.host.cleanupSnapshot().find(step => step.name === 'window-restore').completed, false);
  lateWindowEvent(f.windowEvents.WINDOW_SHOWN);
  pending.resolve(); await flush();
  assert.equal(f.mainWindow.keepScreenOn, false, '退出后迟到的原常亮请求必须被恢复请求覆盖');
  assert.equal(f.host.cleanupSnapshot().find(step => step.name === 'window-restore').completed, true);
  assert.deepEqual(f.calls.filter(row => row[0] === 'window-keep-screen-on').map(row => row[1]), [true, false]);
}
console.log('PASS game keep screen on: stop waits for in-flight enable and ignores stale window events');

// 真实基础版本决定能否带本局票。无触控面板、前端退休后仍须维护，未知客户端只走原画面维护。
for (const version of ['26.4.1', '26.4.1-custom', '1.21.4', '']) {
  const f = fixture({ isolated: true });
  const lease = f.attach();
  f.host.rememberGame('/instance', version, '/minecraft');
  f.prepare(); f.host.markRunning(); f.host.detach(lease); f.run(250);
  const call = f.calls.find(entry => entry[0] === 'drawable-maintain');
  assert.deepEqual(call, version === '26.4.1' ? ['drawable-maintain', 17] : ['drawable-maintain']);
}

{
  const f = fixture({ isolated: true }); let observed = 0;
  const first = f.attach(100, { onState: () => observed++, onMaintenance: () => observed++, onLog: () => observed++ });
  f.prepare(); f.host.markRunning(); f.host.setFrontendState(first, true, 9); f.host.detach(first);
  const before = observed; f.state.grab = true; f.run(250); await flush();
  assert.equal(observed, before); assert.ok(f.count('configuration-reconcile') && f.count('text-reconcile') && f.count('reset-reconcile'));
  const reads = f.count('grab-read'); f.run(250); assert.equal(f.count('grab-read'), reads + 1, '无前端维护必须继续续排');
  f.state.running = false; f.run(1000); await flush();
  assert.equal(f.count('return-ability'), 1); assert.equal(f.count('force-exit'), 1); assert.equal(f.env.timer.size, 0);
  assert.ok(f.calls.findIndex(call => call[0] === 'return-ability') < f.calls.findIndex(call => call[0] === 'force-exit'));
  await f.host.requestExit(); assert.equal(f.count('force-exit'), 1, '重复退出只确认原事务');
  console.log('PASS host independence: detached frontend leaves maintenance/exit alive, original activity returned before native ACK');
}

{
  const f = fixture(); const lease = f.attach(100, { onState: noop, onMaintenance: () => { throw new Error('observer fault'); }, onLog: noop });
  f.prepare(); f.host.markRunning(); f.host.setFrontendState(lease, true, 7);
  f.run(250); assert.ok([...f.env.timer.values()].some(timer => timer.delay === 250));
  const lateGrab = f.state.grabCallback;
  f.state.throwOn.add('source-release'); f.state.throwOn.add('native-cancel');
  const result = f.host.stop('injected-stop'); await flush();
  assert.ok(result.some(step => step.name === 'native-cancel' && !step.completed));
  assert.ok(f.count('configuration-stop') && f.count('source-unregister') && f.count('pointer-restore') && f.count('grab-unsubscribe'));
  assert.equal(f.env.timer.size, 0); assert.equal(f.ends.size, 0);
  const before = f.calls.length; f.host.stop('repeat-stop'); lateGrab(true);
  assert.equal(f.calls.length, before, '重复停止/迟到Native回调不得再产生副作用');
  console.log('PASS host fault isolation: observer/cleanup failures retain later domains and stop clocks, repeated stop is idempotent');
}

{
  const f = fixture({ isolated: true }); f.attach(); f.prepare(); f.host.markRunning();
  f.state.throwOn.add('log');
  await f.host.requestExit(); await flush();
  assert.equal(f.count('force-exit'), 1, '终态日志失败不能跳过Native退出握手');
  console.log('PASS host shutdown: terminal log failure cannot block process exit handshake');
}

/**
 * 只抽出实际Ability的前后台方法原文执行，绑定真实注册表及实际Host/来源组合。
 * 这样不启动UIAbility实例、窗口或Preferences，也不在测试里重写生命周期转发逻辑。
 */
function storePolicy() {
  const {DistributionPolicy,DistributionChannel}=makePureEtsLoader()('commons/src/main/ets/common/DistributionPolicy.ets');
  DistributionPolicy.configure(DistributionChannel.Store);
  return DistributionPolicy;
}
function abilityLifecycle(relative, f) {
  const source = fs.readFileSync(new URL('../' + relative, import.meta.url), 'utf8');
  const ast = compiler.createSourceFile(relative, source, compiler.ScriptTarget.Latest, true);
  const owner = ast.statements.find(node => node.members?.some(member => member.name?.getText(ast) === 'onForeground'));
  assert.ok(owner, relative);
  const members = ['onBackground', 'onForeground'].map(name => owner.members.find(member => member.name?.getText(ast) === name).getText(ast));
  const code = compiler.transpileModule('class Ability {\n' + members.join('\n') + '\n}\nreturn Ability;',
    { compilerOptions: { target: compiler.ScriptTarget.ES2020 } }).outputText;
  // 计时端口仅记录真正转入后台的时刻，不能影响前台输入源或 Host 的退出次序。
  const bindings = { MessageLifecycle:{left:time=>{assert.ok(Number.isSafeInteger(time));f.state.backgroundAt=time;}},getInputSourceRegistry: () => f.registry, testNapi: f.native,
    // 组合主线的启动器Ability会通知活动owner；仅隔离此新增平台边缘并核对真实转发值。
    getTaskActivityOwner: () => ({ setForeground: value => { f.state.activityForeground = value; } }),
    // 音频已有独立Ability生命周期端口；本组仅适配它，输入注册表/Host仍使用真实实现。
    ModAudioRuntime: { setForeground: noop },
    ProductInputProfile: { selection: () => ({ isolatedGameProcess: false }) }, ProductBuildProfile: { storeChannel: true },
    // 这里模拟原商店进程，真实渠道守卫不得进入 HDC 前后台回调。
    DistributionPolicy: storePolicy(),
    AppLogger: { info: noop, warn: noop }, AppStorage: { setOrCreate: noop }, LOG_DOMAIN_LAUNCH: 1, TAG: 'ability-test',
    // Ability新增音频前后台边缘；本组只验证输入Host，仍执行真实生命周期方法全文。
    ModAudioRuntime: { setForeground: noop },
    FRAME_RATE_FOREGROUND_SOURCE_ENTRY: 1, FRAME_RATE_FOREGROUND_SOURCE_GAME: 2 };
  const Ability = new Function(...Object.keys(bindings), code)(...Object.values(bindings));
  const ability = new Ability(); ability.isolated = true; return ability;
}

for (const relative of ['entry/src/main/ets/entryability/EntryAbility.ets', 'entry/src/main/ets/gameability/GameAbility.ets']) {
  for (const lateRegistration of [false, true]) {
    const f = fixture({ realSources: true }); const lease = f.attach();
    const ability = abilityLifecycle(relative, f);
    if (lateRegistration) ability.onBackground();
    f.prepare(); f.host.markRunning(); f.host.setFrontendState(lease, true, 7);
    if (!lateRegistration) ability.onBackground();
    if (relative.includes('/entryability/')) {assert.equal(f.state.activityForeground,false);assert.ok(f.state.backgroundAt>0);}
    f.host.setFrontendState(lease, true, 7); f.state.grab = true; f.run(250);
    assert.equal(f.host.inputRuntime.isLifecycleActive(), false, '后台或晚注册的真实来源保留Ability墓碑');
    assert.equal(f.host.active(), false, '旧页面/心跳不能伪造Ability前台');
    f.host.inputRuntime.resumeAfterLifecycle(); f.host.setFrontendState(lease, true, 7);
    assert.equal(f.host.active(), false, '组件焦点只恢复自身边界，不能改写Ability事实');
    ability.onForeground();
    if (relative.includes('/entryability/')) assert.equal(f.state.activityForeground, true);
    assert.equal(f.host.inputRuntime.isLifecycleActive(), true);
    assert.equal(f.host.active(), true, '真实Ability前台恢复通过宿主合取原前端资格');
    f.host.setFrontendState(lease, false, 7); ability.onBackground(); ability.onForeground();
    assert.equal(f.host.active(), false, 'Ability前台不能越过当前前端焦点/可见性失效');
    f.host.stop('test-stop'); await flush(); assert.equal(f.env.timer.size, 0);
  }
}
console.log('PASS real Ability/Host/Runtime/Registry: both process routes, background-first registration, stale UI/focus, explicit foreground eligibility');

for (const mode of ['deferred-success', 'deferred-reject', 'synchronous-reject', 'force-error']) {
  const f = fixture({ isolated: true }); f.attach(); f.prepare(); f.host.markRunning();
  if (mode.startsWith('deferred')) f.state.handoff = deferred();
  if (mode === 'synchronous-reject') f.state.throwOn.add('return-ability');
  if (mode === 'force-error') f.state.throwOn.add('force-exit');
  const exiting = f.host.requestExit();
  assert.equal(f.count('return-ability'), 1);
  assert.equal(f.host.requestExit(), exiting, '重复退出必须加入原有事务，不能产生立即完成的伪回执');
  assert.equal(f.count('return-ability'), 1, '重复请求不能生成第二个前台交接');
  if (mode.startsWith('deferred')) {
    assert.equal(f.count('force-exit'), 0, '期限内退出ACK等待原前台请求完成或失败');
    assert.equal(f.env.timer.size, 1, '仅保本次交接截止timer，输入维护已停止');
    assert.equal([...f.env.timer.values()][0].delay,3000);
    if (mode === 'deferred-success') f.state.handoff.resolve(); else f.state.handoff.reject(new Error('platform denied'));
  }
  await exiting; await flush();
  assert.equal(f.count('force-exit'), 1, '失败/拒绝同样必须尝试ACK');
  await f.host.requestExit(); assert.equal(f.count('force-exit'), 1, '失败ACK也不能重复退出产生新副作用');
  assert.equal(f.env.timer.size, 0);
}
{
  const f = fixture(); f.attach(); f.prepare(); f.host.markRunning(); f.state.throwOn.add('force-exit');
  await f.host.requestExit(); assert.equal(f.count('force-exit'), 1);
  assert.equal(f.count('ui-restart') + f.count('app-restart'), 0, '普通强退故障不能冒充正常退出');
}
console.log('PASS real host exit matrix: deferred success/reject, synchronous failure, native ACK failure and duplicates');

// 让真实运行轮询消费Native退出事实。SDK拒绝或交接失效交回Native，避免用force-exit抢跑系统。
for (const [api, deviceType, pending, failure, requested] of [
  [20, 'phone', true, '', 'app-restart'],
  [21, 'phone', true, 'app-restart', 'app-restart'],
  [22, 'phone', true, '', 'ui-restart'],
  [22, 'phone', true, 'restart-log', 'ui-restart'],
  [26, 'phone', true, 'ui-restart', 'ui-restart'],
  [26, 'phone', true, 'expired', ''],
  [26, 'phone', false, '', ''],
  [26, 'tablet', true, '', ''],
]) {
  const f = fixture({ api, deviceType }); f.attach(); f.prepare(); f.host.markRunning();
  f.state.phoneExitPending = pending;
  if (failure === 'expired') f.state.handoffExpired = true;
  else if (failure) f.state.throwOn.add(failure);
  f.state.running = false; f.run(1000); await f.host.requestExit();
  const qualified = deviceType === 'phone' && pending;
  assert.equal(f.count('prepare-restart'), qualified ? 1 : 0);
  assert.equal(f.count('force-exit'), qualified ? 0 : 1);
  assert.equal(f.count('decline-restart'), failure && failure !== 'restart-log' ? 1 : 0);
  const requests = f.calls.filter(row => row[0] === 'ui-restart' || row[0] === 'app-restart');
  assert.deepEqual(requests, requested ? [[requested, { bundleName: 'com.amcl.launcher', abilityName: 'EntryAbility', parameters:{amclReturnFromGame:true} }]] : []);
  if (requested) {
    const flushIndex = f.calls.findIndex(row => row[0] === 'log-flush');
    const prepareIndex = f.calls.findIndex(row => row[0] === 'prepare-restart');
    const requestIndex = f.calls.findIndex(row => row[0] === requested);
    assert.ok(flushIndex < prepareIndex && prepareIndex < requestIndex);
  }
}
{
  const f = fixture(); f.attach(); f.prepare(); f.host.markRunning();
  f.state.phoneExitPending = true; f.state.restartPreparation = deferred();
  const exiting = f.host.requestExit(); await flush();
  assert.equal(f.count('prepare-restart'), 1);
  assert.equal(f.count('ui-restart'), 0, '持久日志关闭前不能交给系统结束进程');
  f.state.restartPreparation.resolve(); await exiting;
  assert.equal(f.count('ui-restart'), 1);
}
console.log('PASS phone menu exit handoff: API20/21 ApplicationContext and API22+ UIAbilityContext, failure release and unrelated exit routes');

// 主动退出尚无Native退出hook时也必须在本地等待期限后尝试ACK。平台请求永不settle、
// 超时后才成功/拒绝、timer建立/撤销失败分别验证；所有迟到闭包不能重复退出或重开输入。
for(const mode of ['never-settles','late-success','late-reject','timer-schedule-fails','timer-clear-fails']) {
  const f=fixture({isolated:true,timerFaults:true});f.attach();f.prepare();f.host.markRunning();
  f.state.handoff=deferred();
  if(mode==='timer-schedule-fails')f.state.failTimerSchedule=true;
  const exiting=f.host.requestExit();
  assert.equal(f.count('return-ability'),1);assert.equal(f.host.isEnded(),true);
  if(mode!=='timer-schedule-fails'){
    assert.equal(f.count('force-exit'),0);
    if(mode==='timer-clear-fails'){
      f.state.failTimerClear=true;f.state.handoff.resolve();await flush();
    }else f.run(3000);
  }
  await exiting;await flush();
  assert.equal(f.count('force-exit'),1,'有限等待后恰一次Native ACK: '+mode);
  if(mode==='late-success')f.state.handoff.resolve();
  if(mode==='late-reject'||mode==='timer-schedule-fails')f.state.handoff.reject(Error('late OS rejection'));
  f.run(3000);await flush();await f.host.requestExit();
  assert.equal(f.count('return-ability'),1);assert.equal(f.count('force-exit'),1);
  assert.equal(f.env.timer.size,0);assert.equal(f.host.isEnded(),true);
  if(mode==='never-settles'||mode.startsWith('late-'))
    assert.ok(f.calls.some(row=>row[0]==='fault'&&row[2]==='ReturnToLauncherDeadlineExceeded'));
}
console.log('PASS real Host bounded handoff: never-settling/late OS Promise, timer faults, one ACK and no input revival');

{
  const f = fixture(); const first = f.attach(); f.prepare(); const pending = deferred();
  let preparing = 0, completed = 0, nativeCalls = 0;
  const old = f.host.runLaunch(first, async () => { preparing++; try { await pending.promise; } finally { completed++; preparing--; } });
  await flush(); assert.equal(preparing, 1);
  f.host.detach(first); const second = f.attach();
  const resumed = f.host.runLaunch(second, async () => { assert.equal(preparing, 0); assert.equal(completed, 1);
    f.host.markNativeAttempted(second); nativeCalls++; });
  await flush(); assert.equal(nativeCalls, 0, '原准备finally未收口之前不能并行接续');
  pending.resolve(); await old; await resumed;
  assert.equal(nativeCalls, 1); f.host.detach(second); const third = f.attach();
  await f.host.runLaunch(third, async () => { f.host.markNativeAttempted(third); nativeCalls++; });
  assert.equal(nativeCalls, 1, 'Native边界墓碑不能被前端退休解除');
  f.host.stop('test-stop'); await flush();
}
for (const rejected of [false, true]) {
  const f = fixture(); const first = f.attach(); f.prepare(); let nativeCalls = 0;
  const initial = f.host.runLaunch(first, async () => { f.host.markNativeAttempted(first); nativeCalls++;
    if (rejected) throw new Error('Native call threw'); });
  if (rejected) await assert.rejects(initial, /Native call threw/); else await initial;
  f.host.detach(first); const second = f.attach();
  const next = f.host.runLaunch(second, async () => { f.host.markNativeAttempted(second); nativeCalls++; });
  if (rejected) await assert.rejects(next, /Native call threw/); else await next;
  assert.equal(nativeCalls, 1, 'Native rc失败或异常不得允许第二次调用');
  f.host.stop('test-stop'); await flush();
}
console.log('PASS host launch gate: retired preparation waits original finally, Native success/failure/exception stays frozen');

{
  const f = fixture(); const first = f.attach(); f.prepare(); const pending = deferred(); let nativeCalls = 0;
  const old = f.host.runLaunch(first, async () => { await pending.promise; }); await flush();
  f.host.detach(first); const second = f.attach();
  const middle = f.host.runLaunch(second, async () => {
    f.host.markNativeAttempted(second); nativeCalls++; });
  f.host.detach(second); const third = f.attach();
  const latest = f.host.runLaunch(third, async () => {
    f.host.markNativeAttempted(third); nativeCalls++; });
  await flush(); assert.equal(nativeCalls, 0); pending.resolve(); await Promise.all([old, middle, latest]);
  assert.equal(nativeCalls, 1, '连续前端重建只让最新合法租约接续，不能粘住中间已退前端');
  f.host.stop('test-stop'); await flush();
}
console.log('PASS host repeated frontend rebuild: latest lease resumes one Native launch after original preparation');

for (const failure of ['product-freeze', 'product-configure', 'source-register', 'touch-start',
  'configuration-start']) {
  const f = fixture(); const lease = f.attach(); f.state.throwOn.add(failure);
  assert.throws(() => f.prepare(), new RegExp('fault:' + failure));
  await flush();
  assert.equal(f.host.isEnded(), true, failure + ':准备失败必须进入结束墓碑');
  assert.equal(f.host.accepts(lease), false); assert.equal(f.env.timer.size, 0); assert.equal(f.ends.size, 0);
  assert.ok(f.count('native-cancel') && f.count('configuration-stop') && f.count('source-unregister'),
    failure + ':收口取得或部分取得的资源，单域失败不能漏掉其它清理');
}
console.log('PASS host preparation rollback: product/source/configuration failures retire leases, clocks and partial registrations');

{
  const oldFlag = process.argv.find(argument => argument.startsWith('--prepared-before-source='));
  const oldSource = oldFlag === undefined ? undefined : fs.readFileSync(oldFlag.substring('--prepared-before-source='.length), 'utf8');
  const f = fixture({ hostSource: oldSource }); f.attach(); f.host.configureProduct(); f.host.bindPlan(wire);
  assert.throws(() => f.host.markRunning(), /prepared|prepare/i,
    'Surface启动请求早于异步LayoutStore准备时，不能仅凭产品和ABI计划声明输入已运行');
  f.host.stop('test-stop'); await flush();
}
console.log('PASS host preparation barrier: product/plan alone cannot mark running before source/configuration assembly');

{
  const f = fixture(); const lease = f.attach(); let outcome = 'Pending';
  const waiting = f.host.waitPrepared(lease).then(value => { outcome = value; return value; });
  await flush(); assert.equal(outcome, 'Pending'); assert.equal(f.count('window-enter'), 0);
  f.prepare(); assert.equal(await waiting, true);
  assert.equal(await f.host.waitPrepared(lease), true, '已经完成装配的当前前端不再等待');
  f.host.markRunning(); assert.equal(f.host.isRunning(), true);
  f.host.stop('test-stop'); await flush();
}
for (const retirement of ['detach', 'replace', 'stop', 'prepare-failure']) {
  const f = fixture(); const lease = f.attach(); let outcome = 'Pending';
  f.host.waitPrepared(lease).then(value => { outcome = value; }); await flush();
  if (retirement === 'detach') f.host.detach(lease);
  else if (retirement === 'replace') f.attach();
  else if (retirement === 'stop') f.host.stop('before-prepared');
  else { f.state.throwOn.add('configuration-start'); assert.throws(() => f.prepare(), /configuration-start/); }
  await flush(); assert.equal(outcome, false, retirement + ':旧等待者必须完成false，不能永久挂起');
  assert.equal(await f.host.waitPrepared(lease), false, retirement + ':旧租约不能等待或认领后续装配');
  if (!f.host.isEnded()) f.host.stop('test-stop'); await flush();
}
console.log('PASS preparation waiters: original lease succeeds after prepare, detach/rebind/stop/failure finish false without orphan waits');

/** 执行真实Page启动入口；完整Runtime/JVM准备由边界替身记录，测试不复制其等待或身份判断。 */
function pageStart(f, lease) {
  const relative = 'entry/src/main/ets/pages/McGamePage.ets';
  const source = fs.readFileSync(new URL('../' + relative, import.meta.url), 'utf8');
  const ast = compiler.createSourceFile(relative, source, compiler.ScriptTarget.Latest, true);
  const owner = ast.statements.find(node => node.members?.some(member => member.name?.getText(ast) === 'startMCOnce'));
  assert.ok(owner); const method = owner.members.find(member => member.name?.getText(ast) === 'startMCOnce').getText(ast);
  const code = compiler.transpileModule('class Page {\n' + method + '\n}\nreturn Page;',
    { compilerOptions: { target: compiler.ScriptTarget.ES2020 } }).outputText;
  // JVM 启动前新增了真实 TinyFD 窗口装配；只替换 Native 租约边界，保留生产 attach 的身份判定。
  const dialogSessions=[];
  const dialog=makePureEtsLoader({'@kit.ArkUI':{},commons:{AppLogger:{info:noop,warn:noop},LOG_DOMAIN_LAUNCH:1},
    'libentry.so':{default:{gameDialogAttach:session=>{dialogSessions.push(session);return 'dialog-fixture';},gameDialogDetach:()=>true}}})
    ('entry/src/main/ets/runtime/GameDialogRuntime.ets').GameDialogRuntime;
  // 本组为default启动：真实准入类在非store返回空票据，不改变原输入准备/窗口/JVM边界顺序。
  const Page = new Function('AppStorage', 'ProductInputProfile', 'LOG_DOMAIN_LAUNCH', 'TAG', 'GameRunAdmission', 'GameDialogRuntime', code)(
    { get: key => key === 'mcLaunchActivityId' ? 100 : undefined }, { selection: () => ({ desktopWindow: true }) }, 1, 'page-start-test',
    { captureDispatch: () => '', reserveProcessLaunch: () => undefined }, dialog);
  const page = new Page(); const actions = [];
  Object.assign(page, { sessionHost: f.host, frontendLease: lease, context: f.context, contentWindowId_:71, inputLifecycleEpoch: 1,
    navigatedAway: false, mcStarted: false, inputProductFailure_: '', gameWindowCoordinator: f.host.windowCoordinator,
    getUIContext: () => ({ getRouter: () => ({ getParams: () => ({ activityId: 100 }) }) }),
    beginLaunchLedgerEarly_: () => {assert.deepEqual(dialogSessions,[100]);actions.push('ledger');}, launchLogger_: () => ({ error: noop }),
    recordLaunchFailure_: () => actions.push('launch-failed'), restoreGameWindow: async () => actions.push('window-restore'),
    startMCInternal: async () => { actions.push('jvm-boundary'); f.host.markRunning(); page.mcStarted = true; } });
  return { page, actions, dialogSessions };
}
for (const retire of [false, true]) {
  const f = fixture(); const lease = f.attach(); const { page, actions, dialogSessions } = pageStart(f, lease);
  const starting = page.startMCOnce(); await flush();
  assert.deepEqual(actions, [], '等待真实输入装配前不能提前固定活动/触碰启动边界');
  assert.equal(f.count('window-enter'), 0, 'Surface启动定时器不能抢在LayoutStore.init完成前取得启动Window');
  if (retire) f.host.detach(lease); else f.prepare();
  await starting;
  if (retire) { assert.deepEqual(actions, []); assert.deepEqual(dialogSessions,[]);assert.equal(f.count('window-enter'), 0); }
  else { assert.deepEqual(actions, ['ledger', 'jvm-boundary']);assert.deepEqual(dialogSessions,[100]);assert.equal(f.count('window-enter'), 1); }
  f.host.stop('test-stop'); await flush();
}
// 无有效装载来源时绝不进入 JVM，拒绝路径仍须还原窗口准备。
{
  const f=fixture();const lease=f.attach();f.prepare();
  const {page,actions}=pageStart(f,lease);
  page.contentWindowId_=0;
  await page.startMCOnce();await flush();
  assert.deepEqual(actions,['ledger','launch-failed','window-restore']);
  assert.equal(f.count('window-enter'),0);assert.equal(f.host.isRunning(),false);
  f.host.stop('test-stop');await flush();
}
console.log('PASS real Page.startMCOnce: waits host assembly before Window/JVM, retired preparation cannot start through old Surface request');

{
  const f = fixture(); const lease = f.attach(); f.prepare();
  const { page, actions } = pageStart(f, lease);
  let finishLedger;
  const pendingLedger = new Promise(resolve => { finishLedger = resolve; });
  page.beginLaunchLedgerEarly_ = () => { actions.push('ledger'); return pendingLedger; };
  const starting = page.startMCOnce(); await flush();
  assert.deepEqual(actions, ['ledger']); assert.equal(f.count('window-enter'), 0);
  f.host.detach(lease); finishLedger(); await starting;
  assert.equal(actions.includes('jvm-boundary'), false, '异步开账迟到后原前端已退，不能进入JVM准备');
  assert.equal(f.count('window-enter'), 0, '异步开账等待期间不能抢先进入窗口');
  f.host.stop('test-stop'); await flush();
}
console.log('PASS real Page.startMCOnce: asynchronous ledger baseline blocks Window/JVM and rechecks retired frontend');

{
  const f = fixture(); const lease = f.attach(); const { page, actions } = pageStart(f, lease);
  const starting = page.startMCOnce(); await flush();
  // resolve(true)与Promise续体执行之间仍可能到达detach；消费返回值时必须再核原租约。
  f.prepare(); f.host.detach(lease); await starting;
  assert.deepEqual(actions, [], 'prepare刚resolve但原前端已退，不得用冻结true开始旧活动/资源准备');
  assert.equal(f.count('window-enter'), 0); f.host.stop('test-stop'); await flush();
}
{
  const f = fixture(); const lease = f.attach(); const outcomes = [];
  for (let index = 0; index < 16; index++) f.host.waitPrepared(lease).then(value => outcomes.push(value));
  assert.equal(await f.host.waitPrepared(lease), false, '等待者达到预算必须明确拒绝，不能继续累积');
  f.run(120000); await flush();
  assert.equal(outcomes.length, 16); assert.ok(outcomes.every(value => value === false));
  assert.equal(f.host.isEnded(), true); assert.equal(f.env.timer.size, 0);
  assert.throws(() => f.prepare(), /retired|ended|not configured/i, '超时后迟到准备不能重新开启本局');
}
console.log('PASS preparation race/budget: resolved old lease rechecked, sixteen bounded waiters finish on timeout, late assembly stays retired');

// 用三套真实启动计划覆盖前后两种装配顺序。系统登记成功并不代表模组已接受设备。
for (const input of [wire,
  'v=v1;abi=GLFW;slot=LWJGL3;window=GLFW;binding=libglfw.so;policy=glfw-present-2',
  'v=v1;abi=SDL3;slot=LWJGL3;window=SDL3;binding=libSDL3.so;policy=sdl-present-1']) {
  for (const planFirst of [true, false]) {
    const f = fixture({realSources: true});
    f.state.nativeGamepadCaptureReady = true;
    const front = f.attach();
    f.host.configureProduct();
    if (planFirst) f.host.bindPlan(input);
    else f.host.prepare(f.store);
    assert.equal(f.count('pad-capture'), 0);
    if (planFirst) f.host.prepare(f.store);
    else f.host.bindPlan(input);
    assert.equal(f.host.hasGamepadCapture(), true);
    f.host.markRunning(); f.host.setFrontendState(front, true, 7); f.run(250);
    assert.equal(f.count('pad-capture'), 1);
    assert.deepEqual(f.calls.filter(c => c[0] === 'pad-focus').at(-1), ['pad-focus',true,true]);
    // 已登记的原生设备在后台仍可枚举；即使此时有迟到的页面焦点，按键和轴也须保持归中。
    f.registry.releaseAllEnds('game-background');
    f.host.setFrontendState(front, true, 7);
    assert.deepEqual(f.calls.filter(c => c[0] === 'pad-focus').at(-1), ['pad-focus',false,true]);
    f.registry.notifyAbilityForeground();
    assert.deepEqual(f.calls.filter(c => c[0] === 'pad-focus').at(-1), ['pad-focus',true,true]);
    f.host.setFrontendState(front, false, 7);
    assert.deepEqual(f.calls.filter(c => c[0] === 'pad-focus').at(-1), ['pad-focus',false,true]);
    f.host.stop('end'); await flush();
    assert.deepEqual(f.calls.filter(c => c[0] === 'pad-capture').at(-1), ['pad-capture',false]);
  }
}
for (const api of [20,21]) {
  const f=fixture({api}); f.attach(); f.prepare();
  assert.equal(f.host.hasGamepadCapture(), false);
  assert.equal(f.count('pad-capture'), api >= 21 ? 1 : 0);
  assert.equal(f.count('pad-focus'), 0);
  f.host.stop('end'); await flush();
  assert.equal(f.count('pad-capture'), api >= 21 ? 2 : 0, '仅实际尝试过注册的会话需要收回采集');
  assert.equal(f.count('pad-focus'), api >= 21 ? 1 : 0);
}
console.log('PASS native-only registration, eligibility, failure and retirement on all three input plans');

// 只有当前私有契约声明存在时选择新执行模型；校准失败必须收口准备，不偷偷旧积分。
{
  const f=fixture({sharedLook:true});f.attach();f.host.configureProduct(f.store);
  const product=f.calls.findIndex(row=>row[0]==='product-configure');
  const report=f.calls.findIndex(row=>row[0]==='configuration-report-prepare');
  assert.ok(product>=0&&report>product,'产品事实先于纯报告准备');
  f.host.prepare(f.store);assert.equal(f.count('look-cold-contract'),1);f.host.stop('test');
}
{
  const f=fixture({sharedLook:false});f.attach();f.host.configureProduct(f.store);
  assert.throws(()=>f.host.prepare(f.store),/Shared look execution owner/);
  assert.equal(f.host.isEnded(),true);assert.equal(f.env.timer.size,0);
}
console.log('PASS real Host shared look cold owner qualification, prepared report ordering and no fallback on bad owner');

{
  const f=fixture();f.attach();f.host.configureProduct();f.host.prepare(f.store);
  assert.equal(f.count('text-start'),1);f.state.textStopOutcome='Pending';
  const steps=f.host.stop('text-pending'),original=steps.find(step=>step.name==='text-input-stop');
  assert.equal(original.completed,false);assert.equal(original.reason,'Pending');
  assert.equal(f.host.isEnded(),true,'真实OS Promise不能阻塞同步会话结束围栏');
  assert.ok(f.calls.filter(row=>row[0]==='log'&&row[1].includes('InputSession stop')).every(row=>row[1].includes('text-input-stop')),
    '不能在所有清理域登记前记录临时Clean');
  f.host.textInputRuntime.emitOutcome({stopOutcome:'Completed',failure:'',platformDetachResolved:true,localLeaseClosed:true});
  assert.equal(original.completed,false);assert.equal(original.reason,'Pending','旧文本快照不随异步结果变化');
  const latest=f.host.cleanupSnapshot().find(step=>step.name==='text-input-stop');
  assert.equal(latest.completed,true);assert.equal(latest.reason,'');
  assert.equal(f.host.textInputRuntime.listeners.size,0);assert.equal(f.count('text-stop'),1);
  f.host.stop('duplicate');assert.equal(f.count('text-stop'),1);
}
{
  const f=fixture();f.attach();f.host.configureProduct();f.host.prepare(f.store);f.state.textStopOutcome='Pending';
  const original=f.host.stop('timeout').find(step=>step.name==='text-input-stop');
  f.host.textInputRuntime.emitOutcome({stopOutcome:'TimedOut',failure:'stop deadline exceeded',platformDetachResolved:false,localLeaseClosed:true});
  assert.equal(original.completed,false);assert.equal(original.reason,'Pending');
  const timedOut=f.host.cleanupSnapshot().find(step=>step.name==='text-input-stop');
  assert.equal(timedOut.completed,false);assert.match(timedOut.reason,/deadline/);
  f.host.textInputRuntime.emitOutcome({stopOutcome:'TimedOut',failure:'stop deadline exceeded',platformDetachResolved:true,localLeaseClosed:true});
  assert.deepEqual(f.host.cleanupSnapshot().find(step=>step.name==='text-input-stop'),timedOut,
    '迟到detach不能回写本次超时为Clean');assert.equal(f.host.textInputRuntime.listeners.size,0);
}
console.log('PASS actual Host text prepare/stop original async step, terminal completion and irreversible deadline result');

{
  const f=fixture();f.attach();f.state.sourceOwnerUnavailable=true;
  assert.throws(()=>f.host.configureProduct(f.store),/source owner contract unavailable/);
  assert.equal(f.host.isEnded(),true);assert.equal(f.host.productConfigured,false);
  assert.equal(f.count('text-start'),0);assert.equal(f.count('runtime-start'),0);
  assert.equal(f.count('source-register'),0);assert.equal(f.env.timer.size,0);
  assert.equal(f.host.launchGate.nativeAttempted,false,'冷源合同失败不能升级JVM占用事实');
}
console.log('PASS actual Host source owner cold rejection before source/controller/JVM assembly; no implicit fallback');
// 时钟未知不能阻止原停源；已同步确认仍可Completed，pending只保原墓碑/具名失败。
for(const pending of [false,true]){
 const f=fixture();f.attach();f.prepare();f.state.touchPending=pending;f.state.clockThrows=true;
 const steps=f.host.stop('clock-stop');const touch=steps.find(s=>s.name==='touch-maintenance-stop');
 assert.equal(f.count('touch-stop'),1,'clock throw still invokes original source stop exactly once');
 assert.equal(touch.completed,!pending);
 assert.equal(touch.reason,pending?'TouchSourceCleanupClockUnavailable':'');
 assert.equal(f.count('native-cancel'),1,'clock failure does not skip sibling native cancellation');
 assert.equal(f.env.timer.size,0,'unknown clock never starts cleanup retry');
 f.host.stop('repeat');assert.equal(f.count('touch-stop'),1);
}
{
 const f=fixture();f.attach();f.prepare();f.state.touchPending=true;
 const steps=f.host.stop('touch-pending');const touch=steps.find(s=>s.name==='touch-maintenance-stop');
 assert.equal(touch.completed,false);assert.equal(touch.reason,'Pending');
 assert.equal(f.env.timer.size,1,'only original heartbeat slot carries retired-source cleanup');
 const old=f.host.touchStopReceipt;f.state.touchPending=false;f.run(250);
 assert.equal(touch.completed,false);assert.equal(touch.reason,'Pending');
 const latest=f.host.cleanupSnapshot().find(s=>s.name==='touch-maintenance-stop');
 assert.equal(latest.completed,true);assert.equal(latest.reason,'');assert.equal(f.env.timer.size,0);
 assert.equal(f.count('touch-stop'),1,'retry does not ordinary-stop or rebuild source again');
 assert.equal(f.count('touch-stop-retry'),1);
 assert.equal(f.host.touchStopReceipt,undefined);
}
for(const limit of ['attempt','deadline']){
 const f=fixture();f.attach();f.prepare();f.state.touchPending=true;
 const steps=f.host.stop('touch-budget');const touch=steps.find(s=>s.name==='touch-maintenance-stop');
 const original=f.host.touchStopReceipt;
 if(limit==='deadline'){f.state.now=2001;f.run(250);}
 else {for(let i=0;i<4;i++)f.run(250);}
 assert.equal(touch.completed,false);assert.equal(touch.reason,'Pending');
 const latest=f.host.cleanupSnapshot().find(s=>s.name==='touch-maintenance-stop');
 assert.equal(latest.completed,false);assert.equal(latest.reason,limit==='deadline'?'TouchSourceCleanupDeadlineExceeded':'TouchSourceCleanupAttemptBudgetExceeded');
 assert.equal(f.env.timer.size,0,'finite cleanup has no live timer after cutoff');
 assert.equal(f.host.touchStopReceipt,original,'unconfirmed original resource receipt retained');
 assert.equal(f.count('touch-stop'),1);assert.equal(f.count('touch-stop-retry'),limit==='deadline'?0:4);
}
console.log('PASS original Host touch-source pending/clock/confirmation/5-attempt/2s cleanup receipts');

// timer系统边缘失败不能中断首次停源，也不能把未确认receipt写成Completed。
{
 const f=fixture({timerFaults:true});f.attach();f.prepare();f.host.markRunning();
 f.state.touchPending=true;f.state.failTimerSchedule=true;f.state.failTimerClear=true;
 const steps=f.host.stop('timer-failure'),touch=steps.find(step=>step.name==='touch-maintenance-stop');
 assert.equal(f.count('touch-stop'),1);assert.equal(f.count('native-cancel'),1);
 assert.equal(touch.completed,false);assert.equal(touch.reason,'TouchSourceCleanupTimerUnavailable');
 assert.ok(steps.some(step=>step.name==='heartbeat-stop'&&!step.completed));
 const retries=f.count('touch-stop-retry');f.env.runTimers();
 assert.equal(f.count('touch-stop-retry'),retries,'未撤掉的旧生产timer已失权，不能当清理重试');
 assert.equal(f.env.timer.size,0);assert.ok(f.host.touchStopReceipt);
}
// 原生产tick排队后发生stop，晚到tick不得抹掉现在用于清理的heartbeat句柄。
{
 const f=fixture();f.attach();f.prepare();f.host.markRunning();
 const queued=[...f.env.timer.values()].find(timer=>timer.delay===250).fn;
 f.state.touchPending=true;f.host.stop('late-production-tick');
 const cleanupTimer=f.host.heartbeat;queued();
 assert.equal(f.host.heartbeat,cleanupTimer,'旧生产tick不能擦掉清理timer句柄');
 f.state.touchPending=false;f.run(250);assert.equal(f.host.touchStopStep.completed,true);
 assert.equal(f.env.timer.size,0);
}
console.log('PASS original Host timer failures and queued production tick preserve stop receipt and sibling cleanup');

// Host与完整维护模块直接组合；Source仅提供平台清理结果边缘，receipt由生产模块真正生成。
{
 const touchApi=makePureEtsLoader({'libentry.so':{__esModule:true,default:{maintainTouchInput:()=>true}},
  '@kit.PerformanceAnalysisKit':{hilog:{warn(){}}}})('entry/src/main/ets/components/EntryTouchInputMaintenance.ets');
 const f=fixture({touchApi});f.attach();f.prepare();const scope=touchApi.captureEntryTouchInputMaintenanceScope();
 let stopped=0,retried=0,ready=false,laterStopped=0;
 const old={stopSources(){stopped++;return false;},reconcileStoppedSources(){retried++;return ready;}};
 touchApi.registerEntryTouchInputMaintenanceSource(scope,old);
 const step=f.host.stop('real-stop-receipt').find(row=>row.name==='touch-maintenance-stop');
 assert.equal(step.completed,false);assert.equal(step.reason,'Pending');assert.equal(stopped,1);
 const later=touchApi.startEntryTouchInputMaintenance();
 assert.equal(touchApi.registerEntryTouchInputMaintenanceSource(later,old),false);
 touchApi.registerEntryTouchInputMaintenanceSource(later,{stopSources(){laterStopped++;return true;},reconcileStoppedSources(){return true;}});
 f.run(250);assert.equal(step.completed,false);assert.equal(retried,1);ready=true;
 f.run(250);assert.equal(step.completed,false);assert.equal(step.reason,'Pending');
 assert.equal(f.host.cleanupSnapshot().find(row=>row.name==='touch-maintenance-stop').completed,true);
 assert.equal(retried,2);assert.equal(stopped,1);
 assert.equal(laterStopped,0);assert.equal(touchApi.captureEntryTouchInputMaintenanceScope(),later);
 touchApi.stopEntryTouchInputMaintenance(later);assert.equal(laterStopped,1);
 assert.equal(f.env.timer.size,0);
}
console.log('PASS real Host plus real maintenance receipt: original pending resource retries, later scope untouched');

// 五个相互独立的故障轴作32种组合：初停异常、首重试异常、旧timer撤销失败、
// 已排清理tick的时钟失败、清理调度失败。Host与receipt都执行原生产类，夹具只控制
// 系统边缘结果；旧生产闭包/后来scope/兄弟停源同时在场，避免孤立故障都绿而组合漏清理。
for(let mask=0;mask<32;mask++){
 const touchApi=makePureEtsLoader({'libentry.so':{__esModule:true,default:{maintainTouchInput:()=>true}},
  '@kit.PerformanceAnalysisKit':{hilog:{warn(){throw Error('controlled logging failure');}}}})
  ('entry/src/main/ets/components/EntryTouchInputMaintenance.ets');
 const f=fixture({touchApi,timerFaults:true});f.attach();f.prepare();f.host.markRunning();
 const originalScope=touchApi.captureEntryTouchInputMaintenanceScope();
 const queued=[...f.env.timer.values()].find(timer=>timer.delay===250).fn;
 let stops=0,retries=0,siblingStops=0,laterStops=0;
 const old={stopSources(){stops++;if(mask&1)throw Error('controlled first stop failure');return false;},
  reconcileStoppedSources(){retries++;if((mask&2)&&retries===1)throw Error('controlled retry failure');return retries>=2;}};
 assert.equal(touchApi.registerEntryTouchInputMaintenanceSource(originalScope,old),true);
 assert.equal(touchApi.registerEntryTouchInputMaintenanceSource(originalScope,{stopSources(){siblingStops++;return true;},
  reconcileStoppedSources(){throw Error('completed sibling must not retry');}}),true);
 f.state.failTimerClear=!!(mask&4);f.state.failTimerSchedule=!!(mask&16);
 const steps=f.host.stop('combined-fault-'+mask),step=steps.find(row=>row.name==='touch-maintenance-stop');
 assert.equal(stops,1,'mask='+mask);assert.equal(siblingStops,1,'stop/log failure cannot skip sibling, mask='+mask);
 assert.equal(f.count('native-cancel'),1);assert.equal(step.completed,false);
 const receipt=f.host.touchStopReceipt;
 const later=touchApi.startEntryTouchInputMaintenance();
 assert.equal(touchApi.registerEntryTouchInputMaintenanceSource(later,old),false,'old source cannot rebind, mask='+mask);
 assert.equal(touchApi.registerEntryTouchInputMaintenanceSource(later,{stopSources(){laterStops++;return true;},
  reconcileStoppedSources(){return true;}}),true);
 // 已经排队的旧生产tick重复到达也不能清掉现在的清理句柄；真正清理仍只借原receipt。
 const heartbeat=f.host.heartbeat;queued();queued();assert.equal(f.host.heartbeat,heartbeat);
 f.state.clockThrows=!!(mask&8);
 for(let tick=0;tick<8;tick++){
  f.state.now+=250;f.env.runTimers();await flush();
  f.host.stop('duplicate-after-tick');
  assert.equal(stops,1);assert.equal(laterStops,0);assert.ok(retries<=4);
  assert.equal(touchApi.captureEntryTouchInputMaintenanceScope(),later);
 }
 const expectedComplete=(mask&(1|2|8|16))===0;
 assert.equal(step.completed,false,'最初快照保持停止时的结果，mask='+mask);
 const latest=f.host.cleanupSnapshot().find(row=>row.name==='touch-maintenance-stop');
 assert.equal(latest.completed,expectedComplete,'real receipt final outcome, mask='+mask);
 assert.equal(f.env.timer.size,0,'no unbounded residual timer, mask='+mask);
 if(expectedComplete){assert.equal(latest.reason,'');assert.equal(f.host.touchStopReceipt,undefined);assert.equal(retries,2);}
 else{
  assert.notEqual(latest.reason,'Pending','terminal failure must be explicit, mask='+mask);
  assert.equal(f.host.touchStopReceipt,receipt,'original failure receipt retained, mask='+mask);
 }
 touchApi.stopEntryTouchInputMaintenance(later);assert.equal(laterStops,1);
}
console.log('PASS 32 actual Host/maintenance fault combinations: stop/retry/log/timer/clock with stale ticks, bounded receipts and later-scope isolation');

/**
 * 在完整生产Host上篡改对外值，核内部日志与真实清理进展；不能仅比较对象地址。
 * stop首次返回、重复stop和纯读取均覆盖，随后由原资源确认完成，旧值仍保留其时点。
 */
async function verifyCleanupSnapshots(hostSource) {
  const f=fixture({hostSource});f.attach();f.prepare();
  assert.deepEqual(f.host.cleanupSnapshot(),[]);
  f.state.touchPending=true;f.state.textStopOutcome='Pending';
  const first=f.host.stop('snapshot-origin');
  const original=first.map(step=>({...step}));
  for(const read of [()=>first,()=>f.host.stop('repeat-reason'),()=>f.host.cleanupSnapshot()]) {
    const returned=read();
    for(const step of returned){step.completed=true;step.reason='forged';step.name='forged';}
    returned.length=0;
    assert.deepEqual(f.host.cleanupSnapshot(),original,'外部返回值不能改写内部清理权威');
  }
  const pending=f.host.cleanupSnapshot();
  f.run(250);await flush();
  assert.equal(f.count('touch-stop-retry'),1);
  assert.equal(f.env.timer.size,1,'篡改完成位后，原未完成资源仍必须继续清理');
  assert.ok(f.calls.filter(row=>row[0]==='log'&&row[1].includes('input_session_end')).every(row=>
    row[1].includes('reason=snapshot-origin')&&!row[1].includes('forged')));
  f.state.touchPending=false;f.run(250);
  f.host.textInputRuntime.emitOutcome({stopOutcome:'Completed',failure:'',platformDetachResolved:true,localLeaseClosed:true});
  await flush();
  assert.equal(f.host.cleanupSnapshot().every(step=>step.completed),true);
  assert.equal(pending.find(step=>step.name==='touch-maintenance-stop').completed,false);
  assert.equal(pending.find(step=>step.name==='text-input-stop').reason,'Pending');
  assert.equal(f.count('touch-stop'),1);assert.equal(f.count('touch-stop-retry'),2);assert.equal(f.env.timer.size,0);
}
await verifyCleanupSnapshots();
// 撤回逐项复制的内存负控仍运行同一生产类；必须命中语义断言，语法/加载失败不能冒充反控。
const snapshotSource=fs.readFileSync(new URL('../entry/src/main/ets/runtime/GameSessionHost.ets',import.meta.url),'utf8');
const snapshotCopy=/return this\.cleanup\.map\([\s\S]*?\n    \}\)/;
assert.match(snapshotSource,snapshotCopy);
await assert.rejects(()=>verifyCleanupSnapshots(snapshotSource.replace(snapshotCopy,'return this.cleanup.slice()')),
  error=>error.code==='ERR_ASSERTION'&&error.message.includes('外部返回值不能改写内部清理权威'));
console.log('PASS actual Host cleanup snapshots: mutation isolation, asynchronous history, retry progress and compiled shallow-copy negative control');

/** 离线纹理资源归真实Host；前端离开不停止，真实stop和启动失败明确释放原对象。 */
{
  const f = fixture(); const lease = f.attach(); f.prepare();
  const closed = deferred(); let closes = 0;
  const original = { close() { closes++; return closed.promise; } };
  f.host.ownSessionResource(original);
  assert.throws(() => f.host.ownSessionResource({ async close() {} }), /重复认领/);
  f.host.detach(lease); assert.equal(closes, 0, '页面销毁不能结束运行纹理服务');
  const stopped = f.host.stop('texture-session-stop');
  assert.equal(closes, 1); assert.equal(stopped.find(step => step.name === 'session-resource-stop').reason, 'Pending');
  f.host.stop('repeat'); assert.equal(closes, 1);
  closed.resolve(); await flush();
  assert.equal(f.host.cleanupSnapshot().find(step => step.name === 'session-resource-stop').completed, true);
  assert.equal(stopped.find(step => step.name === 'session-resource-stop').completed, false, '旧快照不能被后续异步清理改写');
  assert.throws(() => f.host.ownSessionResource(original), /重复认领/);
}
{
  const f = fixture(); f.attach(); let closes = 0;
  f.host.ownSessionResource({ async close() { closes++; } });
  await f.host.releaseSessionResource(); await f.host.releaseSessionResource();
  assert.equal(closes, 1, '前置启动失败的统一清理只关闭原资源一次');
  f.host.stop('failed-start'); assert.equal(closes, 1);
}
console.log('PASS actual Host offline texture ownership: frontend detach, pending stop receipt, idempotence and failed-start cleanup');

/** 生产退出屏障：ACK必须晚于原资源终态，或同一个总期限；迟到回调不改超时收据。 */
for (const mode of ['late-close', 'close-reject', 'never-close', 'late-window', 'never-window', 'late-text', 'never-text', 'fast']) {
  const f = fixture({ isolated: true }); const lease = f.attach(); f.prepare(); f.host.markRunning();
  const pending = deferred(); let closes = 0;
  if (mode.includes('close')) f.host.ownSessionResource({ close() { closes++; return pending.promise; } });
  else f.host.ownSessionResource({ async close() { closes++; } });
  if (mode.includes('window')) f.state.deferredRestore = pending;
  if (mode.includes('text')) f.state.textStopOutcome = 'Pending';
  const exiting = f.host.requestExit();
  assert.equal(f.host.requestExit(), exiting); assert.equal(f.module.requestExistingGameSessionExit(), exiting);
  await flush();
  if (mode !== 'fast') assert.equal(f.count('force-exit'), 0, mode + ':平台交接完成不能抢先ACK原Pending资源');
  if (mode.startsWith('never-')) {
    assert.equal(f.env.timer.size, 1, '仅退出总期限timer，无新增轮询');
    f.state.now = 3000; f.run(3000);
  } else if (mode === 'close-reject') pending.reject(new Error('controlled close rejected'));
  else if (mode === 'late-text') f.host.textInputRuntime.emitOutcome({ stopOutcome: 'Completed', failure: '', platformDetachResolved: true, localLeaseClosed: true });
  else if (mode !== 'fast') pending.resolve();
  await exiting; await flush();
  assert.equal(f.count('force-exit'), 1); assert.equal(closes, 1); assert.equal(f.env.timer.size, 0);
  const snapshot = f.host.cleanupSnapshot();
  assert.ok(snapshot.every(step => step.reason !== 'Pending'), 'ACK前每项都有终态/明确超时原因');
  const ack = f.calls.findIndex(row => row[0] === 'force-exit');
  const flushAt = f.calls.findIndex(row => row[0] === 'log-flush');
  assert.ok(flushAt >= 0 && flushAt < ack, '最终回执flush必须先于Native ACK');
  if (mode.startsWith('never-')) {
    assert.ok(snapshot.some(step => step.reason === 'ExitCleanupDeadlineExceeded'));
    pending.resolve(); f.host.textInputRuntime.emitOutcome({ stopOutcome: 'Completed', failure: '', platformDetachResolved: true, localLeaseClosed: true });
    await flush(); assert.deepEqual(f.host.cleanupSnapshot(), snapshot, '迟到原回调不能把超时改写为Clean');
  } else if (mode === 'close-reject') assert.ok(snapshot.some(step => step.reason === 'controlled close rejected'));
  else assert.ok(snapshot.every(step => step.completed));
  f.host.setFrontendState(lease, true, 7); await f.host.requestExit();
  assert.equal(f.count('force-exit'), 1); assert.equal(f.host.active(), false); assert.equal(f.host.isEnded(), true);
}

/** stop同步耗时已消耗预算；handoff慢不能再为未完成纹理close续一个完整3秒。 */
{
  const f = fixture({ isolated: true }); f.attach(); f.prepare(); f.host.markRunning();
  const close = deferred(); f.state.handoff = deferred();
  f.host.ownSessionResource({ close() { f.state.now = 700; return close.promise; } });
  const exiting = f.host.requestExit(); await flush();
  assert.equal(f.env.timer.size, 1); assert.equal([...f.env.timer.values()][0].delay, 2300);
  f.state.now = 2000; f.state.handoff.resolve(); await flush();
  assert.equal(f.count('force-exit'), 0); assert.equal(f.env.timer.size, 1);
  assert.equal([...f.env.timer.values()][0].delay, 2300, 'handoff完成不重建或续期timer');
  f.state.now = 3000; f.run(2300); await exiting;
  assert.equal(f.count('force-exit'), 1); const terminal = f.host.cleanupSnapshot();
  close.resolve(); await flush(); assert.deepEqual(f.host.cleanupSnapshot(), terminal);
}

/** 提取真实Ability.onDestroy全文；仅替换OS/音频/桌面桥边缘，调用原Host导出的函数。 */
function destroyingGameAbility(f, { noHost = false } = {}) {
  const relative = 'entry/src/main/ets/gameability/GameAbility.ets';
  const source = fs.readFileSync(new URL('../' + relative, import.meta.url), 'utf8');
  const ast = compiler.createSourceFile(relative, source, compiler.ScriptTarget.Latest, true);
  const owner = ast.statements.find(node => node.members?.some(member => member.name?.getText(ast) === 'onDestroy'));
  const method = owner.members.find(member => member.name?.getText(ast) === 'onDestroy').getText(ast);
  const code = compiler.transpileModule('class Ability {\n' + method + '\n}\nreturn Ability;', { compilerOptions: { target: compiler.ScriptTarget.ES2020 } }).outputText;
  const bindings = { ModAudioRuntime: { detach: noop }, testNapi: f.native,
    getDesktopSystemBridge: () => ({ stop: noop }), getInputSourceRegistry: () => f.registry,
    stopGameSession: noHost ? () => false : f.module.stopGameSession,
    requestExistingGameSessionExit: noHost ? () => undefined : f.module.requestExistingGameSessionExit,
    AppLogger: { info: noop, warn: noop, flush: noop }, TAG: 'game-ability-test', LOG_DOMAIN_LAUNCH: 1,
    FRAME_RATE_FOREGROUND_SOURCE_GAME: 2 };
  const Ability = new Function(...Object.keys(bindings), code)(...Object.values(bindings));
  const ability = new Ability(); ability.isolated = true; return ability;
}

for (const mode of ['destroy-during-request', 'destroy-first', 'sync-handoff-destroy']) {
  const f = fixture({ isolated: true }); f.attach(); f.prepare(); f.host.markRunning();
  const close = deferred(); f.host.ownSessionResource({ close() { return close.promise; } });
  const ability = destroyingGameAbility(f);
  if (mode === 'sync-handoff-destroy') f.state.handoffCallback = () => ability.onDestroy();
  let exiting;
  if (mode === 'destroy-first') { ability.onDestroy(); exiting = f.host.requestExit(); }
  else { exiting = f.host.requestExit(); ability.onDestroy(); }
  ability.onDestroy(); await flush();
  assert.equal(f.count('force-exit'), 0, mode + ':销毁不能直接抢先Native ACK');
  assert.equal(f.count('return-ability'), 1); assert.equal(f.host.requestExit(), exiting);
  close.resolve(); await exiting; await flush();
  assert.equal(f.count('force-exit'), 1); assert.equal(f.env.timer.size, 0);
}
{
  const f = fixture({ isolated: true }); const ability = destroyingGameAbility(f, { noHost: true });
  ability.onDestroy(); assert.equal(f.count('force-exit'), 1, '无Host的冷启动失败保留原Native兜底');
}
for (const failure of ['log-flush', 'clock']) {
  const f = fixture({ isolated: true }); f.attach(); f.prepare(); f.host.markRunning();
  if (failure === 'log-flush') f.state.throwOn.add('log-flush'); else f.state.clockThrows = true;
  await f.host.requestExit(); await flush();
  assert.equal(f.count('force-exit'), 1); assert.equal(f.env.timer.size, 0);
  assert.ok(f.host.cleanupSnapshot().every(step => step.reason !== 'Pending'));
}
console.log('PASS real Host/Ability exit barrier: late/rejected/never close, window/text, single total deadline, flush before ACK, duplicate/reentrant destroy, late callbacks, cold fallback and clock/log faults');

/** 撤回真正生产屏障作负控；必须命中同一个ACK先后断言，语法/装载失败不能充数。 */
async function assertDeferredCloseBarrier(hostSource) {
  const f = fixture({ isolated: true, hostSource }); f.attach(); f.prepare(); f.host.markRunning();
  const close = deferred(); f.host.ownSessionResource({ close() { return close.promise; } });
  const exiting = f.host.requestExit();
  try { await flush(); assert.equal(f.count('force-exit'), 0, 'ACK不能早于原异步close终态'); }
  finally { close.resolve(); await exiting; await flush(); }
}
await assertDeferredCloseBarrier();
const exitSource = fs.readFileSync(new URL('../entry/src/main/ets/runtime/GameSessionHost.ets', import.meta.url), 'utf8');
const exitWait = 'await this.waitForExitReadiness(deadline, isolated)'; assert.ok(exitSource.includes(exitWait));
await assert.rejects(() => assertDeferredCloseBarrier(exitSource.replace(exitWait, '/* withdrawn readiness wait */')),
  error => error.code === 'ERR_ASSERTION' && error.message.includes('ACK不能早于原异步close终态'));
console.log('PASS exit readiness compiled withdrawal negative control: removing production await reproduces premature ACK');
