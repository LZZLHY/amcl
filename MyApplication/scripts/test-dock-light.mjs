/**
 * 底部栏光感宿主回归：执行真实 ETS 策略、修饰器及偏好保存方法。
 * 这里只模拟平台能力、Preferences 和属性接收器；真实视觉与旧机运行仍由 SDK／设备验证。
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { makePureEtsLoader } from './lib/load-pure-ets.mjs';
import { loadActionComponent, actionUiReceiver } from './lib/unified-actions-fixture.mjs';
import { assertExternalOutputPath } from './lib/workspace-paths.mjs';

const outputIndex = process.argv.indexOf('--output');
if (outputIndex < 0) throw new Error('请通过 --output 指定仓库外的证据目录');
const output = assertExternalOutputPath(process.argv[outputIndex + 1]);
fs.mkdirSync(output, { recursive: true });
const startedAt = new Date().toISOString();
const groups = [];
const pass = name => { groups.push(name); console.log('PASS ' + name); };
const pure = makePureEtsLoader()('commons/src/main/ets/common/DockLight.ets');
const { DockLightMode: M, normalizeDockLightMode: normalize, resolveDockLightMode: resolve } = pure;

// 损坏值与未来值不能被误解为一个可直接使用的 SDK 档位。
for (const value of ['', 'future', false, 0, null]) assert.equal(normalize(value), M.AUTO);
for (const mode of Object.values(M)) assert.equal(normalize(mode), mode);
for (const mode of [M.EXQUISITE, M.GENTLE]) {
  assert.equal(resolve(mode, true, true), mode);
  assert.equal(resolve(mode, true, false), M.SMOOTH);
  assert.equal(resolve(mode, false, false), M.AUTO);
}
assert.equal(resolve(M.OFF, false, false), M.OFF);
assert.equal(resolve(M.AUTO, true, false), M.AUTO);
pass('偏好归一、能力降级与旧系统关闭');

// 同一属性接收器依次关闭／开启／换主题，专门捕获残留背景和旧模糊。
globalThis.Color = { Transparent: 'transparent' };
globalThis.BlurStyle = { NONE: 0, COMPONENT_THICK: 5 };
globalThis.TabsCacheMode = { CACHE_BOTH_SIDE: 1 };
function materialFixture(available, immersive = true, failure = false) {
  let queries = 0;
  const hdsMaterial = {
    getSystemMaterialTypes() { queries++; if (failure) throw new Error('capability query failed'); return immersive ? [101] : [100]; },
    get MaterialType() { assert.ok(available, '旧系统访问了 HDS 枚举'); return { NONE: 0, ADAPTIVE: 100, IMMERSIVE: 101 }; },
    get MaterialLevel() { assert.ok(available, '旧系统访问了 HDS 档位'); return { ADAPTIVE: 10, EXQUISITE: 0, GENTLE: 1, SMOOTH: 2 }; }
  };
  const load = makePureEtsLoader({ commons: pure,
    '@kit.BasicServicesKit': { deviceInfo: { apiAvailable: version => { assert.equal(version, '6.1.0'); return available; } } },
    '@kit.UIDesignKit': { hdsMaterial } });
  const capability = load('entry/src/main/ets/components/DockLightMaterial.ets');
  return { ...capability, Style: load('entry/src/main/ets/components/LauncherTabsStyle.ets').LauncherTabsStyle,
    queries: () => queries };
}
function receiver(allowFloating) {
  const state = {};
  const api = {};
  for (const method of ['barBackgroundColor', 'barBackgroundBlurStyle', 'barOverlap', 'cachedMaxCount', 'barFloatingStyle']) {
    api[method] = (...args) => { if (method === 'barFloatingStyle' || method === 'cachedMaxCount') assert.ok(allowFloating);
      state[method] = args[0]; return api; };
  }
  return { state, api };
}
const modern = materialFixture(true);
const current = receiver(true);
for (const [mode, expectedLevel] of [[M.AUTO, 10], [M.EXQUISITE, 0], [M.GENTLE, 1], [M.SMOOTH, 2]]) {
  new modern.Style(12, M.OFF, '#fff').applyNormalAttribute(current.api);
  assert.equal(current.state.barFloatingStyle.systemMaterialEffect.materialType, 0);
  assert.equal(current.state.barBackgroundBlurStyle, BlurStyle.NONE);
  assert.equal(current.state.barBackgroundColor, '#fff');
  new modern.Style(12, mode, '#111').applyNormalAttribute(current.api);
  assert.equal(current.state.barBackgroundColor, Color.Transparent);
  assert.equal(current.state.barBackgroundBlurStyle, BlurStyle.NONE);
  assert.deepEqual(current.state.barFloatingStyle.systemMaterialEffect, { materialType: 100, materialLevel: expectedLevel });
  assert.equal(current.state.barFloatingStyle.barBottomMargin, 24);
}
new modern.Style(28, M.OFF, '#111').applyNormalAttribute(current.api);
assert.equal(current.state.barBackgroundColor, '#111');
assert.equal(current.state.barFloatingStyle.barBottomMargin, 36);
// 复用同一属性接收器旋转再转回，避免系统浮栏留在横屏边距。
new modern.Style(28, M.AUTO, '#fff', false, true).applyNormalAttribute(current.api);
assert.equal(current.state.barFloatingStyle.barBottomMargin, 20);
assert.equal(current.state.barFloatingStyle.systemMaterialEffect.materialType, 100);
new modern.Style(28, M.AUTO, '#fff', false, false).applyNormalAttribute(current.api);
assert.equal(current.state.barFloatingStyle.barBottomMargin, 36);
// 同一套系统栏在首页、观景和业务页之间往返。任何方向都只透明化蒙层，不覆盖材质和宽度。
for(const mode of [M.AUTO,M.EXQUISITE,M.GENTLE,M.SMOOTH,M.OFF]) {
  for (const color of ['#fff','#191919']) {
    new modern.Style(28,mode,color,false,true).applyNormalAttribute(current.api);
    const normal=current.state.barFloatingStyle;
    assert.deepEqual(normal.gradientMask,{maskColor:Color.Transparent});
    assert.equal(normal.barWidth,undefined);
    new modern.Style(28,mode,color,false,true,true,192).applyNormalAttribute(current.api);
    const home=current.state.barFloatingStyle;
    assert.deepEqual(home,{...normal,gradientMask:{maskColor:Color.Transparent},
      barWidth:{smallWidth:192,mediumWidth:192,largeWidth:192}});
    assert.equal(current.state.barBackgroundColor,mode===M.OFF ? color : Color.Transparent);
    new modern.Style(28,mode,color,true,true,true,192).applyNormalAttribute(current.api);
    assert.equal(current.state.barFloatingStyle,undefined);
    new modern.Style(28,mode,color,false,false,true).applyNormalAttribute(current.api);
    assert.deepEqual(current.state.barFloatingStyle,{...normal,barBottomMargin:36,gradientMask:{maskColor:Color.Transparent}});
    new modern.Style(28,mode,color,false,true,false,192).applyNormalAttribute(current.api);
    assert.deepEqual(current.state.barFloatingStyle,normal);
    new modern.Style(28,mode,color,false,false,false).applyNormalAttribute(current.api);
    assert.deepEqual(current.state.barFloatingStyle,{...normal,barBottomMargin:36});
  }
}
pass('所有页签和方向只透明化背板渐变，保留系统材质、关闭档、观景与首页独占宽度');
const legacy = materialFixture(false), old = receiver(false);
const oldCapabilities = legacy.readDockLightCapabilities();
assert.equal(oldCapabilities.floatingSupported, false);
new legacy.Style(28,M.AUTO,'#fff',false,true,true,192).applyNormalAttribute(old.api);
assert.equal(old.state.barFloatingStyle,undefined);
assert.equal(legacy.queries(), 0);
new legacy.Style(12, M.AUTO, '#fff').applyNormalAttribute(old.api);
assert.equal(old.state.barBackgroundBlurStyle, BlurStyle.COMPONENT_THICK);
new legacy.Style(12, M.OFF, '#fff').applyNormalAttribute(old.api);
assert.equal(old.state.barBackgroundBlurStyle, BlurStyle.NONE);
assert.equal(old.state.barOverlap, true);
const unavailable = materialFixture(true, false), caps = unavailable.readDockLightCapabilities();
assert.equal(caps.immersiveSupported, false);
assert.match(unavailable.dockLightStatus(M.EXQUISITE, caps), /使用流畅/);
const broken = materialFixture(true, false, true), brokenCaps = broken.readDockLightCapabilities();
assert.equal(brokenCaps.queryFailed, true);
assert.match(broken.dockLightStatus(M.GENTLE, brokenCaps), /无法确认/);
pass('新旧系统属性切换、主题背景复位和能力查询失败');

// 运行实际主页面的控制器接线及箭头、拦截层 Builder。仅替换原生窗口、动画及 ArkUI 绘制。
const ui=actionUiReceiver(), listeners=new Map(), transitions=[];
const basic={deviceInfo:{apiAvailable:version=>version==='6.1.0'}};
const ark={window:{AvoidAreaType:{TYPE_KEYBOARD:4}},uiObserver:{ScrollEventType:{SCROLL_START:0,SCROLL_STOP:1}}};
const design={HdsAnimationMode:{SCROLL_ANIMATION:'scroll',CLICK_ANIMATION:'click'}};
const behavior=makePureEtsLoader({'@kit.BasicServicesKit':basic,'@kit.UIDesignKit':design,'@kit.ArkUI':ark})(
  'entry/src/main/ets/components/LauncherDockBehavior.ets');
const shore=makePureEtsLoader()('entry/src/main/ets/components/shore/ShorePolicy.ets');
const bridge={on(event,...args) {
  assert.ok(!listeners.has(event),'重复订阅 '+event); listeners.set(event,args);
},off(event,callback) {
  assert.equal(listeners.get(event)?.at(-1),callback,'只撤销当前实例回调');listeners.delete(event);
},getWindowAvoidArea:()=>({bottomRect:{height:0}}),getUIContext:()=>({getUIObserver:()=>bridge})};
// 真实折线和透明热区使用原生转场。记录转场链以区分收拢、展开和系统关闭动画三条路径。
const effect=(kind,value)=>({kind,value,combined:[],combine(other){this.combined.push(other);return this;},
  animation(options){this.options=options;return this;}});
const TransitionEffect={IDENTITY:{},scale:p=>effect('scale',p),opacity:p=>effect('opacity',p),
  translate:p=>effect('translate',p),asymmetric:(enter,leave)=>({enter,leave})};
const Host=loadActionComponent('entry/src/main/ets/pages/Index.ets','Index',{
  methods:['syncDock_','readyForNotice_','DockHandle_','DockUnderlay_','phoneLandscape_','dockHandleEffect_'],render:true,
  globals:{...ui.globals,Color:globalThis.Color,TransitionEffect,Polyline:ui.globals.Image,
    LineCapStyle:{Round:1},LineJoinStyle:{Round:1},Curve:{EaseIn:'in',EaseOut:'out'}},dependencies:{
    '../runtime/GameSessionHost':{existingGameSessionHost:()=>undefined},
    '../components/shore/ShorePolicy':shore,'../components/LauncherDockBehavior':behavior,
    '@kit.BasicServicesKit':basic,commons:{AppIconName:{ChevronUp:'up'},DeviceForm:{PHONE:'phone'}},
    '../components/AppRoundIconButton':{AppRoundIconButton:ui.globals.AppRoundIconButton}}});
const host=new Host(), idle=()=>listeners.get('noInteractionDetected')?.at(-1);
const nativeTabs={applyHideAnimation:mode=>transitions.push('hide-'+mode),applyShowAnimation:mode=>transitions.push('show-'+mode)};
Object.assign(host,{startupAlive_:true,startupFinished_:true,startupRouteVisible_:true,downloadHostVisible_:true,
  // 本组保留真实首页可见性计算，只观察导航栏。没有消息服务的前台工作租约。
  launcherWorkVisible_:false,remoteTimer_:-1,remoteBanner_:null,launcherWorkForeground_:true,updateDialogCtrl_:null,launcherWindow_:bridge,tabController:nativeTabs,
  currentTab:1,isLandscape:true,deviceForm:'phone',fabViewportWidth:840,fabViewportHeight:390,bottomSafeHeight:22,
  immersiveLight:{collapseOnScroll:false,autoHide:false,autoHideSeconds:10},theme:{},dockCollapsed_:false,
  settingsCovered_:false,downloadCovered_:false,startupReduced_:true});
const layout=()=>{ui.clear();host.DockUnderlay_();host.DockHandle_();return {
  underlay:ui.records.some(r=>r.modifiers.id?.[0]==='launcher-dock-underlay'),
  handle:ui.records.find(r=>r.modifiers.id?.[0]==='launcher-dock-expand')?.modifiers}};
host.syncDock_();assert.equal(host.dockBehavior_,undefined);
assert.deepEqual(layout(),{underlay:true,handle:undefined});
host.immersiveLight.collapseOnScroll=true;host.syncDock_();
const behaviorOwner=host.dockBehavior_;
behaviorOwner.browsed(1);behaviorOwner.browsed(1);
assert.deepEqual(transitions,['hide-scroll']);assert.equal(layout().underlay,false);
const handle=layout().handle;
assert.equal(handle.accessibilityText[0],'展开底部导航栏');
assert.equal(handle.backgroundColor[0],Color.Transparent);
assert.equal(handle.transition[0],TransitionEffect.IDENTITY);
assert.ok(handle.height[0]>=44);
assert.deepEqual(ui.records.find(r=>r.modifiers.points).modifiers.points[0],[[2,11],[12,3],[22,11]]);
assert.equal(ui.records.find(r=>r.type==='Button').args[0].stateEffect,false);
host.startupReduced_=false;
const transition=host.dockHandleEffect_();
assert.ok(transition.enter.value.y<.2 && transition.enter.value.x>1 && transition.leave.value.y<.2);
assert.ok(transition.enter.options.duration>transition.leave.options.duration);
host.startupReduced_=true;
// 真实平板上混用两套动效会留下位移。点击和自动恢复都必须使用与隐藏相同的模式。
handle.onClick[0](); assert.deepEqual(transitions,['hide-scroll','show-scroll']);
assert.deepEqual(layout(),{underlay:true,handle:undefined});
behaviorOwner.browsed(1);host.isLandscape=false;host.syncDock_();behaviorOwner.browsed(1);
assert.equal(host.dockCollapsed_,false);assert.equal(listeners.size,0);
// 页签切换期间，原页已排队的浏览回调不能替另一页收起新展开的底栏。
host.currentTab=2;host.isLandscape=true;host.syncDock_();behaviorOwner.browsed(1);assert.equal(host.dockCollapsed_,false);
behaviorOwner.browsed(2);assert.equal(host.dockCollapsed_,true);
layout().handle.onClick[0]();assert.equal(host.dockCollapsed_,false);
host.settingsCovered_=true;host.syncDock_();behaviorOwner.browsed(2);assert.equal(host.dockCollapsed_,false);
host.settingsCovered_=false;host.syncDock_();behaviorOwner.browsed(2);assert.equal(host.dockCollapsed_,true);
host.currentTab=1;host.syncDock_();behaviorOwner.browsed(2);assert.equal(host.dockCollapsed_,false);
host.currentTab=0;host.syncDock_();behaviorOwner.browsed(0);assert.equal(host.dockCollapsed_,false);
host.currentTab=2;host.syncDock_();behaviorOwner.browsed(2);
host.isLandscape=false;host.syncDock_();behaviorOwner.browsed(2);assert.equal(host.dockCollapsed_,false);
host.isLandscape=true;host.immersiveLight.collapseOnScroll=false;host.syncDock_();
behaviorOwner.browsed(2);assert.equal(host.dockCollapsed_,false);
host.immersiveLight.collapseOnScroll=true;host.syncDock_();
pass('横屏允许下载和设置主动收起，首页、竖屏、关闭偏好与跨页迟到请求无效');
host.immersiveLight.autoHide=true;host.syncDock_();
assert.equal(listeners.get('noInteractionDetected')[0],10);
const oldTimeout=idle();host.syncDock_();assert.equal(idle(),oldTimeout,'无关刷新不能续期');
globalThis.TouchType={Down:0,Up:1,Move:2,Cancel:3};
behaviorOwner.touch({type:0});oldTimeout();assert.equal(idle(),undefined);assert.equal(host.dockCollapsed_,false);
behaviorOwner.touch({type:1,touches:[{id:5},{id:3}],changedTouches:[{id:5}]});assert.equal(idle(),undefined);
behaviorOwner.touch({type:1,touches:[{id:3}],changedTouches:[{id:3}]});assert.ok(idle());
const beforeScroll=idle(),scroll=listeners.get('scrollEvent')[0];
scroll({scrollEvent:0,uniqueId:3});scroll({scrollEvent:0,uniqueId:5});beforeScroll();assert.equal(host.dockCollapsed_,false);
scroll({scrollEvent:1,uniqueId:3});assert.equal(idle(),undefined);
scroll({scrollEvent:1,uniqueId:5});assert.ok(idle());
const beforeDialog=idle();behaviorOwner.dialog(true);behaviorOwner.dialog(true);
behaviorOwner.dialog(false);beforeDialog();assert.equal(idle(),undefined);assert.equal(host.dockCollapsed_,false);
behaviorOwner.dialog(false);assert.ok(idle());
const beforeKeyboard=idle();listeners.get('avoidAreaChange')[0]({type:4,area:{bottomRect:{height:120}}});
beforeKeyboard();assert.equal(idle(),undefined);
listeners.get('avoidAreaChange')[0]({type:4,area:{bottomRect:{height:0}}});assert.ok(idle());
for (const field of ['showSettingsSheet','showTasksSheet','showPrivacy','showVersionManager','shoreWatch_','launchDispatching_']) {
  const attr=field==='showSettingsSheet'?'settingsCovered_':field, stale=idle();
  host[attr]=true;host.syncDock_();assert.equal(listeners.size,0);stale();assert.equal(host.dockCollapsed_,false);
  host[attr]=false;host.syncDock_();assert.ok(idle());
}
const priorPage=idle();host.currentTab=0;host.syncDock_();priorPage();assert.equal(host.dockCollapsed_,false);
idle()();assert.equal(host.dockCollapsed_,true);assert.equal(listeners.size,0);
layout().handle.onClick[0]();assert.ok(idle());oldTimeout();assert.equal(host.dockCollapsed_,false);
const beforeDelay=idle();host.immersiveLight.autoHideSeconds=30;host.syncDock_();beforeDelay();
assert.equal(listeners.get('noInteractionDetected')[0],30);idle()();assert.equal(host.dockCollapsed_,true);
host.shoreWatch_=true;host.syncDock_();assert.equal(layout().handle,undefined);assert.equal(listeners.size,0);
host.shoreWatch_=false;host.syncDock_();const beforePause=idle();
host.launcherWorkForeground_=false;host.syncDock_();beforePause();assert.equal(listeners.size,0);
host.launcherWorkForeground_=true;host.syncDock_();idle()();assert.equal(host.dockCollapsed_,true);
host.immersiveLight.autoHide=false;host.syncDock_();assert.equal(host.dockCollapsed_,false);
host.currentTab=1;host.syncDock_();behaviorOwner.browsed(1);assert.equal(host.dockCollapsed_,true);
host.immersiveLight.collapseOnScroll=false;host.syncDock_();assert.equal(host.dockCollapsed_,false);
host.immersiveLight.autoHide=true;host.syncDock_();const retired=idle();behaviorOwner.dispose();retired();
for (let i=0;i<transitions.length;i+=2) assert.deepEqual(transitions.slice(i,i+2),['hide-scroll','show-scroll']);
assert.equal(listeners.size,0);assert.equal(host.dockCollapsed_,false);
pass('原生收展、箭头与触控隔离、方向切换、多指、输入法、前后台及过期回调');

// 窗口服务不可用时只允许一个可撤销计时器。退订后的旧回调与键盘事件不能跨代收起。
const savedTimeout=globalThis.setTimeout, savedClear=globalThis.clearTimeout, timers=new Map();
let serial=0, fallbackShown=true;
try {
  globalThis.setTimeout=(fn,delay)=>{assert.equal(delay,15000);timers.set(++serial,fn);return serial;};
  globalThis.clearTimeout=id=>timers.delete(id);
  const local=new behavior.LauncherDockBehavior(nativeTabs,null,collapsed=>{fallbackShown=!collapsed;},true);
  const pref={collapseOnScroll:true,autoHide:true,autoHideSeconds:15};
  local.sync(pref,1,true,true,false);
  const pending=timers.get(serial);local.key();assert.equal(timers.size,1);
  pending();assert.equal(fallbackShown,true);
  local.touch({type:0});assert.equal(timers.size,0);
  local.touch({type:3});assert.equal(timers.size,1);
  timers.get(serial)();assert.equal(fallbackShown,false);assert.equal(timers.size,0);
  local.sync(pref,1,true,true,true);local.expand();assert.equal(fallbackShown,true);assert.equal(timers.size,0);
  local.sync(pref,1,true,true,false);assert.equal(timers.size,1);
  const late=timers.get(serial);local.dispose();late();assert.equal(timers.size,0);assert.equal(fallbackShown,true);
} finally { globalThis.setTimeout=savedTimeout;globalThis.clearTimeout=savedClear; }
pass('窗口监听降级、显式展开优先、按键续期、取消与销毁');

// 正常动画时，旧栏离开之前不能出现箭头。取消过的定时器即使迟到也不可影响下一次收起。
try {
  const published=[], native=[];
  globalThis.setTimeout=(fn,delay)=>{assert.equal(delay,360);timers.set(++serial,fn);return serial;};
  globalThis.clearTimeout=id=>timers.delete(id);
  const local=new behavior.LauncherDockBehavior({applyHideAnimation:m=>native.push('hide-'+m),
    applyShowAnimation:m=>native.push('show-'+m)},null,flag=>published.push(flag));
  const pref={collapseOnScroll:true,autoHide:false,autoHideSeconds:10};
  local.sync(pref,1,true,true,false);local.browsed(1);local.browsed(1);
  assert.deepEqual(published,[]);assert.equal(timers.size,1);
  const stale=timers.get(serial);
  local.sync(pref,0,true,true,false);assert.equal(timers.size,0);
  local.sync(pref,2,true,true,false);local.browsed(2);stale();assert.deepEqual(published,[false]);
  const settle=timers.get(serial);timers.delete(serial);settle();assert.deepEqual(published,[false,true]);
  local.expand();local.expand();assert.deepEqual(published,[false,true,false]);
  assert.deepEqual(native,['hide-scroll','show-scroll','hide-scroll','show-scroll']);
  local.browsed(2);const late=timers.get(serial);local.dispose();late();
  assert.equal(timers.size,0);assert.deepEqual(published,[false,true,false]);
} finally { globalThis.setTimeout=savedTimeout;globalThis.clearTimeout=savedClear; }
pass('原生收起时不提前挂载箭头，换页、重复触发和退场可撤销交接');

// 模拟磁盘与缓存分离：只有 flush 确认才算保存；失败时验证单键回滚与重启读取。
const cache = new Map(), disk = new Map();
let nextFlush, failPut = false, gameProcess = false;
const store = {
  getSync: (key, fallback) => cache.has(key) ? cache.get(key) : fallback,
  async put(key, value) { cache.set(key, value); if (failPut) { failPut = false; throw new Error('put failed'); } },
  putSync: (key, value) => cache.set(key, value),
  async flush() { const pending = nextFlush; nextFlush = undefined; if (pending) await pending;
    for (const [key, value] of cache) disk.set(key, value); }
};
const dependencies = { ...pure, ProcessPreferences: { open: () => store, isGameProcess: () => gameProcess }, formatError: String };
const PreferenceManager = makePureEtsLoader({ commons: dependencies,
  '@kit.PerformanceAnalysisKit': { hilog: { warn() {} } } })('feature_system/src/main/ets/PreferenceManager.ets').PreferenceManager;
const manager = new PreferenceManager({ preferencesDir: '/light-test' });
assert.equal(manager.dockLightMode, M.AUTO);
let confirm;
nextFlush = new Promise(resolve => { confirm = resolve; });
let saved = false;
const writing = manager.saveDockLightMode(M.EXQUISITE).then(() => { saved = true; });
await Promise.resolve(); await Promise.resolve();
assert.equal(saved, false);
assert.equal(manager.dockLightMode, M.AUTO, '页面在保存途中重读，不得发布尚未确认的缓存');
assert.equal(disk.has('dockLightMode'), false);
confirm(); await writing;
assert.equal(disk.get('dockLightMode'), M.EXQUISITE);
assert.equal(new PreferenceManager({ preferencesDir: '/light-test' }).dockLightMode, M.EXQUISITE);
nextFlush = Promise.reject(new Error('flush failed'));
await assert.rejects(manager.saveDockLightMode(M.OFF), /flush failed/);
assert.equal(cache.get('dockLightMode'), M.EXQUISITE);
assert.equal(disk.get('dockLightMode'), M.EXQUISITE);
failPut = true;
await assert.rejects(manager.saveDockLightMode(M.GENTLE), /put failed/);
assert.equal(cache.get('dockLightMode'), M.EXQUISITE);
gameProcess = true;
await assert.rejects(manager.saveDockLightMode(M.OFF), /不可保存/);
gameProcess = false;
await assert.rejects(manager.saveDockLightMode('future'), /无效/);
manager.saveAll({ themeMode: 2, mcVersion: '1.20.4', useNewWindow: false, versionIsolation: true, mcXmx: 2048, jdkVersion: '17' });
await Promise.resolve();
assert.equal(disk.get('dockLightMode'), M.EXQUISITE, '旧批量快照覆盖了新独立偏好');
cache.set('dockLightMode', 'future');
assert.equal(manager.dockLightMode, M.AUTO);
pass('持久化确认、失败回滚、进程边界与批量保存隔离');

fs.writeFileSync(path.join(output, 'result.json'), JSON.stringify({ status: 'passed', startedAt,
  finishedAt: new Date().toISOString(), groups }, null, 2) + '\n');
