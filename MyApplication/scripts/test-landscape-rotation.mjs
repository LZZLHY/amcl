/**
 * 双向横屏的生产窗口/显示回调/触控投影回归。
 * 只替换系统 Window 与 Display 边界；实际策略选择、方向采样、代际发布和布局投影均执行生产代码。
 * 这些宿主断言证明应用链路，不替代真机控制中心和物理翻转验收。
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import compiler from './lib/ets-compiler.mjs';
import { makePureEtsLoader } from './lib/load-pure-ets.mjs';

/** 使用真实 McGamePage 的显示通知闭包，避免测试用另一套回调掩盖同尺寸翻转的漏通知。 */
function pageDisplayCallback(coordinator, notifications) {
  const file = new URL('../entry/src/main/ets/pages/McGamePage.ets', import.meta.url);
  const text = fs.readFileSync(file, 'utf8');
  const ast = compiler.createSourceFile('McGamePage.ets', text, compiler.ScriptTarget.Latest, true);
  const owner = ast.statements.find(node => node.name?.getText(ast) === 'McGamePage');
  const member = owner.members.find(node => node.name?.getText(ast) === 'displayChangeListener');
  assert.ok(member, '页面必须保留独立于窗口尺寸事件的 Display 变化通知');
  const source = 'class Subject {' + member.getText(ast) + '} module.exports = Subject;';
  const js = compiler.transpileModule(source, { compilerOptions: {
    target: compiler.ScriptTarget.ES2020, module: compiler.ModuleKind.CommonJS
  } }).outputText;
  const box = { exports: {} };
  new Function('module', js)(box);
  const page = new box.exports();
  page.gameWindowCoordinator = coordinator;
  page.syncInputSurfaceContext = (snapshot, reason) => notifications.push({ snapshot, reason });
  return page.displayChangeListener;
}

/** 每次装载独立的生产事实源，系统只提供当前窗口所属 Display；禁止借默认屏幕掩盖方向错误。 */
// Stage 装载方与 UI 页面可以拿到不同包装对象。两者只共享标量键值，绝不共享 JS 对象身份。
function stageStorage() {
  const values=new Map();
  return { publisher:{setOrCreate:(key,value)=>{assert.equal(typeof value,'number');values.set(key,value);return true;}},
    reader:()=>({get:key=>values.get(key)}) };
}

function fixture(rotation) {
  const pure = makePureEtsLoader();
  const surfaces = pure('gamecontrol/src/main/ets/InputSurfaceContext.ets');
  const geometry = pure('gamecontrol/src/main/ets/RuntimeTouchLayout.ets');
  const layouts = pure('gamecontrol/src/main/ets/ControlLayout.ets');
  const gui = pure('gamecontrol/src/main/ets/GameGuiGeometry.ets');
  const orientations = [], events = new Map();
  const currentDisplay = { rotation, densityPixels: 2, refreshRate: 120 };
  // 枚举值来自当前 SDK @ohos.window.d.ts；允许方向及系统开关语义由官方 SDK 负责。
  const Orientation = { UNSPECIFIED: 0, LANDSCAPE: 2, AUTO_ROTATION_RESTRICTED: 8,
    AUTO_ROTATION_LANDSCAPE_RESTRICTED: 10 };
  const win = {
    getWindowProperties: () => ({ id: 42, displayId: 7, isLayoutFullScreen: false,
      windowRect: { left: 0, top: 0, width: 2400, height: 1080 } }),
    getPreferredOrientation: () => Orientation.AUTO_ROTATION_RESTRICTED,
    setPreferredOrientation: async value => { orientations.push(value); },
    setWindowLayoutFullScreen: async () => {}, setWindowSystemBarEnable: async () => {},
    on: (event, callback) => events.set(event, callback),
    off: (event, callback) => { assert.equal(events.get(event), callback); events.delete(event); }
  };
  const load = makePureEtsLoader({ gamecontrol: surfaces, '@kit.AbilityKit': {},
    '@kit.ArkUI': { window: { Orientation, getLastWindow: async () => win }, display: {
      getDisplayByIdSync: id => { assert.equal(id, 7); return currentDisplay; },
      getDefaultDisplaySync: () => { throw Error('必须读取游戏窗口所属屏幕'); }
    } }
  });
  const { MobileGameWindowCoordinator } = load('entry/src/main/ets/window/MobileGameWindowCoordinator.ets');
  const { GameContentWindow } = load('entry/src/main/ets/window/GameContentWindow.ets');
  const storage = stageStorage();
  const inputOwner = new GameContentWindow(storage.publisher);
  const context = GameContentWindow.source(storage.reader());
  assert.ok(context>0);
  inputOwner.publish(win);
  return { context, coordinator: new MobileGameWindowCoordinator(), surfaces, geometry, layouts, gui,
    orientations, events, currentDisplay };
}

