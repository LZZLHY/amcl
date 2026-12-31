/**
 * 实际前端入口的退休反例：新前端接管同局后，旧页面事件不得借稳定来源发出新输入。
 * 提取生产方法而不重写路由，故意不给其它页面/Native字段；越过资格门即直接失败。
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import compiler from './lib/ets-compiler.mjs';
import { makePureEtsLoader } from './lib/load-pure-ets.mjs';
import { environment } from './lib/ets-runtime-fixture.mjs';
const relative='entry/src/main/ets/pages/McGamePage.ets';
const source=fs.readFileSync(new URL('../'+relative,import.meta.url),'utf8');
const ast=compiler.createSourceFile(relative,source,compiler.ScriptTarget.Latest,true);
const owner=ast.statements.find(n=>n.members?.some(m=>m.name?.getText(ast)==='handleKeyEvent'));
const names=['handleKeyEvent','handleMouseEvent','onBackPress','onWheelPanStart','onWheelPanUpdate',
  'handleAxisEvent','receiveDesktopDrop','publishInitialDeviceInventory'];
const methods=[...names,'restoreGameKeyboardFocus_','reconcileTextFocus_','clearPhysicalKeys_','isGamepadNavigationEvent_','readDeviceDescriptor','retirePhysicalHeldKeys','rearmPhysicalKeyRetirements','queuePhysicalKeyRetirement',
  'physicalRetirementIndex','flushPhysicalKeyRetirements','physicalUpConfirmed','tryRetirePhysicalKey',
  'resolvePhysicalRetirementsBeforeDown'].map(name=>{const member=owner.members.find(m=>m.name?.getText(ast)===name);
  assert.ok(member,name);return member.getText(ast);}).join('\n');
const compiled=compiler.transpileModule('class Page {\n'+methods+'\n}\nreturn Page;',
  {compilerOptions:{target:compiler.ScriptTarget.ES2020},reportDiagnostics:true});
assert.equal((compiled.diagnostics??[]).filter(item=>item.category===compiler.DiagnosticCategory.Error).length,0,
  '实际页面方法必须成功转译，不能把语法失败算退休反例');
const js=compiled.outputText;
// 原页面方法与真实纯ABI/库存guard；仅SDK与Host准入、Native发布是显式平台边缘。
const abi=makePureEtsLoader()('gamecontrol/src/main/ets/InputDeviceAbi.ets');
const inventory=makePureEtsLoader()('gamecontrol/src/main/ets/InputDeviceLifecycleCoordinator.ets');
let finishDrop,finishInventory;
let detailHook=()=>{};
const effects=[];
const Page=new Function('DesktopFileDrop','ProductInputProfile','testNapi','inputDevice','normalizeDeviceId','InputDeviceDescriptor','deviceCapabilityBitsFromSources','pointerDeviceClassFromSources','TAG','LOG_DOMAIN_LAUNCH',js)(
  {stage:()=>new Promise(resolve=>{finishDrop=resolve;}),discard:(_context,paths)=>effects.push(['discard',paths])},
  {selection:()=>({desktopWindow:true})},
  {desktopPublishDrop:paths=>{effects.push(['publish-drop',paths]);return true;},publishInputDeviceChange:(...values)=>effects.push(['device',...values])},
  {getDeviceList:()=>new Promise(resolve=>{finishInventory=resolve;}),
    getDeviceInfoSync:()=>{detailHook();return {sources:['mouse']};}},
  abi.normalizeDeviceId,abi.InputDeviceDescriptor,abi.deviceCapabilityBitsFromSources,abi.pointerDeviceClassFromSources,'page-lease',1);
console.log('PASS actual Page methods transpile and Function construction, including real readDeviceDescriptor');
const page=new Page(),oldLease={id:1},newLease={id:2};
page.frontendLease=oldLease;
page.sessionHost={accepts:lease=>lease===newLease};
for(const name of names.filter(name=>name!=='publishInitialDeviceInventory')) {
  await assert.doesNotReject(async()=>page[name]({}),name+' must reject retired origin');
}
console.log('PASS actual page event ingress: retired frontend routes cannot borrow current session/window');

// 同一页面在await期间也可能重新attach；不能用更新后的this.frontendLease补合法化旧结果。
let current=oldLease;
page.frontendLease=oldLease;page.sessionHost={accepts:lease=>lease===current};page.inputLifecycleEpoch=1;
page.context={};page.navigatedAway=false;page.launchLogger_=()=>({warn(){}});
page.getUIContext=()=>{throw Error('retired notice cannot access UI');};
const drop=page.receiveDesktopDrop({getData:()=>({})});
current=newLease;page.frontendLease=newLease;finishDrop(['/staged/old']);await drop;
assert.deepEqual(effects,[['discard',['/staged/old']]],'旧拖放只撤回自身staging，不向新窗口发布');
effects.length=0;current=oldLease;page.frontendLease=oldLease;page.mcStarted=true;
page.deviceInventoryGuard={beginInventory:()=>1,mayPublishAdded:()=>true};
page.readDeviceDescriptor=()=>{effects.push(['descriptor']);return {capabilities:1,deviceClass:1};};
page.publishInitialDeviceInventory();current=newLease;page.frontendLease=newLease;
finishInventory([42]);for(let i=0;i<5;i++)await Promise.resolve();
assert.deepEqual(effects,[],'旧异步inventory不能借重绑定后的前端发布ADDED');
console.log('PASS actual async page ingress: drop/inventory capture origin across same-page reattach');

/**
 * 条件性Source防御门：在SDK详情边缘同步退休一个资格，再返回普通sources。
 * 真实readDeviceDescriptor、两项ABI映射与库存guard全部执行；不把这种受控边缘
 * 冒称商业OHOS已发生回入，也不替Native实现owner/传输算法。断言在生产catch之外。
 */
