/**
 * 沉浸光感整组配置与五处标题宿主回归。
 * 执行生产ETS的迁移、保存、策略、标题options和设置事件方法，仅隔离平台存储与UI声明。
 * 不执行像素绘制；实际DSL、SDK兼容转换和HAP由正常构建验证，真机视觉另验。
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { createHash } from 'node:crypto';
import { makePureEtsLoader } from './lib/load-pure-ets.mjs';
import { PROJECT_ROOT, assertExternalOutputPath, resolveWorkspacePath } from './lib/workspace-paths.mjs';
import { verifySkillCases } from './lib/skill-business-check.mjs';
import { loadActionComponent, actionUiReceiver } from './lib/unified-actions-fixture.mjs';

const index = process.argv.indexOf('--output');
const output = assertExternalOutputPath(index < 0 ? resolveWorkspacePath('run','immersive-light') : process.argv[index + 1]);
fs.mkdirSync(output, { recursive: true });
const startedAt = new Date().toISOString(), passed = [];
const pass = name => { passed.push(name); console.log('PASS ' + name); };
const sourcePaths = ['commons/src/main/ets/common/DockLight.ets', 'commons/src/main/ets/common/ImmersiveLight.ets',
  'feature_system/src/main/ets/PreferenceManager.ets', 'entry/src/main/ets/components/ImmersiveLightRuntime.ets',
  'entry/src/main/ets/components/ImmersiveTitleScaffold.ets', 'entry/src/main/ets/components/ImmersiveLightSettings.ets',
  'entry/src/main/ets/pages/tabs/SettingsTab.ets', 'entry/src/main/ets/pages/Index.ets',
  'entry/src/main/ets/launcherskill/ConfirmedSettings.ets', 'entry/src/main/ets/pages/tabs/SettingsCatalog.ets'];
const sourceHashes = () => Object.fromEntries(sourcePaths.map(file => [file,
  createHash('sha256').update(fs.readFileSync(path.join(PROJECT_ROOT, file))).digest('hex')]));
const initialHashes = sourceHashes();
// 设置宿主新增真实设备枚举及高度缺省；仅硬件查询与系统日志由宿主隔离。
const load = makePureEtsLoader({ '@ohos.deviceInfo': {}, '@ohos.display': {},
  '@kit.PerformanceAnalysisKit': { hilog: { info() {}, warn() {}, error() {} } } });
// 图标查找继续执行生产目录，只有系统资源解析是宿主边界；新标题共享依赖不能用空枚举掩盖。
globalThis.$r = value => value;
const common = { ...load('commons/src/main/ets/common/DockLight.ets'), ...load('commons/src/main/ets/common/ImmersiveLight.ets'),
  ...load('commons/src/main/ets/common/IconCatalog.ets') };
const { DockLightMode: M, ImmersiveLightModule: Module, ImmersiveLightPreferences: Preferences,
  migrateImmersiveLightPreferences: migrate, copyImmersiveLightPreferences: copy,
  encodeImmersiveLightPreferences: encode, decodeImmersiveLightPreferences: decode,
  resolveImmersiveLightMode: resolve } = common;

// 缺失新键的五档迁移保持旧效果范围，未知新记录不得复活旧偏好或打开新模块。
for (const mode of Object.values(M)) {
  const result = migrate(mode);
  assert.equal(result.enabled, mode !== M.OFF);
  assert.equal(result.navigationMode, mode === M.OFF ? M.AUTO : mode);
  assert.equal(result.bottomBar, true); assert.equal(result.titleButtons, false);
  assert.equal(result.collapseOnScroll,true); assert.equal(result.autoHide,false);
}
for (const raw of ['', '{}', 'null', '{"version":2}', '{"version":1,"enabled":true,"navigationMode":"off","bottomBar":true,"titleButtons":true}']) {
  assert.equal(decode(raw).enabled, false);
  assert.equal(decode(raw).collapseOnScroll,false,'损坏或不认识的配置仍使用安全常驻状态');
}
const selected = new Preferences(); selected.titleButtons = true; selected.navigationMode = M.EXQUISITE;
const originalV1 = '{"version":1,"enabled":true,"navigationMode":"exquisite","bottomBar":true,"titleButtons":true}';
assert.equal(new Preferences().collapseOnScroll,true,'未设置时默认横屏上滑收起');
assert.deepEqual(decode(originalV1), selected, '旧记录补上默认的横屏收起，材质、模块和定时隐藏不受影响');
assert.equal(decode(encode({ ...selected,collapseOnScroll:false })).collapseOnScroll,false,'显式关闭不能被默认值覆盖');
for (const fields of [{autoHideSeconds:0},{autoHideSeconds:'10'},{autoHideSeconds:12},
  {collapseOnScroll:1},{autoHide:null}]) {
  assert.throws(() => encode({...selected,...fields}), /无效/);
  assert.equal(decode(JSON.stringify({...selected,...fields})).autoHide,false);
}
assert.deepEqual(decode(encode(selected)), selected);
const disabled = copy(selected); disabled.enabled = false;
assert.equal(resolve(disabled, Module.BOTTOM_BAR, true, true), M.OFF);
assert.equal(resolve(disabled, Module.TITLE_BUTTONS, true, true), M.OFF);
assert.equal(disabled.titleButtons, true); assert.equal(disabled.navigationMode, M.EXQUISITE);
disabled.enabled = true;
assert.equal(resolve(disabled, Module.TITLE_BUTTONS, true, false), M.SMOOTH);
assert.equal(resolve(disabled, Module.TITLE_BUTTONS, false, false), M.OFF);
assert.equal(resolve(disabled, Module.BOTTOM_BAR, false, false), M.AUTO);
disabled.bottomBar = false;
assert.equal(resolve(disabled, Module.BOTTOM_BAR, true, true), M.OFF);
assert.equal(resolve(disabled, Module.TITLE_BUTTONS, true, true), M.EXQUISITE);
pass('五档迁移、损坏记录、安全缺省与总开关/模块/能力优先级');

// 缓存与磁盘分离，flush可延迟或失败；同目录不同manager必须共享确认屏障与队列。
const key = 'immersiveLightPreferences', stores = new Map();
let game = false;
function storage(directory = '/light-controls') {
  if (stores.has(directory)) return stores.get(directory);
  const cache = new Map([['dockLightMode', M.GENTLE]]), disk = new Map(cache), steps = [];
  const api = { getSync: (name, fallback) => cache.has(name) ? cache.get(name) : fallback,
    async put(name, value) { cache.set(name, value); }, putSync: (name, value) => cache.set(name, value),
    deleteSync: name => cache.delete(name),
    async flush() { const snapshot = new Map(cache), step = steps.shift(); if (step) await step(); disk.clear();
      for (const [name, value] of snapshot) disk.set(name, value); } };
  const result = { api, cache, disk, steps }; stores.set(directory, result); return result;
}
const commons = { ...common, ProcessPreferences: { open: context => storage(context.preferencesDir).api,
  isGameProcess: () => game }, formatError: String };
const PreferenceManager = makePureEtsLoader({ commons,
  '@kit.PerformanceAnalysisKit': { hilog: { warn() {} } } })('feature_system/src/main/ets/PreferenceManager.ets').PreferenceManager;
const context = { preferencesDir: '/light-controls' }, a = new PreferenceManager(context), b = new PreferenceManager(context);
const data = storage();
assert.equal(a.immersiveLightPreferences.navigationMode, M.GENTLE);
assert.equal(a.immersiveLightPreferences.collapseOnScroll,true);
assert.equal(a.strictImmersiveLight().collapseOnScroll,true);
assert.equal(data.cache.has(key), false, '读取迁移不应提前标记新记录已保存');
let release;
data.steps.push(() => new Promise(resolve => { release = resolve; }));
const first = copy(selected), second = copy(selected); second.enabled = false;
const writing = a.saveImmersiveLightPreferences(first);
await Promise.resolve(); await Promise.resolve();
assert.equal(decode(data.cache.get(key)).titleButtons, true);
assert.equal(b.immersiveLightPreferences.titleButtons, false, '新manager不能读到在途配置');
assert.equal(data.disk.has(key), false);
const queued = b.saveImmersiveLightPreferences(second); second.titleButtons = false;
release(); await writing; await queued;
assert.equal(a.immersiveLightPreferences.enabled, false);
assert.equal(a.immersiveLightPreferences.titleButtons, true, '排队请求应在调用时复制，而非消费迟到修改');
assert.deepEqual(new PreferenceManager(context).immersiveLightPreferences, decode(data.disk.get(key)));
data.steps.push(async () => { throw new Error('flush rejected'); });
await assert.rejects(a.saveImmersiveLightPreferences(first), /flush rejected/);
assert.equal(b.immersiveLightPreferences.enabled, false);
const old = decode(data.disk.get(key));
data.steps.push(async () => { throw new Error('write outcome unknown'); }, async () => { throw new Error('rollback unknown'); });
await assert.rejects(a.saveImmersiveLightPreferences(first), /回滚尚未确认/);
assert.deepEqual(b.immersiveLightPreferences, old);
await b.saveImmersiveLightPreferences(first);
assert.equal(a.immersiveLightPreferences.enabled, true);
const absentContext = { preferencesDir: '/light-first-failure' }, absentStore = storage(absentContext.preferencesDir);
absentStore.steps.push(async () => { throw new Error('first flush failure'); });
await assert.rejects(new PreferenceManager(absentContext).saveImmersiveLightPreferences(first), /first flush failure/);
assert.equal(absentStore.cache.has(key), false); assert.equal(absentStore.disk.has(key), false);
data.cache.set(key, '{"version":2}');
assert.equal(a.immersiveLightPreferences.enabled, false, '损坏/未来新记录不再迁移旧键');
game = true; await assert.rejects(a.saveImmersiveLightPreferences(first), /当前进程/); game = false;
const bad = copy(first); bad.navigationMode = M.OFF;
assert.throws(() => a.saveImmersiveLightPreferences(bad), /无效/);
pass('跨manager在途读取、整组串行保存、首写/普通失败、未知回滚重试与不可变请求');

// 执行生产runtime，只替代固定设备能力；同一配置的进度刷新不重复探测或通知。
let supportReads = 0, published = 0;
const appValues = new Map();
globalThis.AppStorage = { get: name => appValues.get(name), has: name => appValues.has(name),
  setOrCreate(name, value) { published++; appValues.set(name, value); } };
const runtime = makePureEtsLoader({ commons: common, feature_system: { PreferenceManager },
  './DockLightMaterial': { readDockLightCapabilities: () => { supportReads++; return { floatingSupported: true, immersiveSupported: false, queryFailed: false }; },
    dockLightStatus: () => '系统适配效果' } })('entry/src/main/ets/components/ImmersiveLightRuntime.ets');
assert.equal(runtime.effectiveTitleLightMode(''), M.OFF);
runtime.publishImmersiveLightPreferences(first); runtime.publishImmersiveLightPreferences(first);
assert.equal(published, 1);
for (let iteration = 0; iteration < 50; iteration++) assert.equal(runtime.effectiveTitleLightMode(encode(first)), M.SMOOTH);
assert.equal(supportReads, 1);
assert.equal(runtime.effectiveBottomLightMode(disabled), M.OFF);
pass('运行时只发布确认配置、能力/解码复用及模块隔离');

/** 提取生产组件非DSL方法；属性装饰器和绘制Builder由真实SDK检查，不模拟成视觉证明。 */
function component(relative, name, dependencies, globals = {}) {
  return loadActionComponent(relative, name, { dependencies, globals });
}
const colors = { Transparent: 'transparent' }, theme = { textPrimary: '#111', textSecondary: '#666', bgCard: '#fff' };
for (const available of [false, true]) {
  let back = 0, close = 0, external = 0;
  const design = { IconStyleMode: { SMALL: 100 }, get TitleSize() { assert.ok(available); return { TITLE_S: 0, TITLE_ML: 1 }; },
    get hdsMaterial() { assert.ok(available); return {
    MaterialType: { NONE: 0, ADAPTIVE: 100 }, MaterialLevel: { ADAPTIVE: 10, EXQUISITE: 0, GENTLE: 1, SMOOTH: 2 } }; } };
  const Header = component('entry/src/main/ets/components/ImmersiveTitleScaffold.ets', 'ImmersiveTitleScaffold', {
    commons: common, './AppRoundIconButton': {}, './AppTitleAction': {},
    '@kit.BasicServicesKit': { deviceInfo: { apiAvailable: version => { assert.equal(version, '6.1.0'); return available; } } },
    '@kit.UIDesignKit': design, './ImmersiveLightRuntime': runtime,
    '@kit.ArkUI': { LengthMetrics: { vp: value => ({ value, unit: 'vp' }) } } }, { Color: colors, $r: value => value });
  const view = new Header(); view.theme = theme; view.surfaceColor = '#f1f3f5'; view.onBack = () => back++;
  view.getUIContext = () => ({ getHostContext: () => undefined }); view.aboutToAppear();
  view.onClose = () => close++; view.onExternal = () => external++; view.showExternal = true;
  view.rawConfig = encode(first);
  const options = view.nativeTitleOptions_();
  assert.equal(options.content.backIcon.icon, 'sys.symbol.chevron_left');
  options.content.backIcon.action(); options.content.menu.value[0].content.action();
  assert.equal(back, 1); assert.equal(external, 1);
  if (available) { assert.equal(options.style.systemMaterialEffect.materialType, 100); assert.equal(options.style.systemMaterialEffect.materialLevel, 2);
    assert.equal(options.style.originalStyle.backgroundStyle.backgroundColor, '#f1f3f5'); }
  else assert.equal(options.style, undefined);
  view.emphasizedTitle = true;
  const emphasized = view.nativeTitleOptions_();
  assert.equal(emphasized.content.title.mainTitleSize, available ? 1 : undefined,
    '增强标题只触达已有 API23 保护内的原生离散字号');
  view.emphasizedTitle = false;
  view.modal = true; view.menuItems_().find(item => item.content.componentId === view.closeId).content.action(); assert.equal(close, 1);
  view.modal = false; view.showExternal = false; assert.deepEqual(view.menuItems_(), []);
  view.rawConfig = encode({ ...first, enabled: false });
  const offOptions = view.nativeTitleOptions_();
  if (available) { assert.equal(offOptions.style.systemMaterialEffect.materialType, 0); assert.equal(offOptions.style.originalStyle.contentStyle.backIconStyle.backgroundColor, '#fff'); }
}
pass('生产标题options的返回/关闭/外跳、隐藏外跳、旧系统无新材质及关闭背景');