// 两侧横持进入均使用同一个受系统锁控制的双向横屏策略，退出恢复进入前的启动器策略。
for (const initialRotation of [1, 3]) {
  const f = fixture(initialRotation), notifications = [];
  const first = await f.coordinator.enter(f.context);
  assert.deepEqual(f.orientations, [10], '游戏必须允许双向横屏并遵守系统旋转锁，不能放开四向旋转');
  assert.equal(first.transform, initialRotation);
  const displayChanged = pageDisplayCallback(f.coordinator, notifications);
  const store = f.surfaces.getInputSurfaceContextStore();
  const profile = f.layouts.getDefaultLayout();
  const project = () => f.geometry.projectRuntimeTouchLayout(profile,
    f.geometry.runtimeTouchContext(store.snapshot(), 1200, 540, 2),
    new f.gui.GameGuiState(), true, 0, new Map());
  let previous = project();
  const originalProfile = JSON.stringify(profile);
  // 不发 windowRectChange：180° 翻转不改变宽高，必须由真实页面 Display 回调更新代次。
  for (const nextRotation of [4 - initialRotation, initialRotation]) {
    f.currentDisplay.rotation = nextRotation;
    displayChanged(7);
    const notification = notifications.at(-1), next = project();
    assert.equal(notification.reason, 'display-change');
    assert.equal(notification.snapshot.transform, nextRotation);
    assert.ok(next.context.surfaceGeneration > previous.context.surfaceGeneration,
      '同尺寸翻转仍须更换输入身份，不能继续使用旧触点或旧控件发布资格');
    assert.notEqual(next.context.key, previous.context.key);
    assert.equal(next.context.transform, nextRotation);
    assert.equal(next.context.widthPx, 2400); assert.equal(next.context.heightPx, 1080);
    assert.ok(next.entries.length > 0);
    assert.deepEqual(next.entries.map(entry => [entry.item.id, entry.rectPx, entry.rectVp]),
      previous.entries.map(entry => [entry.item.id, entry.rectPx, entry.rectVp]),
      '系统已旋转窗口，控件仍使用窗口坐标，不能再次镜像或旋转按钮热区');
    const generation = next.context.surfaceGeneration;
    displayChanged(7);
    assert.equal(store.snapshot().generation, generation, '重复显示通知不应反复退休触点');
    previous = next;
  }
  assert.equal(JSON.stringify(profile), originalProfile, '翻转不得重写用户保存的虚拟按键布局');
  await f.coordinator.restore();
  assert.deepEqual(f.orientations, [10, 8]);
  assert.equal(f.events.size, 0, '离开游戏必须取消本窗口监听');
  assert.equal(store.snapshot().validFields, 0, '离开后旧窗口坐标不能继续接收输入');
  console.log(`PASS landscape ${initialRotation}: restricted policy, same-size 180-degree display publication, touch geometry and restore`);
}