const inventoryCases=['normal','epoch','frontend','not-running','removed','detail-throw'];
const selectedInventoryCase=process.env.AMCL_PAGE_INVENTORY_CASE;
assert.ok(selectedInventoryCase===undefined || inventoryCases.includes(selectedInventoryCase),'合法库存用例选择');
for(const kind of inventoryCases.filter(value=>selectedInventoryCase===undefined || value===selectedInventoryCase)) {
  effects.length=0;
  const subject=new Page(),original={id:11},replacement={id:12};let accepted=original,details=0;
  Object.assign(subject,{frontendLease:original,sessionHost:{accepts:lease=>lease===accepted},
    inputLifecycleEpoch:7,mcStarted:true,
    inputProduct:{supportsRelativeMouse:true,supportsCursorLock:true},
    deviceInventoryGuard:new inventory.DeviceInventoryPublicationGuard(),launchLogger_:()=>({warn(){}})});
  detailHook=()=>{
    details++;
    // 三个资格各自单独变化，另两项保持原合法状态，防反控被兄弟guard遮住。
    if(kind==='epoch') subject.inputLifecycleEpoch++;
    else if(kind==='frontend') {accepted=replacement;subject.frontendLease=replacement;}
    else if(kind==='not-running') subject.mcStarted=false;
    else if(kind==='removed') subject.deviceInventoryGuard.noteRealtimeChange(42,false);
    else if(kind==='detail-throw') throw Error('controlled detail unavailable');
  };
  subject.publishInitialDeviceInventory();finishInventory([42]);
  for(let tick=0;tick<5;tick++) await Promise.resolve();
  assert.equal(details,1,'真实readDeviceDescriptor应抵达唯一SDK详情边缘');
  if(kind==='normal') assert.deepEqual(effects,[['device',42,true,
    abi.deviceCapabilityBitsFromSources(['mouse'],true,true),abi.InputDeviceClass.Mouse]],'真实正常库存继续发布ADDED');
  else assert.deepEqual(effects,[],'INVENTORY_DETAIL_'+kind+' 详情返回后不得借后来资格发布');
  console.log('PASS actual inventory detail edge '+kind+'; native publications='+effects.length);
}
detailHook=()=>{};


/** 执行真实页面报告方法与真实中文政策函数；只替换原Host的只读依赖边缘。 */
// 真正的ArkUI桌面入口和实体按键方法共测，替身只提供SDK事件与原生接收结果。
const loadKeyboard=makePureEtsLoader();
const keyboardModule=name=>loadKeyboard('gamecontrol/src/main/ets/'+name+'.ets');
const codes=keyboardModule('OhosKeyCodes'), glfw=keyboardModule('GlfwKeys');
let softRequested=false,physicalIme=false,hasMouse=true;
const keys={...glfw,...codes,...keyboardModule('PhysicalHeldKeyTracker'),...keyboardModule('KeyMap'),
  ...keyboardModule('PhysicalKeyEdge'),normalizeDeviceId:abi.normalizeDeviceId,
  ...keyboardModule('PhysicalMouseMotion'),...abi,MouseAction:{Press:1,Release:2,Move:3},DiagnosticPolicy:{inputTraceEnabled:()=>false},
  KeyType:{Down:1,Up:2,CANCEL:3},KeySource:{Keyboard:1,JOYSTICK:2},getInputDeviceMonitor:()=>({captureConnection:()=>({}),capabilityNow:()=>({keyboard:true}),hasMouse:()=>hasMouse}),
  // 此组验证已具备实际交互资格的手机，恢复中与终局由 test-game-page-exit 另行验证。
  phoneGameRestartApi:()=>26, ...loadKeyboard('entry/src/main/ets/runtime/GameResolutionState.ets'),
  deviceInfo:{sdkApiVersion:26},isEntrySoftTextInputRequested:()=>softRequested,
  McGamePage:{ESC_BACKPRESS_DEBOUNCE_MS:250},AmclInputSource:{PlatformGesture:4},
  getImeActivationGate:()=>({isActive:()=>physicalIme}),TAG:'navigation',LOG_DOMAIN_LAUNCH:1};
