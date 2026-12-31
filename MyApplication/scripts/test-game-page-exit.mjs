/**
 * 前端终局接线回归：执行真实McGamePage.doExit，证明图形结局最后采集后只委托稳定会话。
 * 前台归还/ACK/拒绝/重复/无前端退出的实际生产合同由test-game-session-host完整执行。
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import compiler from './lib/ets-compiler.mjs';
const source=fs.readFileSync(new URL('../entry/src/main/ets/pages/McGamePage.ets',import.meta.url),'utf8');
const ast=compiler.createSourceFile('McGamePage.ets',source,compiler.ScriptTarget.Latest,true);
const owner=ast.statements.find(n=>n.members?.some(m=>m.name?.getText(ast)==='doExit'));
assert.ok(owner);
const text=owner.members.find(m=>m.name?.getText(ast)==='doExit').getText(ast);
const compiled=compiler.transpileModule('class Probe {\n'+text+'\n}\nreturn Probe;',
  {compilerOptions:{target:compiler.ScriptTarget.ES2020}}).outputText;
const Probe=new Function(compiled)();
const subject=new Probe(),events=[];
let finish;
subject.navigatedAway=false;
// 最终图形采样已经归宿主的单次退出，页面不能先观察一次再触发宿主重复采样。
subject.pollGraphicsFailure_=()=>assert.fail('page cannot own the final observation');
subject.collectGraphicsMetrics_=()=>assert.fail('page cannot own the final observation');
subject.sessionHost={requestExit:()=>{events.push(['session-exit']);return new Promise(resolve=>{finish=resolve;});}};
const pending=subject.doExit();
assert.deepEqual(events,[['session-exit']]);
assert.equal(subject.navigatedAway,true,'前端先关闭重复请求，不等平台异步完成');
await subject.doExit();assert.equal(events.length,1,'重复前端请求不得重采集/重启动终局');
finish();await pending;
assert.match(source,/private requestExit_\(\): void[\s\S]*?this\.doExit\(\)\.catch/);
assert.equal(source.includes('private startLogPoll_()'),false,'生产退出轮询已经归会话');
console.log('PASS frontend exit: one session handoff owns the final graphics evidence; runtime exit no longer page-owned');

// 最终动作取真实页面方法，不能仅用组件存在性判断玩家能否安全离开。
const end=owner.members.find(m=>m.name?.getText(ast)==='confirmPictureExit_').getText(ast);
const Check=new Function(compiler.transpileModule('class Page {\n'+end+'\n}\nreturn Page;',
  {compilerOptions:{target:compiler.ScriptTarget.ES2020}}).outputText)();
const view=new Check();let live=true,accepted=true,calls=0,id=51;
Object.assign(view,{sessionHost:{isRunning:()=>live,accepts:()=>accepted,sessionActivity:()=>id},
  launchStartedAt_:51,mcStarted:true,pageVisible:true,navigatedAway:false,requestExit_:()=>{calls++}});
assert.equal(view.confirmPictureExit_(),true);accepted=false;assert.equal(view.confirmPictureExit_(),false);
accepted=true;id=52;assert.equal(view.confirmPictureExit_(),false);id=51;view.pageVisible=false;
assert.equal(view.confirmPictureExit_(),false);view.pageVisible=true;live=false;assert.equal(view.confirmPictureExit_(),false);
live=true;view.launchStartedAt_=0;assert.equal(view.confirmPictureExit_(),false);
view.launchStartedAt_=Number.NaN;assert.equal(view.confirmPictureExit_(),false);
assert.equal(calls,1);console.log('PASS delayed help confirmation: frontend, activity and running owner');

// 直接执行页面返回路径。健康游戏的手势仍发送一次成对按键，丢失交互时只打开帮助。
// 键盘去重与桌面系统策略均继续生效，不对 Native 的发送接口做预期结果注入。
const back=owner.members.find(m=>m.name?.getText(ast)==='onBackPress').getText(ast);
const body=compiler.transpileModule('return class Page {\n'+back+'\n}',
  {compilerOptions:{target:compiler.ScriptTarget.ES2020}}).outputText;
const sent=[];let phone=true,keyboard=false,window={everConfirmed:true,interactive:true},unavailable=false;
const ports={phoneGameRestartApi:()=>phone?1:0,parseGameResolutionState:JSON.parse,
  getInputDeviceMonitor:()=>({capabilityNow:()=>({keyboard})}),
  shouldSuppressBackPressAfterEsc:(has,elapsed,max)=>has&&elapsed<=max,
  McGamePage:{ESC_BACKPRESS_DEBOUNCE_MS:300},TAG:'test',LOG_DOMAIN_LAUNCH:1,
  testNapi:{mcGetResolutionState:()=>{if(unavailable)throw Error('NAPI unavailable');return JSON.stringify(window)},
    sendSourceKeyEvent:(...args)=>sent.push(args)},
  GLFW_KEY_ESCAPE:256,GLFW_PRESS:1,GLFW_RELEASE:0,AmclInputSource:{PlatformGesture:17},Date:{now:()=>500}};
const Back=new Function(...Object.keys(ports),body)(...Object.values(ports));
const page=Object.assign(new Back(),{sessionHost:{accepts:()=>accepted},lastEscFromKeyAt:350,
  mcStarted:true,pictureHelpOpen:false,resolutionFailed:false,pictureHelpRequest:0,graphicsError:'',
  inputOverlayPaused:false,inputProduct:{allowPlatformBackGesture:true},launchLogger_:()=>({info(){},warn(){}})});
assert.equal(page.onBackPress(),true);await Promise.resolve();
assert.deepEqual(sent,[[17,256,0,1,0],[17,256,0,0,0]]);
keyboard=true;page.onBackPress();await Promise.resolve();assert.equal(sent.length,2);
keyboard=false;window.interactive=false;page.onBackPress();await Promise.resolve();
assert.equal(page.pictureHelpRequest,1);assert.equal(sent.length,2);
page.pictureHelpOpen=true;page.onBackPress();assert.equal(page.pictureHelpRequest,1);
page.pictureHelpOpen=false;phone=false;page.inputProduct.allowPlatformBackGesture=false;
page.onBackPress();assert.equal(sent.length,2);assert.equal(page.pictureHelpRequest,1);
phone=true;page.inputProduct.allowPlatformBackGesture=true;unavailable=true;
page.onBackPress();await Promise.resolve();assert.equal(sent.length,4);
accepted=false;page.onBackPress();await Promise.resolve();assert.equal(sent.length,4);
console.log('PASS active gameplay Back, keyboard debounce, lost picture, desktop policy and stale frontend');