// 主窗口与应用顶层子窗独立。真实移动/桌面协调器应同时选择内容装载方、发布一致输入，旧 Stage 退场不能操作新窗。
async function verifyContentWindow() {
 const runtime = 'entry/src/main/ets/window/', surfacePath = 'gamecontrol/src/main/ets/InputSurfaceContext.ets';
const stageOrientation={UNSPECIFIED:0,LANDSCAPE:2,AUTO_ROTATION_RESTRICTED:8,AUTO_ROTATION_LANDSCAPE_RESTRICTED:10};
const stat={FULL_SCREEN:1,MAXIMIZE:2,MINIMIZE:3,FLOATING:4};
let tested=0;const noop=()=>{};const flush=async()=>{for(let i=0;i<35;i++)await Promise.resolve()};
for(const platform of ['mobile','desktop'])for(const api of [22,26])for(const mode of ['main-only','shown-child-before-enter','child-after-enter','reopen-with-child','stale-stage-lookup','orientation-failure','pending-load','stage-lost','reused-id','no-stage']){
 if(mode==='orientation-failure'&&platform==='desktop')continue;
 const changes=[],published=[],close=[],completed=[],caught=[],warnings=[];let ready=null,board=0,generation=0,lookups=0,mainLookups=0;
 const queue=[],surfaces=makePureEtsLoader()(surfacePath);
 const monitor={id:2,rotation:1,refreshRate:120,densityPixels:2,name:'test',width:2600,height:1700,xDPI:260,yDPI:260,on:noop,off:noop,async getAvailableArea(){return{left:0,top:0,width:2500,height:1600}}};
 const display={on:noop,off:noop,getDefaultDisplaySync:()=>monitor,getDisplayByIdSync:id=>{assert.equal(id,2);return monitor},getAllDisplays:async()=>[monitor],convertRelativeToGlobalCoordinate:request=>request.position};
 function win(id,width,height){
  let current=stat.FLOATING;const updates=new Map();
  return{number:id,getUIContext(){if(mode==='main-only')throw new Error('loading');return {vp2px:n=>n*(id===57?3:1.5)}},
   getWindowProperties:()=>({id,displayId:2,isLayoutFullScreen:false,windowRect:{left:0,top:0,width,height},drawableRect:{left:0,top:0,width,height},globalDisplayRect:{left:0,top:0,width,height}}),
   getWindowStatus:()=>current,getWindowLimits:()=>({maxHeight:2500,maxWidth:4000,minWidth:100,minHeight:100,minRatio:0,maxRatio:0}),getPreferredOrientation:()=>8,
   setPreferredOrientation:async n=>{changes.push([id,'rotation',n]);if(n===10&&mode==='orientation-failure')throw new Error('intentional orientation rejection')},
   setWindowLayoutFullScreen:async n=>changes.push([id,'layout',n]),setWindowSystemBarEnable:async n=>changes.push([id,'bars',n.length]),
   maximize:async n=>{changes.push([id,'maximize',n]);current=n===7?stat.FULL_SCREEN:stat.MAXIMIZE},
   recover:async()=>{changes.push([id,'recover']);current=stat.FLOATING},
   on:(s,f)=>{if(!updates.has(s))updates.set(s,new Set());updates.get(s).add(f)},off:(s,f)=>updates.get(s)?.delete(f),
   count:()=>[...updates.values()].reduce((n,x)=>n+x.size,0)};
 }
 const main=win(41,2400,1080),child=win(57,720,440),replacement=win(63,2100,1160);let top=mode==='shown-child-before-enter'?child:main,stage=main;
 const ctx={windowStage:{getMainWindowSync:()=>{mainLookups++;return stage}}};
 const window={Orientation:stageOrientation,WindowStatusType:stat,MaximizePresentation:{ENTER_IMMERSIVE:7,EXIT_IMMERSIVE:6},getLastWindow:async()=>{lookups++;return top}};
 const ops={desktopAttach(fn){ready=fn;board=++generation;return board},desktopDetach(g){assert.equal(g,board);close.push(g);board=0},desktopPublishState(g,facts){published.push({g,window:facts[0],display:facts[1],width:facts[4],height:facts[5]});return true},desktopCompleteCommand(g,s,e){completed.push([g,s,e])},desktopTakeCommand:()=>queue.shift(),desktopRequestClose(){},mcIsRunning:()=>true};
 const load=makePureEtsLoader({'@kit.ArkUI':{window,display},gamecontrol:surfaces,'@kit.AbilityKit':{},'@kit.BasicServicesKit':{},'@ohos.deviceInfo':{default:{sdkApiVersion:api}},'libentry.so':{default:ops},commons:{AppLogger:{warn(...args){warnings.push(args[1])}},LOG_DOMAIN_LAUNCH:1},'../runtime/GameResolutionState':makePureEtsLoader()('entry/src/main/ets/runtime/GameResolutionState.ets')});
 const cls=platform==='desktop'?'DesktopGameWindowCoordinator':'MobileGameWindowCoordinator',Mod=load(runtime+cls+'.ets');

 const {GameContentWindow}=load(runtime+'GameContentWindow.ets');
 const make=()=>new Mod[cls]();
 let c=make(); tested++;
 if(mode==='no-stage'){
   await assert.rejects(c.enter(GameContentWindow.source(undefined)), /unavailable/);await c.restore();assert.equal(lookups,0);continue;
 }
 const store=stageStorage(); const owner=new GameContentWindow(store.publisher);
 let source=GameContentWindow.source(store.reader());
 assert.ok(source>0); assert.equal(source,GameContentWindow.source(store.reader()));
 assert.equal(GameContentWindow.source(undefined),0);
 assert.equal(GameContentWindow.source({get:()=>Number.NaN}),0);
 assert.equal(GameContentWindow.borrow(source),owner);
 assert.throws(()=>new GameContentWindow({setOrCreate:()=>false}),/registered/);
 if(mode==='pending-load'||mode==='stage-lost'){
   const pending=c.enter(source);await flush();assert.deepEqual(changes,[]);
   if(mode==='stage-lost'){
     owner.retire();await assert.rejects(pending,/retired/);await c.restore();assert.equal(main.count(),0);
     assert.throws(()=>owner.publish(main));assert.equal(board,0);continue;
   }
   owner.publish(ctx.windowStage.getMainWindowSync());await pending;
 }else owner.publish(ctx.windowStage.getMainWindowSync());
 if(mode==='stale-stage-lookup'||mode==='reused-id'){
   const pending=c.enter(source);
   stage=mode==='reused-id'?win(41,2100,1160):replacement;
   const oldId=source; owner.retire();
   const nextStore=stageStorage();
   const newer=new GameContentWindow(nextStore.publisher);
   source=GameContentWindow.source(nextStore.reader());
   assert.notEqual(source,oldId);
   assert.equal(GameContentWindow.source(store.reader()),oldId,'旧页面不能改签新 Stage');
   assert.throws(()=>GameContentWindow.borrow(oldId),/unavailable/);
   assert.equal(GameContentWindow.borrow(source),newer);
   newer.publish(ctx.windowStage.getMainWindowSync());
   await assert.rejects(pending,/retired|cancelled|closed|replaced/);
   owner.retire();await c.restore();assert.equal(main.count(),0);
   assert.equal(changes.length,0);assert.equal(board,0);
   c=make();
 }
 if(mode==='reopen-with-child'){
   const value=await c.enter(source);assert.equal(value.windowId,41);
   await c.restore();c=make();top=child;
 }
 let seen;
 if(mode==='orientation-failure'){
   await assert.rejects(c.enter(source),/intentional orientation/);caught.push('failure');
 }else seen=await c.enter(source);
 if(mode==='child-after-enter'){top=child;seen=c.snapshot()}
 if(platform==='desktop'){
   queue.push({kind:3,generation:board,sequence:1,a:1,b:2,text:''});ready();await flush();
   assert.equal(completed.length,1);assert.equal(completed[0][2],0);
 }
 const snapshot=surfaces.getInputSurfaceContextStore().snapshot();
 if(!caught.length){
   assert.equal(seen.windowId,stage.number);assert.equal(seen.windowId,snapshot.windowId);
   assert.equal(snapshot.density,mode==='main-only'?2:1.5,'事件的 vp 随内容窗口，不能使用浮窗或默认显示器的密度');
   assert.equal(c.inputWindow(),stage);assert.ok(changes.every(z=>z[0]===stage.number));
   assert.ok(changes.some(z=>z[1]==='maximize'||z[1]==='rotation'));
   if(platform==='desktop')assert.equal(published.at(-1).window,stage.number);
 }
 if(mode==='child-after-enter'){
   owner.retire();assert.equal(c.inputWindow(),undefined);await flush();
   assert.equal(board,0);assert.equal(stage.count(),0);
 }
 await c.restore();await c.restore();await flush();
 assert.equal(main.count()+child.count()+stage.count()+replacement.count(),0);
 assert.equal(board,0);assert.deepEqual(warnings,[]);assert.equal(lookups,0);
 assert.equal(mainLookups,['reused-id','stale-stage-lookup'].includes(mode)?2:1);
}
assert.equal(tested,38);
console.log('Content window PASS',tested);
}
await verifyContentWindow();