for (const statement of ast.statements.filter(compiler.isVariableStatement)) {
  for (const declaration of statement.declarationList.declarations) {
    const name=declaration.name.getText(ast);
    if (name.startsWith('PHYSICAL_KEY_') || name==='PHYSICAL_KEY_RETIREMENT_ATTEMPTS') keys[name]=Number(declaration.initializer.getText(ast));
  }
}
let outcome=keys.PHYSICAL_KEY_TYPED_ROUTE_HANDLED, stops=0, throwKeyTransaction=false;
const sent=[];
keys.testNapi={mcGetResolutionState:()=>JSON.stringify({schema:1,phase:'confirmed',requestId:'1',generation:'5',
  displayWidth:1200,displayHeight:600,logicalWidth:1200,logicalHeight:600,actualWidth:1200,actualHeight:600,
  actualSource:1,canRequest:true,requestedPercent:100,configuredPercent:100,virtualWindowManaged:true,
  reason:'',everConfirmed:true,interactive:true,reviewId:'514'}),physicalKeyTransaction:(...values)=>{
  sent.push(values);
  if(throwKeyTransaction) throw new Error('controlled native transaction exception');
  return outcome;
},sendCharEvent(){}};
const KeyboardPage=new Function(...Object.keys(keys),js)(...Object.values(keys));
const keyboard=new KeyboardPage();
Object.assign(keyboard,{sessionHost:{accepts:()=>true},mcStarted:true,pageInputActive:true,graphicsError:'',
  reconcileNativeResetEpoch(){},heldKeys:new keys.PhysicalHeldKeyTracker(),
  physicalKeyRejectLogCount:0,physicalKeyRetirements_:[],physicalKeyRetirementAttempts_:0,
  launchLogger_:()=>({warn(){},info(){}})});