const Settings = component('entry/src/main/ets/components/ImmersiveLightSettings.ets', 'ImmersiveLightSettings', { commons: common });
const settings = new Settings(); settings.preferences = first; settings.hasPresets = true;
const requests = []; settings.onChange = next => requests.push(next);
settings.requestEnabled_(false); assert.equal(first.enabled, true); assert.equal(requests.at(-1).titleButtons, true);
settings.preferences = requests.at(-1); settings.requestTitleButtons_(false); assert.equal(requests.length, 1);
settings.requestEnabled_(true); settings.preferences = requests.at(-1);
settings.requestBottomBar_(false); assert.equal(settings.preferences.bottomBar, true);
settings.saving = true; settings.requestNavigationMode_(M.AUTO); assert.equal(requests.length, 3);
settings.requestBehavior_('autoHide','on'); assert.equal(requests.length,3);
settings.saving = false; settings.hasPresets = false;
settings.requestBehavior_('autoHide','on'); assert.equal(requests.length,3);
settings.hasPresets = true; settings.requestBehavior_('autoHideSeconds','30'); assert.equal(requests.length,3);
settings.requestBehavior_('autoHide','on'); assert.equal(settings.preferences.autoHide,false);
settings.preferences = requests.at(-1); settings.requestBehavior_('autoHideSeconds','30');
assert.equal(requests.at(-1).autoHideSeconds,30); assert.equal(requests.at(-1).collapseOnScroll,true);
const settingsCatalog = load('entry/src/main/ets/pages/tabs/SettingsCatalog.ets');
// 运行真实设置行声明。按钮拥有唯一交互，滑块只渲染确认态，文字和开关不各自反转一次。
const visual=actionUiReceiver();
const DockControls=loadActionComponent('entry/src/main/ets/components/ImmersiveLightSettings.ets','ImmersiveLightSettings',{
  methods:['BehaviorContent_','DockSwitch_','requestBehavior_','dockOn_'],render:true,
  globals:{...visual.globals,Color:colors,TextAlign:{Center:'center'},ToggleType:{Switch:'switch'},
    Toggle:visual.globals.Image,AccessibilityRoleType:{SWITCH:'switch'}},
  dependencies:{commons:common,'./SettingsPrimitives':{SettingsDivider:visual.globals.Row,SettingsHint:visual.globals.Text}}});