// 同一进程中的两个 Stage 可以同时存活。原 UIAbilityContext 与响应式代理身份不同。
// 这是平板旧版 Map<UIAbilityContext,...> 查找失败的反向对照，不允许回落到第一个、最后一个或同 ID 主窗。
{
  const {GameContentWindow}=makePureEtsLoader({'@kit.ArkUI':{}})('entry/src/main/ets/window/GameContentWindow.ets');
  const a=stageStorage(),b=stageStorage(),ctx={},proxy=new Proxy(ctx,{});
  assert.equal(new Map([[ctx,1]]).get(proxy),undefined);
  const A=new GameContentWindow(a.publisher),B=new GameContentWindow(b.publisher);
  const ai=GameContentWindow.source(a.reader()),bi=GameContentWindow.source(b.reader());
  const winA={id:4},winB={id:4};
  const pending=GameContentWindow.borrow(ai).acquire();B.publish(winB);A.publish(winA);
  assert.equal(await pending,winA);assert.equal(await GameContentWindow.borrow(bi).acquire(),winB);
  let count=0; A.bind(()=>++count); A.retire();A.retire();
  assert.equal(count,1);assert.throws(()=>GameContentWindow.borrow(ai));
  assert.equal(await GameContentWindow.borrow(bi).acquire(),winB);
  B.retire();assert.throws(()=>GameContentWindow.borrow(bi));
}
console.log('PASS distinct Stage storage wrappers, concurrent same-ID main windows, retirement and stale callbacks');