const handlers=[];
let surfaceBlur, surfaceFocus, inputPause;
function compileCallback(body) {
  const transpiled=compiler.transpileModule('return ('+body+');',{compilerOptions:{target:compiler.ScriptTarget.ES2020}});
  return new Function('getImeActivationGate', 'TAG', 'LOG_DOMAIN_LAUNCH', transpiled.outputText)
    .call(keyboard, keys.getImeActivationGate, keys.TAG, keys.LOG_DOMAIN_LAUNCH);
}
function visitKeyHandlers(node) {
  if (compiler.isCallExpression(node) && node.expression.name?.getText(ast)==='onKeyEvent') {
    const body=node.arguments[0].getText(ast);
    if(body.includes('this.handleKeyEvent')) {
      // 只接受游戏公共祖先上的事件入口。仅改回内层监听时，手动执行该回调也不能冒充覆盖。
      const parent=node.expression.expression;
      assert.equal(parent.expression.name.getText(ast),'onKeyPreIme');
      assert.equal(parent.expression.expression.arguments[0].text,'mc_game_focus');
      handlers.push(compileCallback(body));
    }
  }
  if (compiler.isCallExpression(node) && node.expression.name?.getText(ast)==='onFocus') {
    const body=node.arguments[0].getText(ast);
    if (body.includes('this.rearmPhysicalKeyRetirements') && !body.includes('this.surfaceFocused')) surfaceFocus=compileCallback(body);
  }
  if (compiler.isCallExpression(node) && node.expression.name?.getText(ast)==='onBlur') {
    const body=node.arguments[0].getText(ast);
    if (body.includes('this.retirePhysicalHeldKeys') && !body.includes('this.surfaceFocused')) surfaceBlur=compileCallback(body);
  }
  if (compiler.isPropertyAssignment(node) && node.name.getText(ast)==='onInputPause') {
    const body=node.initializer.getText(ast);
    if (body.includes('this.retirePhysicalHeldKeys')) inputPause=compileCallback(body);
  }
  compiler.forEachChild(node,visitKeyHandlers);
}
visitKeyHandlers(owner);
assert.equal(handlers.length,1,'实体键盘只有公共父节点一个提交入口，渲染面不得再双发');
const dispatch=handlers[0];
const key=(code,type)=>({keyCode:code,type,deviceId:42,keySource:1,stopPropagation(){stops++;}});
assert.equal(dispatch(key(codes.OHOS_TAB,1)),true);
assert.equal(dispatch(key(codes.OHOS_TAB,2)),true);
assert.equal(sent.length,2,'Tab按放只投递一次，根容器不双发');
assert.equal(stops,2);
assert.equal(dispatch(key(codes.OHOS_A,1)),false,'普通字母只转交游戏');
assert.equal(sent.at(-1)[7],glfw.GLFW_KEY_A);
outcome=10;
assert.equal(dispatch(key(codes.OHOS_TAB,1)),false,'Native拒绝不能占用Tab');
const before=sent.length;
keyboard.pageInputActive=false;
assert.equal(dispatch(key(codes.OHOS_TAB,1)),false,'页面没有焦点时不接管导航');
assert.equal(sent.length,before);
keyboard.pageInputActive=true;
// #47/#49 只投给公共祖先，不调用渲染区的任何监听。覆盖世界、菜单和设备源未知。
for (const source of [keys.KeySource.Keyboard,0]) for (const grabbed of [true,false]) {
  keyboard.isInGame=grabbed;keyboard.heldKeys.clear();sent.length=0;outcome=keys.PHYSICAL_KEY_TYPED_ROUTE_HANDLED;
  for (const code of [2039,2017,2035,2020,2070]) for(const type of [1,2]) dispatch({...key(code,type),keySource:source});
  assert.deepEqual(sent.map(row=>row[7]),[87,87,65,65,83,83,68,68,256,256]);
  assert.equal(keyboard.heldKeys.ownerCount(),0);
}
// CANCEL 终结原键，不能把不同设备的同键或未持有的取消当成新操作。
sent.length=0;
dispatch(key(2039,1));dispatch({...key(2039,1),deviceId:43});
dispatch(key(2039,3));dispatch(key(2039,3));
assert.equal(keyboard.heldKeys.hasOwner(42,2039),false);
assert.equal(keyboard.heldKeys.hasOwner(43,2039),true);
assert.deepEqual(sent.map(r=>r[3]),[1,1,3]);dispatch({...key(2039,2),deviceId:43});
const backEdges=[];
keys.testNapi.sendSourceKeyEvent=(...args)=>backEdges.push(args);
keyboard.lastEscFromKeyAt=0;keyboard.inputProduct={allowPlatformBackGesture:true};outcome=10;
dispatch(key(2070,1));keyboard.onBackPress();await Promise.resolve();
assert.deepEqual(backEdges.map(a=>a[3]),[1,0],'拒收的 Esc 不能错误抑制系统返回');
outcome=11;dispatch(key(2070,1));keyboard.onBackPress();await Promise.resolve();dispatch(key(2070,2));
assert.equal(backEdges.length,2,'已交付的 Esc 不重复模拟');
console.log('PASS single game ancestor: WASD, Esc, keyboard/unknown, cancel by owner and Back after rejection');
{
  const focus=[],pointer=[];
  Object.assign(keyboard,{pageVisible:true,gameWindowReady:true,probeMouseEntry(){},traceGate0MouseEvent(){},
    getUIContext:()=>({getFocusController:()=>({requestFocus:id=>focus.push(id)})})});
  sent.length=0;dispatch(key(2039,1));
  softRequested=true;keyboard.reconcileTextFocus_();dispatch(key(2017,1));
  assert.deepEqual(sent.map(e=>e[3]),[1,3],'文字接管，释放 W，后续文字键不再交给游戏');
  softRequested=false;physicalIme=true;keyboard.reconcileTextFocus_();assert.equal(focus.length,0);
  physicalIme=false;keyboard.reconcileTextFocus_();keyboard.reconcileTextFocus_();
  assert.deepEqual(focus,['mc-game-keyboard-surface'],'文字会话全部结束后只请求一次焦点');
  keyboard.inputOverlayPaused=true;keyboard.restoreGameKeyboardFocus_();assert.equal(focus.length,1);
  keyboard.inputOverlayPaused=false;
  // 初次 DOWN 抛错不能在本页留下重复键。复位时旧补偿不能再松开新一代键。
  throwKeyTransaction=true;dispatch(key(2039,1));throwKeyTransaction=false;
  assert.equal(keyboard.physicalKeyRetirements_.length,1);
  keyboard.clearPhysicalKeys_();dispatch(key(2039,1));keyboard.flushPhysicalKeyRetirements();
  assert.equal(keyboard.heldKeys.ownerCount(),1);dispatch(key(2039,2));
  // 只记录实际生产 NAPI 出口。暂停或外设信息缺席时仍允许原按钮配对释放。
  keys.testNapi.physicalPointerMotionTransaction=(...args)=>pointer.push(['move',...args]);
  keys.testNapi.physicalMouseButtonTransaction=(...args)=>pointer.push(['button',...args]);
  const mouse=action=>keyboard.handleMouseEvent({action,deviceId:9,button:1,rawDeltaX:2,rawDeltaY:-3,x:5,y:8,timestamp:1000});
  mouse(3);mouse(1);keyboard.pageInputActive=false;mouse(1);mouse(3);mouse(2);
  keyboard.pageInputActive=true;hasMouse=false;mouse(3);mouse(1);hasMouse=true;mouse(3);
  assert.deepEqual(pointer.map(e=>e[0]),['move','button','button','move']);
  assert.deepEqual(pointer[0].slice(1,4),[true,2,-3]);
  assert.deepEqual([pointer[1][3],pointer[2][3]],[glfw.GLFW_PRESS,glfw.GLFW_RELEASE]);
}
console.log('PASS real input ownership: soft text, final refocus, failed first press, reset, mouse pause and recovery');
// 真实工具、渲染区走焦两条路径，工具中的UP不送给游戏，返回后也不能补发第二次UP。
assert.ok(surfaceBlur && inputPause,'提取实际渲染区blur及工具pause入口');
for(const leave of ['overlay','surface']) {
  keyboard.heldKeys.clear(); sent.length=0; outcome=keys.PHYSICAL_KEY_TYPED_ROUTE_HANDLED;
  const liveLease={id:7};
  Object.assign(keyboard,{frontendLease:liveLease,sessionHost:{accepts:value=>value===liveLease},
    pageInputActive:true,inputOverlayPaused:false,pageVisible:true,gameWindowReady:true,
    updatePageInputActive(){this.pageInputActive=!this.inputOverlayPaused;},
    getUIContext:()=>({getFocusController:()=>({requestFocus(){}})})});
  dispatch(key(codes.OHOS_SHIFT_LEFT,1)); dispatch(key(codes.OHOS_TAB,1));
  const shiftTab=sent.at(-1);
  assert.ok(shiftTab[4]&glfw.GLFW_MOD_SHIFT);
  if(leave==='overlay') { inputPause(true); inputPause(true); inputPause(false); }
  else { surfaceBlur(); surfaceBlur(); }
  assert.deepEqual(sent.slice(2).map(row=>[row[0],row[3],row[4],row[6],row[8],row[9]]),
    [[codes.OHOS_TAB,keys.SHADOW_KEY_UP,glfw.GLFW_MOD_SHIFT,42,glfw.GLFW_RELEASE,true],
      [codes.OHOS_SHIFT_LEFT,keys.SHADOW_KEY_UP,0,42,glfw.GLFW_RELEASE,true]]);
  assert.equal(keyboard.heldKeys.ownerCount(),0);
  dispatch(key(codes.OHOS_SHIFT_LEFT,2)); dispatch(key(codes.OHOS_TAB,2));
  assert.equal(sent.length,4,'迟到的两个实体UP都不重复投递');
  dispatch(key(codes.OHOS_TAB,1));
  assert.equal(sent.at(-1)[4]&glfw.GLFW_MOD_SHIFT,0,'返回后Tab不遗留Shift修饰');
  dispatch(key(codes.OHOS_TAB,2)); assert.equal(sent.length,6,'新按放照常交付');
  dispatch(key(codes.OHOS_SHIFT_LEFT,1));
  keyboard.sessionHost={accepts:()=>false}; surfaceBlur();
  assert.equal(sent.length,7,'旧前端的blur不能退休后来游戏的键');
  keyboard.sessionHost={accepts:()=>true};surfaceBlur();
  assert.equal(sent.length,8,'有效前端在所有机型上都应收回 Shift');
}
// 拒收后保留真实owner。维护预算耗尽也不能吞掉迟到的真实UP或误松最新DOWN。
for(const recover of ['maintenance','real-up','fresh-down']) {
  keyboard.heldKeys.clear(); sent.length=0;
  const frontend={id:8};
  Object.assign(keyboard,{frontendLease:frontend,sessionHost:{accepts:lease=>lease===frontend},
    pageInputActive:true,physicalKeyRetirements_:[],physicalKeyRetirementAttempts_:0});
  outcome=keys.PHYSICAL_KEY_TYPED_ROUTE_HANDLED;
  dispatch(key(codes.OHOS_SHIFT_LEFT,1));
  outcome=3;
  surfaceBlur();
  assert.equal(sent.length,2,'先收首次受控 enqueue failure');
  assert.equal(keyboard.heldKeys.hasOwner(42,codes.OHOS_SHIFT_LEFT),true,'失败不能丢失原持有账');
  assert.equal(keyboard.heldKeys.wasSyntheticallyReleased(42,codes.OHOS_SHIFT_LEFT),false);
  if(recover==='maintenance') {
    outcome=keys.PHYSICAL_KEY_TYPED_ROUTE_HANDLED;
    keyboard.flushPhysicalKeyRetirements();
    assert.equal(sent.length,3);
  } else {
    for(let i=0;i<8;i++) keyboard.flushPhysicalKeyRetirements();
    assert.equal(sent.length,1+keys.PHYSICAL_KEY_RETIREMENT_ATTEMPTS,'维护达到固定上限后停止');
    if(recover==='real-up') {
      outcome=keys.PHYSICAL_KEY_OWNERLESS_UP;
      dispatch(key(codes.OHOS_SHIFT_LEFT,2));
      assert.equal(sent.length,2+keys.PHYSICAL_KEY_RETIREMENT_ATTEMPTS,'真实UP提交旧松键直至终态');
    } else {
      outcome=3;
      dispatch(key(codes.OHOS_SHIFT_LEFT,1));
      assert.equal(sent.at(-1)[9],true,'旧松键未确认，不发新Down');
      outcome=keys.PHYSICAL_KEY_TYPED_ROUTE_HANDLED;
      dispatch(key(codes.OHOS_SHIFT_LEFT,1));
      assert.deepEqual(sent.slice(-2).map(row=>[row[8],row[9]]),[[glfw.GLFW_RELEASE,true],[glfw.GLFW_PRESS,undefined]]);
      const count=sent.length;
      keyboard.flushPhysicalKeyRetirements();
      assert.equal(sent.length,count,'原维护请求不能松开新一轮持有');
      dispatch(key(codes.OHOS_SHIFT_LEFT,2));
    }
  }
  assert.equal(keyboard.heldKeys.ownerCount(),0);
  const count=sent.length;
  keyboard.flushPhysicalKeyRetirements();
  assert.equal(sent.length,count,'终态后没有额外松键');
}
// 保持游戏焦点，正常真UP第一次走实际gate入口。拒绝/异常不能让已拥有的Shift退账。
for(const failure of [3,10,'throw']) for(const recover of ['maintenance','fresh-down','real-up']) {
  keyboard.heldKeys.clear(); sent.length=0;
  const frontend={id:11};
  Object.assign(keyboard,{frontendLease:frontend,sessionHost:{accepts:lease=>lease===frontend},
    pageInputActive:true,inputOverlayPaused:false,
    physicalKeyRetirements_:[],physicalKeyRetirementAttempts_:0});
  outcome=keys.PHYSICAL_KEY_TYPED_ROUTE_HANDLED;
  dispatch(key(codes.OHOS_SHIFT_LEFT,1));
  outcome=typeof failure==='number'?failure:0;
  throwKeyTransaction=failure==='throw';
  dispatch(key(codes.OHOS_SHIFT_LEFT,2));
  throwKeyTransaction=false;
  assert.deepEqual(sent.slice(-1).map(row=>[row[8],row[9],row[4]&glfw.GLFW_MOD_SHIFT]),
    [[glfw.GLFW_RELEASE,undefined,0]],'真实UP首次不穿越gate，但mods反映本次释放');
  assert.equal(keyboard.heldKeys.hasOwner(42,codes.OHOS_SHIFT_LEFT),true,'未获确认仍持有原Shift');
  assert.equal(keyboard.heldKeys.wasSyntheticallyReleased(42,codes.OHOS_SHIFT_LEFT),false);
  assert.equal(keyboard.physicalKeyRetirements_.length,1);
  outcome=keys.PHYSICAL_KEY_TYPED_ROUTE_HANDLED;
  if(recover==='maintenance') keyboard.flushPhysicalKeyRetirements();
  else if(recover==='real-up') dispatch(key(codes.OHOS_SHIFT_LEFT,2));
  else dispatch(key(codes.OHOS_SHIFT_LEFT,1));
  assert.deepEqual(sent[2].slice(8),[glfw.GLFW_RELEASE,true],'维护或真边沿只补旧owner');
  if(recover==='fresh-down') {
    assert.deepEqual(sent[3].slice(8),[glfw.GLFW_PRESS],'松旧Shift之后才交付新DOWN');
    const count=sent.length;
    keyboard.flushPhysicalKeyRetirements();
    assert.equal(sent.length,count,'旧维护不能松新Shift');
    dispatch(key(codes.OHOS_SHIFT_LEFT,2));
  } else {
    const count=sent.length;
    dispatch(key(codes.OHOS_SHIFT_LEFT,2));
    assert.equal(sent.length,count,'恢复后的迟到重复UP不双发');
  }
  assert.equal(keyboard.heldKeys.ownerCount(),0);
  assert.equal(keyboard.physicalKeyRetirements_.length,0);
  dispatch(key(codes.OHOS_TAB,1));
  assert.equal(sent.at(-1)[4]&glfw.GLFW_MOD_SHIFT,0,'恢复后Tab没有陈旧Shift');
  dispatch(key(codes.OHOS_TAB,2));
}