const controls=new DockControls(), actions=[];
Object.assign(controls,{theme,hasPresets:true,saving:false,preferences:new Preferences(),onChange:next=>actions.push(next)});
const draw=()=>{visual.clear();controls.BehaviorContent_();return id=>visual.records.find(r=>r.modifiers.id?.[0]===id)?.modifiers;};
for(const [id,field] of [['dock-auto-hide','autoHide'],['dock-collapse-on-scroll','collapseOnScroll']]){
  const initial=controls.preferences[field];
  for(const on of [!initial,initial,!initial,initial]){
    const find=draw(), row=find(id),indicator=find(id+'-indicator');
    assert.equal(row.accessibilityRole[0],'switch');assert.equal(row.accessibilityChecked[0],!on);
    assert.equal(indicator.hitTestBehavior[0],'HitTestMode.None');assert.equal(indicator.focusable[0],false);
    assert.equal(indicator.onChange,undefined);assert.equal(indicator.onClick,undefined);
    assert.equal(find('dock-hide-delay-10').enabled[0],controls.preferences.autoHide);
    const prior=actions.length;row.onClick[0]();assert.equal(actions.length,prior+1);
    assert.equal(actions.at(-1)[field],on);assert.equal(controls.preferences[field],!on);
    controls.preferences=actions.at(-1);
  }
}
controls.saving=true;const blocked=draw()('dock-auto-hide');assert.equal(blocked.enabled[0],false);
blocked.onClick[0]();assert.equal(actions.length,8);
pass('底部栏开关整行接收单次操作，滑块不抢事件，关闭时保留置灰时长与行位');
const Tab = component('entry/src/main/ets/pages/tabs/SettingsTab.ets', 'SettingsTab', { commons: { ...common,
  ...load('commons/src/main/ets/common/device/DeviceProfile.ets'), ...load('commons/src/main/ets/common/SheetSizes.ets'),
  ...load('commons/src/main/ets/common/Theme.ets'), JDK_AUTO: 'auto',
  DistributionPolicy: { isStore: () => true, allowPublisherServices: () => false },
  DiagnosticPolicy: { hasTestHooks: () => false }, DeviceProfile: { isPC: () => false } },
  // 分区、光感读写和返回订阅走生产方法。无关的开发诊断路由不得被触发。
  'entry/ProductDeveloperSettings': { developerToolRoute() { assert.fail('光感设置不应触发开发诊断路由'); } },
  '../../launcherskill/LauncherSkillBus': load('entry/src/main/ets/launcherskill/LauncherSkillBus.ets'),
  '../../launcherskill/SettingsSkillValues': load('entry/src/main/ets/launcherskill/SettingsSkillValues.ets'),
  'entry/ProductBuildProfile': { ProductBuildProfile: { product: 'default' } },
  '../../components/TouchLearningStore': {}, '@kit.ArkUI': {}, '@kit.AbilityKit': {},
  '../../components/LayerRetreatPolicy': load('entry/src/main/ets/components/LayerRetreatPolicy.ets'),
  // 设置栏目从设备 API 级别生成可见项；本组在受支持的 API 20 环境验证进入与返回。
  '@kit.BasicServicesKit': { deviceInfo: { sdkApiVersion: 20 } },
  '@kit.PerformanceAnalysisKit': {}, './SettingsCatalog': settingsCatalog,
  'entry/ProductInputProfile': { ProductInputProfile: { supportsTouchLayouts: () => false,
    canChooseInteraction: () => false, canChooseMobileInput: () => false, canChooseTabletProcess: () => false } } },
  { Color: colors, Scroller: class { scrollTo() {} } });
