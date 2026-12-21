/** 下载普通页与资源类别稳定性回归；运行生产Builder和Prop观察函数，不模拟真机布局或IME。 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { loadActionComponent, actionUiReceiver } from './lib/unified-actions-fixture.mjs';
import { assertExternalOutputPath } from './lib/workspace-paths.mjs';
import { makePureEtsLoader } from './lib/load-pure-ets.mjs';
import compiler from './lib/ets-compiler.mjs';

const at = process.argv.indexOf('--output');
assert.ok(at >= 0, '需要外置--output目录');
const out = assertExternalOutputPath(process.argv[at + 1]);
fs.mkdirSync(out, { recursive: true });
const cancelled = [];
const resourceKind = { MOD: 'mod', RESOURCE_PACK: 'resourcepack', SHADER: 'shader', MODPACK: 'modpack' };
// 用生产搜索控制器和页面同步方法，覆盖续页、刷新同一项目、空态及迟到响应。
const pure = makePureEtsLoader({ commons: {} });
const rowsModule = pure('entry/src/main/ets/components/ResourceBrowserRows.ets');
const { ModSearchController } = pure('mods/src/main/ets/ModSearchController.ets');
const Page = loadActionComponent('entry/src/main/ets/pages/ModBrowsePage.ets', 'ModBrowsePage', {
  methods: ['externalKindChanged_', 'syncDefaultResourceTarget_', 'currentBrowseKind_',
    'resultRows_', 'syncViewFromController', 'triggerSearch'],
  globals: { clearTimeout: id => cancelled.push(id) },
  dependencies: { feature_system: { GameStorage: { externalMcDir: () => '/external' } },
    commons: { AppLogger: { warn: (_tag, message) => assert.fail(message) }, LOG_DOMAIN_DOWNLOAD: 0 },
    '../components/ResourceBrowserRows': rowsModule,
    mods: { ResourceKind: resourceKind, resolveInstalledMcVersion: () => '1.20.1', resolveInstalledLoader: () => 'forge' },
    '../services/ModFileSave': { supportsCustomResourceSave: kind => ['mod', 'resourcepack', 'shader'].includes(kind) } },
});

{
  const oldEnum = globalThis.DataOperationType;
  globalThis.DataOperationType = { RELOAD: 'reload', ADD: 'add' };
  try {
    const component = new Page(), rows = component.resultRows_, notices = [], requests = [];
    const listener = { onDatasetChange(ops) { notices.push([rows.totalCount(), ops]); } };
    rows.registerDataChangeListener(listener); rows.registerDataChangeListener(listener);
    const controller = new ModSearchController({ search: async options => new Promise(resolve => {
      requests.push({ offset: options.offset, answer: hits => resolve({ hits, totalHits: 200 }) });
    }) }, 2);
    Object.assign(component, { ctrl_: controller, resetRetreat_() {} });
    const a = { kind: 'mod', source: 'modrinth', id: '42', title: '旧标题' };
    const b = { ...a, source: 'curseforge' }, c = { ...a, id: '43' };
    const first = component.triggerSearch(true); requests[0].answer([a, b]); await first;
    assert.equal(rows.getData(0), a); assert.notEqual(rows.key(a), rows.key(b));
    const key = rows.key(a);
    const more = component.triggerSearch(false);
    assert.equal(requests[1].offset, 2); assert.equal(rows.totalCount(), 2);
    requests[1].answer([b, c]); await more;
    assert.equal(rows.key(a), key); assert.equal(rows.getData(2), c);
    assert.deepEqual(notices.splice(0), [[2, [{ type: 'reload' }]], [3, [{ type: 'add', index: 2, count: 1 }]]]);
    const stale = component.triggerSearch(false);
    controller.setQuery('fresh');
    const refresh = component.triggerSearch(true);
    assert.equal(rows.totalCount(), 0);
    const updated = { ...a, title: '更新后的标题', iconUrl: 'https://example.invalid/new' };
    requests[3].answer([updated]); await refresh;
    requests[2].answer([c]); await stale;
    assert.equal(component.view_.hits[0], updated); assert.equal(rows.getData(0), updated);
    assert.equal(rows.totalCount(), 1); assert.notEqual(rows.key(updated), key);
    assert.deepEqual(notices.splice(0), [[0, [{ type: 'reload' }]], [1, [{ type: 'reload' }]]]);
    rows.unregisterDataChangeListener(listener); rows.replace([]);
    assert.deepEqual(notices, [], '卸载后的监听者不再收到数据');
  } finally {
    if (oldEnum === undefined) delete globalThis.DataOperationType;
    else globalThis.DataOperationType = oldEnum;
  }
}
const page = new Page();
let applied = 0, searched = 0, closed = 0, geometryResets = 0;
page.applyFiltersToController = () => applied++;
page.triggerSearch = first => { assert.equal(first, true); searched++; };
page.closeDetail = () => closed++;
// 此处隔离层级布局细节，只要求每次实际类别切换都使旧测量/动画上下文失效。
page.resetRetreatGeometry_ = () => geometryResets++;
Object.assign(page, { inited_: false, initialSearchDone_: false, defaultKindIdx: 2, kindIdx_: 0,
  queryInput_: 'sodium', loaderInput_: 'forge', sortInput_: 'relevance', targetVersionId_: '1.20.1-forge',
  instanceTargetPicked_: true, customSaveKindIndices_: [],
  headerCollapsed_: true, debounceTimer_: 17 });
page.externalKindChanged_();
assert.equal(applied, 0, '首次挂载前由aboutToAppear读取初值');
page.inited_ = true;
page.externalKindChanged_();
assert.equal(page.kindIdx_, 2); assert.equal(applied, 1); assert.equal(searched, 0);
assert.deepEqual(cancelled, [17]); assert.equal(page.debounceTimer_, 0);
page.initialSearchDone_ = true;
for (const kind of [3, 1, 0, 2, 3, 0]) {
  page.defaultKindIdx = kind; page.externalKindChanged_();
  assert.equal(page.kindIdx_, kind);
  assert.equal(page.queryInput_, 'sodium'); assert.equal(page.loaderInput_, 'forge');
  assert.equal(page.targetVersionId_, '1.20.1-forge'); assert.equal(page.headerCollapsed_, true);
}
assert.equal(searched, 6); assert.equal(closed, 7);
assert.equal(geometryResets, 7);
for (const invalid of [0, -1, 4, NaN, Infinity, 1.5]) {
  page.defaultKindIdx = invalid; page.externalKindChanged_();
}
assert.equal(searched, 6, '相同或非法类别不重复搜索');

// 首页列表可能在浏览器挂载后才返回。默认目标应随版本库存补齐，手动保存模式保持用户选择。
const defaultTargetPage = Object.assign(new Page(), { kindIdx_: 1, mcDir: '/external', currentMcVersion: '1.20.1-forge',
  availableVersions: [], targetValid_: false, instanceTargetPicked_: false, customSaveKindIndices_: [],
  invalidateLocalScanCache() {} });
assert.equal(defaultTargetPage.syncDefaultResourceTarget_(), false);
defaultTargetPage.availableVersions = ['1.20.1-forge'];
assert.equal(defaultTargetPage.syncDefaultResourceTarget_(), true);
assert.equal(defaultTargetPage.targetVersionId_, '1.20.1-forge'); assert.equal(defaultTargetPage.targetLocation_, 'external');
assert.equal(defaultTargetPage.syncDefaultResourceTarget_(), false, '相同库存不重复刷新');
defaultTargetPage.customSaveKindIndices_ = [1];
defaultTargetPage.currentMcVersion = 'another'; defaultTargetPage.availableVersions = ['another'];
assert.equal(defaultTargetPage.syncDefaultResourceTarget_(), false);
assert.equal(defaultTargetPage.targetVersionId_, '1.20.1-forge');
defaultTargetPage.kindIdx_ = 2;
assert.equal(defaultTargetPage.syncDefaultResourceTarget_(), true, '资源包的明确另存不拦截光影的默认实例更新');
assert.equal(defaultTargetPage.targetVersionId_, 'another');

// 声明接收器只核对真实布局接线：横竖切换调用同一正文入口，四类资源落在同一条件分支。
const ui = actionUiReceiver(), received = [];
const Tab = loadActionComponent('entry/src/main/ets/pages/tabs/DownloadTab.ets', 'DownloadTab', {
  methods: ['build', 'DlTabContent', 'DlModBrowseTab', 'aboutToAppear', 'onNavCommand', 'syncVersionVisibility_',
    'onVersionVisibilityInput_','notifyDockCover_'], render: true, globals: ui.globals,
  dependencies: { '../../launcherskill/LauncherSkillBus': { LauncherSkillBus: { bind() {} } }, '../ModBrowsePage': { ModBrowsePage: options => { received.push(options); return ui.globals.Column(); } } },
});
const tab = new Tab();
let browses=0; tab.hostVisible=true; tab.onBrowse=()=>browses++;
tab.PortraitHeader_ = () => {}; tab.DownloadSidebar_ = () => {};
tab.DlVersionTab = () => {}; tab.DlJdkTab = () => {};
for (const landscape of [false, true, false]) {
  tab.isLandscape = landscape; tab.topSafeHeight = 32;
  for (const [capsule, kind] of [[1, 0], [2, 2], [3, 1], [4, 3]]) {
    tab.dlSubTab = capsule; tab.build(); assert.equal(received.at(-1).defaultKindIdx, kind);
    const before=browses; received.at(-1).onBrowse(); assert.equal(browses,before+Number(landscape));
    tab.hostVisible=false; received.at(-1).onBrowse(); assert.equal(browses,before+Number(landscape)); tab.hostVisible=true;
  }
}
assert.equal(received.length, 12);
// Watch 不会在首次 @Prop 赋值时触发，实际生命周期必须消费冷导航并且只执行一次。
function cold(command) {
  const child=new Tab();
  Object.assign(child,{navCommand:command,dlSubTab:0,consumedNavCommand_:-1,mcVersionList:[],
    hostVisible:true,versionMounted_:false,versionVisible_:false,versionRequest_:0,cancelVersionMotion_() {}});
  let reads=0;
  child.loadVersionList=()=>{reads++;};
  child.aboutToAppear();
  return {child, reads:()=>reads};
}
for (const cmd of [11,12,13,14,15]) {
  const {child,reads}=cold(cmd);
  assert.equal(child.dlSubTab,cmd%10);
  assert.equal(reads(),0);
}
const initial=cold(-1);
assert.equal(initial.child.dlSubTab,0);
// 默认落在可见版本页也要校验一次；同一次可见期间重复通知不能重复开请求。
assert.equal(initial.reads(),1);
initial.child.syncVersionVisibility_();
assert.equal(initial.reads(),1);
const listing=cold(10);
assert.equal(listing.reads(),1);
listing.child.onNavCommand();
assert.equal(listing.reads(),1);
listing.child.navCommand=21;
listing.child.onNavCommand();
assert.equal(listing.child.dlSubTab,1);

// ArkUI 可能先送主 Tab 可见性，也可能先送受控分类。重演两种 Watch 投递顺序，等待本批真正结束。
for (const sub of [5, 1, 0]) {
  for (const hostFirst of [true, false]) {
    const retained = cold(-1), child = retained.child;
    child.hostVisible = false; child.onVersionVisibilityInput_();
    const notifyHost = () => { child.hostVisible = true; child.onVersionVisibilityInput_(); };
    const notifyNav = () => {
      child.navCommand = 20 + sub; child.onNavCommand();
      child.onVersionVisibilityInput_();
    };
    if (hostFirst) { notifyHost(); notifyNav(); } else { notifyNav(); notifyHost(); }
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(child.dlSubTab, sub);
    assert.equal(retained.reads(), sub === 0 ? 2 : 1,
      '同批挂载属性只依据最终选中分类校验；目标 ' + sub + '，可见性先到 ' + hostFirst);
  }
}
// 直接渲染两个方向使用的生产分类和动作。取生产常量，防止夹具另造序号或把管理误作第七页。
{
  const file='entry/src/main/ets/pages/tabs/DownloadTab.ets';
  const ast=compiler.createSourceFile(file,fs.readFileSync(file,'utf8'),compiler.ScriptTarget.Latest,true);
  const declarations=ast.statements.filter(node=>compiler.isVariableStatement(node)&&node.declarationList.declarations
    .some(v=>['DL_TABS','QUEUE_ENTRY'].includes(v.name.getText(ast))));
  assert.equal(declarations.length,2);
  const js=compiler.transpileModule(declarations.map(node=>node.getText(ast)).join('\n'),
    {compilerOptions:{target:compiler.ScriptTarget.ES2020}}).outputText;
  const icons=new Proxy({},{get:(_,name)=>String(name)});
  const entries=new Function('AppIconName',js+'\nreturn {DL_TABS,QUEUE_ENTRY};')(icons);
  const ui=actionUiReceiver(),calls=[];
  const globals={...ui.globals,...entries,Scroll:ui.globals.Column,scrollable:ui.globals.width,
    Color:{Transparent:'transparent'},ScrollDirection:{Horizontal:'horizontal'},BarState:{Off:'off'}};
  const Header=loadActionComponent(file,'DownloadTab',{render:true,globals,
    methods:['PortraitHeader_','DownloadSidebar_','DlTopTabChip','DlSideTabChip','openDownloadEntry_'],
    dependencies:{commons:{AppIconName:icons},'../../components/AppIcon':{AppIcon:globals.AppIcon}}});
  const subject=Object.assign(new Header(),{dlSubTab:4,theme:{},topSafeHeight:0,versionSearch:'preserved',
    onOpenDownloadTask:id=>calls.push(id)});
  for(const method of ['PortraitHeader_','DownloadSidebar_']){
    ui.clear();subject.dlSubTab=4;subject[method]();
    const targets=ui.records.filter(v=>v.modifiers.onClick&&v.modifiers.id);
    assert.deepEqual(targets.map(v=>v.modifiers.id[0]),[...Array.from({length:6},(_,i)=>'download-category-'+i),'download-open-queue']);
    assert.equal(targets.at(-1).modifiers.accessibilityText[0],'下载管理');
    targets.at(-1).modifiers.onClick[0]();
    assert.equal(subject.dlSubTab,4);assert.equal(subject.versionSearch,'preserved');
    targets[1].modifiers.onClick[0]();assert.equal(subject.dlSubTab,1);
  }
  assert.deepEqual(calls,['','']);
}
fs.writeFileSync(path.join(out, 'result.json'), JSON.stringify({ status: 'passed',
  groups: ['lazy-resource-snapshot-paging-and-stale-results', 'controlled-kind-and-retained-query', 'default-resource-target-sync-without-overriding-user-choice', 'one-body-path-and-category-mapping',
    'cold-prop-and-hot-navigation', 'retained-tab-batched-visibility-and-navigation-both-orders','queue-sheet-keeps-category-in-both-layouts'],
  scope: 'production host behavior; device pixel/focus acceptance separate' }, null, 2));
console.log('PASS controlled resource switching and stable portrait/landscape body wiring');