console.log('PASS actual focused UP failure: queue rejection, closed gate and exception recover via maintenance, UP or same-key DOWN');

// 自动Repeat与间隔后的同键Down拒收均不能清已接纳的owner，只有初次拒收应回滚。
const realNow=Date.now;
try {
  for(const elapsed of [10,1500]) {
    keyboard.heldKeys.clear(); sent.length=0;
    const frontend={id:12};
    Object.assign(keyboard,{frontendLease:frontend,sessionHost:{accepts:lease=>lease===frontend},
      pageInputActive:true,physicalKeyRetirements_:[]});
    const send=dispatch;
    Date.now=()=>1000;
    outcome=3;
    send(key(codes.OHOS_SHIFT_LEFT,1));
    assert.equal(keyboard.heldKeys.ownerCount(),0,'初次Down的明确拒绝需回滚新建owner');
    outcome=keys.PHYSICAL_KEY_TYPED_ROUTE_HANDLED;
    send(key(codes.OHOS_SHIFT_LEFT,1));
    Date.now=()=>1000+elapsed;
    outcome=10;
    send(key(codes.OHOS_SHIFT_LEFT,1));
    assert.equal(keyboard.heldKeys.ownerCount(),1,'所有设备的已接受 owner 都要保留到真正松键');
    outcome=keys.PHYSICAL_KEY_TYPED_ROUTE_HANDLED;
    send(key(codes.OHOS_SHIFT_LEFT,2));
    assert.equal(keyboard.heldKeys.ownerCount(),0);
    assert.equal(sent.at(-1)[9],undefined,'普通实体松键继续走原gate');
    assert.equal(keyboard.physicalKeyRetirements_.length,0);
  }
} finally {
  Date.now=realNow;
}
console.log('PASS physical owner survives rejected repeat/stale down on all form factors');