const tab = new Tab(); let backHandler;
tab.onSectionBackReady = handler => { backHandler = handler; }; tab.visible = true;
tab.aboutToAppear(); tab.selectSection_('immersive'); tab.syncSectionBack_();
assert.equal(typeof backHandler, 'function'); const stale = backHandler;
assert.equal(backHandler(), true); assert.equal(tab.activeSection, 'overview');
tab.activeSection = 'appearance'; tab.visible = false; tab.syncSectionBack_();
assert.equal(backHandler, undefined); assert.equal(stale(), false);
tab.canRunGame = false; tab.settingsQuery = '光感';
assert.ok(tab.visibleSections_().some(section => section.id === 'appearance'));
tab.visible = true; tab.syncSectionBack_();
const covers=[]; tab.onDockCovered=blocked=>covers.push(blocked);
tab.showSettingsSheet=true; tab.notifyDockCover_(); tab.showSettingsSheet=false; tab.notifyDockCover_();
assert.deepEqual(covers,[true,false]);
// 真实入口经确认存储回读。断言旧记录缺键、产品拒绝、写失败、时间白名单及两开关互不覆盖。
const {readConfirmedSetting}=makePureEtsLoader({ commons,update:{},feature_system:{PreferenceManager} })(
  'entry/src/main/ets/launcherskill/ConfirmedSettings.ets');