// 零owner仍上报同一Native诊断。保留另一键盘的同键Shift至最后owner释放。
keyboard.heldKeys.clear(); sent.length=0;

outcome=keys.PHYSICAL_KEY_OWNERLESS_UP;
dispatch(key(codes.OHOS_SHIFT_LEFT,2));
assert.equal(sent.length,1,'ownerless UP仍交Native诊断');
assert.equal(keyboard.physicalKeyRetirements_.length,0);
outcome=keys.PHYSICAL_KEY_TYPED_ROUTE_HANDLED;
dispatch(key(codes.OHOS_SHIFT_LEFT,1));
dispatch({...key(codes.OHOS_SHIFT_LEFT,1),deviceId:43});
dispatch(key(codes.OHOS_SHIFT_LEFT,2));
assert.equal(sent.at(-1)[4]&glfw.GLFW_MOD_SHIFT,glfw.GLFW_MOD_SHIFT,'另一设备Shift继续持有');
dispatch({...key(codes.OHOS_SHIFT_LEFT,2),deviceId:43});
assert.equal(sent.at(-1)[4]&glfw.GLFW_MOD_SHIFT,0,'最后一份Shift真正释放后修饰位清零');
// 实体Shift在工具里松开，四次真实生产补偿全部拒收。只有可恢复的原前端获准重新尝试。
assert.ok(surfaceFocus,'提取实际渲染区返焦入口');
for(const recover of ['close','focus','different-down','same-down','retired-frontend']) {
  keyboard.heldKeys.clear(); sent.length=0;
  const frontend={id:13};
  Object.assign(keyboard,{frontendLease:frontend,sessionHost:{accepts:lease=>lease===frontend},
    pageInputActive:true,inputOverlayPaused:false,
    pageVisible:true,gameWindowReady:true,physicalKeyRetirements_:[],physicalKeyRetirementAttempts_:0,
    physicalKeyRetirementOnRefocus_:false});
  outcome=keys.PHYSICAL_KEY_TYPED_ROUTE_HANDLED;
  dispatch(key(codes.OHOS_SHIFT_LEFT,1));
  outcome=3;
  if(recover==='focus') surfaceBlur(); else inputPause(true);
  for(let i=0;i<8;i++) keyboard.flushPhysicalKeyRetirements();
  const exhausted=sent.length;
  assert.equal(exhausted,1+keys.PHYSICAL_KEY_RETIREMENT_ATTEMPTS);
  if(recover!=='focus') {
    dispatch(key(codes.OHOS_SHIFT_LEFT,2));
    assert.equal(sent.length,exhausted,'工具打开，原真实UP不交游戏');
  }
  if(recover==='close'||recover==='focus'||recover==='retired-frontend'){
    outcome=keys.PHYSICAL_KEY_TYPED_ROUTE_HANDLED;
    if(recover==='retired-frontend') keyboard.sessionHost={accepts:()=>false};
    if(recover==='focus') surfaceFocus(); else inputPause(false);
    surfaceFocus();
    for(let i=0;i<8;i++) keyboard.flushPhysicalKeyRetirements();
    if(recover==='retired-frontend') {
      dispatch(key(codes.OHOS_TAB,1));
      assert.equal(sent.length,exhausted,'工具恢复及Tab均不能借旧租约松键或发送');
      continue;
    }
    assert.equal(sent.length,exhausted+1,'Native恢复后返焦单次结清旧Shift，八轮维护无多余输出');
  } else {
    inputPause(false);
    for(let i=0;i<8;i++) keyboard.flushPhysicalKeyRetirements();
    const exhaustedAgain=sent.length;
    assert.equal(exhaustedAgain,exhausted+keys.PHYSICAL_KEY_RETIREMENT_ATTEMPTS);
    surfaceFocus();
    for(let i=0;i<8;i++) keyboard.flushPhysicalKeyRetirements();
    assert.equal(sent.length,exhaustedAgain,'同一返回的重复focus不重开预算');
    const next= recover==='same-down'?codes.OHOS_SHIFT_LEFT:codes.OHOS_TAB;
    assert.equal(dispatch(key(next,1)),false,'永久拒收旧Shift时不能发新Down');
    assert.deepEqual(sent.slice(exhaustedAgain).map(row=>[row[0],row[8],row[9]]),
      [[codes.OHOS_SHIFT_LEFT,glfw.GLFW_RELEASE,true]],'仅重试原Shift，没有错误导航');
    outcome=keys.PHYSICAL_KEY_TYPED_ROUTE_HANDLED;
    dispatch(key(next,1));
    assert.deepEqual(sent.slice(-2).map(row=>[row[0],row[8],row[9]]),
      [[codes.OHOS_SHIFT_LEFT,glfw.GLFW_RELEASE,true],[next,glfw.GLFW_PRESS,undefined]],
      '预算用完之后Native恢复，新同键或不同键都先结清原Shift');
    assert.equal(sent.at(-1)[4]&glfw.GLFW_MOD_SHIFT,next===codes.OHOS_SHIFT_LEFT?glfw.GLFW_MOD_SHIFT:0);
    dispatch(key(next,2));
  }
  assert.equal(keyboard.physicalKeyRetirements_.length,0);
  dispatch(key(codes.OHOS_TAB,1));
  assert.equal(sent.at(-1)[4]&glfw.GLFW_MOD_SHIFT,0,'恢复后Tab不会携带陈旧Shift');
  dispatch(key(codes.OHOS_TAB,2));
}