const cfg = {preferencesDir:'/light-actions'}, persisted=storage(cfg.preferencesDir);
persisted.cache.set(key,originalV1); persisted.disk.set(key,originalV1);
const manager=new PreferenceManager(cfg);
assert.deepEqual(manager.strictImmersiveLight(),selected);
tab.immersiveLight=manager.immersiveLightPreferences;
tab.skillInteractive=()=>true;
tab.readCommittedSettings=id=>readConfirmedSetting(manager,id);
tab.onImmersiveLightChange=async next=>{
  try { await manager.saveImmersiveLightPreferences(next); tab.immersiveLight=manager.immersiveLightPreferences; return true; }
  catch { return false; }
};
const write=(part,value)=>tab.runSettingsSkill_('setLauncherLightMaterial',{part,value});
const read=()=>tab.runSettingsSkill_('readLauncherSetting',{item:'immersive'});
const unsupported=await write('autoHide','on'); assert.equal(unsupported.state,'failed');
tab.immersiveLightHasPresets=true;
assert.equal((await write('autoHideSeconds','5')).state,'failed');
assert.equal((await read()).collapseOnScroll,true,'旧记录在真实具名入口使用相同默认值');
const off=await write('collapseOnScroll','off');assert.equal(off.collapseOnScroll,false);
assert.equal(new PreferenceManager(cfg).strictImmersiveLight().collapseOnScroll,false);
assert.equal(decode(persisted.disk.get(key)).collapseOnScroll,false);
const accepted=await write('collapseOnScroll','on');
assert.equal(accepted.collapseOnScroll,true); assert.equal(accepted.autoHide,false);
assert.equal((await write('autoHide','on')).autoHide,true);
for (const seconds of [5,10,15,30,60]) {
  const changed=await write('autoHideSeconds',String(seconds));
  assert.equal(changed.autoHideSeconds,seconds); assert.equal(changed.collapseOnScroll,true);
  assert.equal(decode(persisted.disk.get(key)).autoHideSeconds,seconds);
}
for (const bad of ['1','6','0','05','1e1','off','smooth']) assert.equal((await write('autoHideSeconds',bad)).state,'failed');
persisted.steps.push(async()=>{ throw Error('write failed'); });
assert.equal((await write('autoHide','off')).state,'failed');
assert.equal((await read()).autoHide,true);
const stored=await read(); assert.equal(stored.autoHideSeconds,60);
assert.equal(stored.titleButtons,true); assert.equal(stored.navigation,'exquisite');
assert.equal((await write('autoHide','off')).autoHideSeconds,60);
assert.equal(new PreferenceManager(cfg).immersiveLightPreferences.collapseOnScroll,true);
tab.skillInteractive=()=>false;
verifySkillCases('setLauncherLightMaterial',accepted,unsupported,'L057');
verifySkillCases('readLauncherSetting',stored,await read(),'L057');
tab.aboutToDisappear(); assert.equal(backHandler, undefined);
pass('底栏收展独立设置、旧版兼容、五档时间、具名读写、写失败与旧系统拒绝');
pass('设置事件不可变、总关闭保留模块、保存禁重、商店搜索与可见二级返回');

assert.deepEqual(sourceHashes(), initialHashes, '回归期间生产源码发生变化');
fs.writeFileSync(path.join(output, 'result.json'), JSON.stringify({ status: 'passed', startedAt, finishedAt: new Date().toISOString(),
  scope: 'host behavior only; SDK and visual verification separate', groups: passed, sourceHashes: initialHashes }, null, 2) + '\n');