// 原修饰键失效不堵并行设备的真实UP；它仍按自己的已持有身份走正常gate。
keyboard.heldKeys.clear(); sent.length=0;
const separateFront={id:14};
Object.assign(keyboard,{frontendLease:separateFront,sessionHost:{accepts:lease=>lease===separateFront},
  pageInputActive:true,physicalKeyRetirements_:[],physicalKeyRetirementAttempts_:0});
outcome=keys.PHYSICAL_KEY_TYPED_ROUTE_HANDLED;
dispatch(key(codes.OHOS_SHIFT_LEFT,1));
dispatch({...key(codes.OHOS_A,1),deviceId:43});
outcome=10;
dispatch(key(codes.OHOS_SHIFT_LEFT,2));
outcome=keys.PHYSICAL_KEY_TYPED_ROUTE_HANDLED;
dispatch({...key(codes.OHOS_A,2),deviceId:43});
assert.deepEqual(sent.slice(-1).map(row=>[row[0],row[6],row[8],row[9]]),
  [[codes.OHOS_A,43,glfw.GLFW_RELEASE,undefined]],'其它真实UP不借旧Shift重试或被拦住');
assert.ok(keyboard.heldKeys.hasOwner(42,codes.OHOS_SHIFT_LEFT));
assert.ok(!keyboard.heldKeys.hasOwner(43,codes.OHOS_A));
keyboard.flushPhysicalKeyRetirements();
assert.equal(keyboard.heldKeys.ownerCount(),0);
console.log('PASS actual tool/focus recovery after exhausted release, blocked stale modifiers, real sibling UP, bounded duplicate focus and retired front');
console.log('PASS real desktop Tab scope and owned keys: tool/blur retirement, delayed UP, fresh keys, old frontend and mobile ingress');
