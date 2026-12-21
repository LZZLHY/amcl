/** 真实首页状态与声明回调。宿主只替换组件绑定和系统边界，场景几何另由 GLES 夹具执行。 */
import { strict as assert } from 'node:assert';
import { makePureEtsLoader } from './lib/load-pure-ets.mjs';
import { loadActionComponent, actionUiReceiver } from './lib/unified-actions-fixture.mjs';
const policy=makePureEtsLoader()('entry/src/main/ets/components/shore/ShorePolicy.ets');
const { ShoreLayout, ShoreMode, sceneWork, SceneWork } = policy;
for (const [w,h,mode] of [[390,844,0],[375,667,0],[820,1200,0],[844,390,1],[640,320,1],[1024,768,2],[1700,900,2]]) {
  const ui = new ShoreLayout(w,h,24,21);
  assert.equal(ui.mode,mode);
  if (mode===ShoreMode.Compact) {
    assert.ok(ui.toolsInMenu || ui.toolInset + 136 < ui.navLeft);
    assert.ok(ui.panelEnd+ui.panel < w*.49);
  } else if (mode===ShoreMode.Portrait) {
    assert.ok(ui.toolsInMenu || ui.toolInset + 44 < ui.navLeft);
    assert.equal(ui.panelEnd*2+ui.panel,w);
  } else {
    assert.ok(ui.navLeft > 132+ui.toolInset);
    assert.ok(ui.navLeft+ui.navWidth < w-ui.panelEnd-ui.panel || ui.panelBottom > ui.navBottom+ui.navHeight);
  }
}
// 手机以实测视口和原型三边留白为准。上次的短卡规格仅适用于放不下侧栏的极小窗口。
const mate = new ShoreLayout(2688/3.25,1216/3.25,0,28,true);
assert.equal(mate.sidePanel,true);
assert.equal(mate.showLibrary,false);
assert.equal(mate.centerPanel,false);
assert.deepEqual([mate.navBottom,mate.panelTop,mate.panelEnd,mate.panelBottom,mate.panel,mate.rail],[20,16,16,16,261,84]);
assert.equal(mate.panelMax,mate.height-32);
assert.equal(mate.navWidth,248);
const { DownloadFabLayoutPolicy: Fab, DOWNLOAD_FAB_SIZE: size } =
  makePureEtsLoader()('entry/src/main/ets/window/DownloadFabLayoutPolicy.ets');
for (const [w,h] of [[520,248],[568,320],[640,320],[680,360],[720,340],[740,360],[812,375],[844,390],[932,430],[1024,512]]) {
  const original=new ShoreLayout(w,h,0,28,false), phone=new ShoreLayout(w,h,0,28,true);
  assert.equal(phone.sidePanel,true);assert.equal(original.sidePanel,false);
  assert.equal(phone.showLibrary,false); assert.equal(phone.centerPanel,false);
  assert.ok(phone.navBottom<original.navBottom);
  assert.equal(phone.panelTop,phone.panelBottom);assert.equal(phone.panelEnd,phone.panelTop);
  assert.equal(phone.panelMax+phone.panelTop+phone.panelBottom,h);
  assert.ok(phone.width-phone.panelEnd-phone.panel>=phone.navLeft+phone.navWidth+10-1e-6);
  assert.ok(phone.icon+84+phone.pad*2<=phone.panel);
  // 极矮窗口也要给两行正文和封面分别留足空间，收放时仍对齐同一张贴图。
  const room=phone.panelMax-phone.launch-phone.titleHeight-(phone.tight?86+phone.pad:91+2*phone.pad);
  assert.ok(phone.titleHeight>=29 && phone.titleHeight<=(phone.tight?36:48));
  assert.ok(room>=Math.max(phone.icon,44));
  assert.ok(Math.abs(phone.railTitleY+(room+phone.titleHeight)/2-54)<1e-6);
  assert.ok(phone.navWidth>=156 && phone.navWidth<=248);
  assert.equal(phone.rail-2*phone.pad,phone.launch);
  assert.ok(phone.toolsInMenu || phone.toolInset+136<phone.navLeft);
  const saved=Fab.initial(w,h,28);
  for(const width of [phone.panel,phone.rail]){
    const reserved=phone.panelEnd+width, visible=Fab.displayX(saved.x,w,reserved);
    assert.ok(visible+size<w-reserved,'悬浮球遮挡侧栏');
    assert.equal(Fab.finishDrag(visible,saved.y,w,h,28,reserved).x,saved.x);
    assert.equal(Fab.displayX(saved.x,w,0),saved.x,'切页后恢复正常位置');
    assert.equal(Fab.displayX(16,w,reserved),16);
  }
}
const legacy = new ShoreLayout(827,374,0,28,true,false);
assert.equal(legacy.sidePanel,true);
assert.equal(legacy.panelBottom,legacy.panelTop+52+28);
assert.ok(legacy.toolY+44<=374-52-28);
for (const [w,h,top,bottom] of [[520,240,0,28],[450,300,0,28],[640,208,0,28],[560,280,65,60],[827,374,104,114]]) {
  const small=new ShoreLayout(w,h,top,bottom,true);
  assert.equal(small.sidePanel,false);assert.equal(small.showLibrary,false);
  assert.ok(small.panelMax>0 && small.panel>0);
}
for (const [w,h] of [[390,844],[374,827],[540,960]]) {
  assert.deepEqual(new ShoreLayout(w,h,32,28,true),new ShoreLayout(w,h,32,28,false));
}
const tablet=new ShoreLayout(1312,862,40,27,false);
assert.equal(tablet.showLibrary,true);assert.equal(tablet.navBottom,35);
assert.equal(tablet.panelBottom,35);assert.equal(tablet.centerPanel,false);
for(let bits=0;bits<64;bits++) {
  const flags=Array.from({length:6},(_,i)=>Boolean(bits&(1<<i)));
  const work=sceneWork(...flags);
  assert.equal(work===SceneWork.Draw,bits===15);
  assert.equal(work===SceneWork.Release, !flags[0] || flags[5]);
  if (flags[0] && !flags[5] && bits!==15) assert.equal(work, SceneWork.Sleep);
}
const Home = loadActionComponent('entry/src/main/ets/pages/tabs/HomeTab.ets','HomeTab',{
  methods:['primaryClick_','primaryEnabled_','canLaunch','noVersionInstalled','launchButtonActive','summary_'],
  dependencies:{mods:{resolveInstalledGameId:()=>'26.3'},'../../components/StoreManagerUiPolicy':makePureEtsLoader()('entry/src/main/ets/components/StoreManagerUiPolicy.ets')}
});
const page = new Home(), events=[];
Object.assign(page,{availableVersions:[], isRunning:false, mcDownloading:false, jdkReady:false, storeManager:false,
  onLaunch:()=>events.push('launch'),onGoDownload:()=>events.push('download'),onManagerAction:()=>events.push('manager')});
page.primaryClick_(); page.availableVersions=['long instance']; page.primaryClick_();
page.mcDownloading=true; assert.equal(page.primaryEnabled_(),false); page.primaryClick_();
page.mcDownloading=false; page.isRunning=true; page.primaryClick_();
page.isRunning=false; page.storeManager=true; page.managerAction='download'; page.primaryClick_();
page.managerAction='checking'; page.primaryClick_();
assert.deepEqual(events,['download','launch','manager']);
// 真实的单模组摘要曾丢失末尾单位，窄卡片仅压缩间距，未改竖屏或实例元数据。
Object.assign(page,{storeManager:false,layout:mate,jdkReady:true,heroLoaderText:()=>'Fabric',installedModsCount:1});
assert.equal(page.summary_(),'26.3 · Fabric · 1个模组');
page.installedModsCount=326;
assert.equal(page.summary_(),'26.3 · Fabric · 326个模组');
page.layout=new ShoreLayout(374,827,34,28,true);
assert.equal(page.summary_(),'26.3 · Fabric · 326 个模组');
console.log('PASS 首页命名、横竖屏面板与导航避让、64 种可见性、下载/自检/商店准入');

// 复用 ArkUI 声明接收器，执行手势本身和实际面板。仅替换平台绘制、动效与图片解码。
const ui=actionUiReceiver(), g=ui.globals;
g.WordBreak={BREAK_ALL:1};
// 编译器打印容器结束后的首个链式修饰符时会将其拆成一条独立声明。
g.id=value=>g.Row().id(value);
g.alignItems=value=>g.Column().alignItems(value);
const id=name=>ui.records.find(row=>row.modifiers.id?.[0]===name)?.modifiers;
const tap=name=>{const action=id(name)?.onClick?.[0];assert.equal(typeof action,'function',name);action();};
let reduced=false;
const Side=loadActionComponent('entry/src/main/ets/components/shore/ShoreSidePanel.ets','ShoreSidePanel',{
  render:true,dependencies:{commons:{AppIconName:{Play:1}},'../AppIcon':{AppIcon:g.AppIcon},'./ShorePolicy':policy,'../UiMotion':{UiMotion:{reduced:()=>reduced}}},
  globals:{...g,TextAlign:{Center:1},LineBreakStrategy:{BALANCED:2},Divider:g.Row,Scroll:g.Column,
    EdgeEffect:{None:0},BarState:{Auto:1},Color:{Transparent:'clear'},Curve:{EaseOut:'ease'},PanDirection:{Horizontal:'x',Left:'l',Right:'r',Vertical:'y'},PanGesture:g.Button,
    GestureControl:{GestureType:{PAN_GESTURE:'pan'}}}
});
const view=new Side(), timings=[];
Object.assign(view,{layout:mate,folded:false,grip:'side-grip',avatar:()=>{},tools:()=>{},arrows:()=>{},cover:()=>{},metadata:()=>{},extra:()=>{},getUIContext:()=>({
  animateTo(options,action){timings.push(options.duration);action();}
})});
view.build();
const pan=ui.records.find(row=>row.args[0]?.direction==='x');
assert.equal(pan.args[0].fingers,1);assert.ok(pan.args[0].distance>0);
assert.ok(id('shore-side-panel').priorityGesture);
// 仅本次被面板命中的系统横向滑动退出，点击、纵滚和自定义滑动仍可识别。
const stopped=[];
const recognizer=(kind,dir,builtIn)=>({isBuiltIn:()=>builtIn,getType:()=>kind,getDirection:()=>dir,
  preventBegin:()=>stopped.push(dir)});
id('shore-side-panel').onTouchTestDone[0]({},[recognizer('pan','x',true),recognizer('pan','x',false),
  recognizer('pan','y',true),recognizer('tap','button',true),recognizer('pan','r',true)]);
assert.deepEqual(stopped,['x','r']);
const fire=(key,offsetX=0,velocityX=0)=>pan.modifiers['onAction'+key][0]({offsetX,velocityX});
fire('Start',7); fire('Update',42);assert.equal(view.width_(),mate.panel-42);
fire('End',42);assert.equal(view.folded,false);
fire('Start',8);
// 慢滑全过程中右下角和高度锁定，缩成正方形时仍是同一个按钮，图标尺寸连续单调。
let beforeIcon=mate.icon;
for (let x=8; x<=220; x++) {
  fire('Update',x);
  assert.equal(view.folded,false);assert.ok(view.inner_()>=mate.launch);
  const left=mate.width-mate.panelEnd-view.width_()+mate.pad;
  assert.ok(Math.abs(left+view.inner_()-(mate.width-mate.panelEnd-mate.pad))<1e-6);
  const icon=mate.icon*view.iconScale_();
  assert.ok(icon<=beforeIcon && beforeIcon-icon<2.2 && icon>=36-1e-6);beforeIcon=icon;
}
assert.equal(view.inner_(),mate.launch);assert.equal(view.expandedInput_(),false);
fire('Update',95);const midway=view.iconScale_();fire('Update',75);fire('Update',95);
assert.equal(view.iconScale_(),midway);
fire('Update',1000);assert.equal(view.width_(),mate.rail);
fire('Cancel');assert.equal(view.width_(),mate.panel);assert.equal(view.expandedInput_(),true);
fire('Start',10);fire('End',60);assert.equal(view.folded,true);
fire('Start',-9);fire('Update',-31);fire('End',-31,500);assert.equal(view.folded,true);
fire('Start',-9);fire('End',-20,-440);assert.equal(view.folded,false);
fire('Start',9);view.reset_();fire('End',108);assert.equal(view.folded,false);
reduced=true;tap('shore-panel-grip');assert.equal(view.width_(),mate.rail);assert.equal(timings.at(-1),0);
ui.clear();view.build();assert.equal(id('shore-side-panel').position[0].x+id('shore-side-panel').width[0],mate.width-mate.panelEnd);
tap('shore-panel-grip');assert.equal(view.folded,false);

const icons=new Proxy({},{get:(_,key)=>String(key)}),images=[],avatars=[];
const Panel=loadActionComponent('entry/src/main/ets/pages/tabs/HomeTab.ets','HomeTab',{
  methods:['Version_','SideArrows_','SideTools_','SideMetadata_','SideExtra_','VersionImage_','VersionDetail_','VersionArrow_','Avatar_','primaryIcon_',
    'Appearance_','Messages_','LaunchButton','stepVersion_','avatarLetter','primaryClick_','primaryEnabled_',
    'heroVersionText','noVersionInstalled','launchButtonActive','canLaunch','summary_','launchButtonText',
    'statusDetailText','StoreExtra_'],render:true,
  dependencies:{'../../components/shore/ShorePolicy':policy,'../../components/AppIcon':{AppIcon:g.AppIcon},
    '../../components/StoreManagerUiPolicy':makePureEtsLoader()('entry/src/main/ets/components/StoreManagerUiPolicy.ets'),
    '../../components/LoaderCatalog':{resolveInstalledVersionCategory:(dir,name)=>dir+'/'+name},
    '../../components/VersionBlockIcon':{VersionBlockIcon:v=>images.push(v)},
    '../../components/MinecraftHeadAvatar':{MinecraftHeadAvatar:v=>avatars.push(v)},
    commons:{AppIconName:icons},mods:{resolveInstalledGameId:()=>'26.3',getModpackIconPath:(dir,name)=>dir+'/'+name+'/icon.png'}},
  globals:{...g,$r:x=>x,Divider:g.Row,SymbolGlyph:g.Text,Scroll:g.Column,TextAlign:{Center:1},LineBreakStrategy:{BALANCED:2},EdgeEffect:{None:0},BarState:{Auto:1}}
});
const panel=new Panel(),actions=[];
Object.assign(panel,{layout:mate,availableVersions:['A','B','C'],mcVersion:'A',mcDir:'/root',accountUsername:'玩家',
  accountUuid:'id',accountSkinUrl:'skin',theme:{},isRunning:false,mcDownloading:false,selecting_:false,sideFolded:false,
  installedModsCount:6,jdkReady:true,storeManager:false,unreadBadge:'1',heroLoaderText:()=>'Fabric',
  onOpenAccountList:()=>actions.push('account'),onOpenMessages:()=>actions.push('messages'),
  onOpenAppearance:()=>actions.push('appearance'),onLaunch:()=>actions.push('launch'),
  onOpenVersionManager:()=>actions.push('list'),onOpenVersionDetail:()=>actions.push('detail')});
function renderSide(folded=false){
  ui.clear();
  Object.assign(view,{folded,instance:panel.heroVersionText(),player:panel.accountUsername,actionIcon:panel.primaryIcon_(),
    actionLabel:panel.storeManager?panel.managerLabel:panel.launchButtonText(),actionEnabled:panel.primaryEnabled_(),
    store:panel.storeManager,avatar:()=>panel.Avatar_(),tools:()=>panel.SideTools_(),arrows:()=>panel.SideArrows_(),
    cover:()=>panel.VersionImage_(),metadata:()=>panel.SideMetadata_(),extra:()=>panel.SideExtra_(),
    onPick:()=>panel.onOpenVersionManager(),onAccount:()=>panel.onOpenAccountList(),onPrimary:()=>panel.primaryClick_()});
  view.build();
  for(const control of ['shore-side-account','shore-version-cover','shore-side-version','shore-side-launch'])
    assert.equal(ui.records.filter(row=>row.modifiers.id?.[0]===control).length,1,control);
}
renderSide();
for(const name of ['shore-version-cover','shore-side-version','shore-version-detail','shore-side-account','shore-appearance',
  'home-messages','shore-side-launch']) tap(name);
assert.deepEqual(actions,['list','list','detail','account','appearance','messages','launch']);
assert.equal(images[0].iconIdPrefix,'home-version-icon');
assert.deepEqual([images[0].iconSize,images[0].overrideImagePath,images[0].category],[mate.icon,'/root/A/icon.png','/root/A']);
assert.ok(ui.records.some(row=>row.args[0]==='sys.symbol.slider_horizontal_2'));
assert.ok(ui.records.some(row=>row.args[0]==='app.media.shore_shirt'));
assert.equal(avatars[0].skinUrl,'skin');
let confirm;
panel.onSelectVersion=name=>new Promise(resolve=>{actions.push(name);confirm=resolve;});
const pending=panel.stepVersion_(-1);assert.equal(panel.primaryEnabled_(),false);
panel.primaryClick_();await panel.stepVersion_(1);
assert.deepEqual(actions.slice(7),['C']);confirm(false);await pending;
assert.equal(panel.mcVersion,'A');assert.equal(panel.primaryEnabled_(),true);
tap('shore-next');assert.deepEqual(actions.slice(7),['C','B']);confirm(true);await Promise.resolve();
renderSide(true);
for(const name of ['shore-side-account','shore-side-version','shore-side-launch'])tap(name);
assert.deepEqual(actions.slice(-3),['account','list','launch']);
assert.equal(view.expandedInput_(),false);assert.equal(id('shore-side-launch').height[0],view.inner_());
// 真机窄栏的首字母曾压住灰色把手。实际绘制边界要与居中文字有间隙，点击区仍覆盖原宽度。
const gripBar=ui.records.find(row=>row.modifiers.backgroundColor?.[0]===view.grip).modifiers;
const gripHit=id('shore-panel-grip').width[0];
const foldedTitle=ui.records.find(row=>row.type==='detached-width' && row.args[0]<mate.rail && row.modifiers.opacity?.[0]===1);
assert.equal(gripHit,16);assert.ok(foldedTitle);
assert.ok((gripHit+gripBar.width[0])/2+gripBar.translate[0].x+2<=(mate.rail-foldedTitle.args[0])/2);
const iconAnchor=ui.records.find(row=>row.modifiers.markAnchor);
assert.deepEqual(iconAnchor.modifiers.position,[{x:'50%',y:'50%'}]);
assert.deepEqual(iconAnchor.modifiers.markAnchor,[{x:mate.icon/2,y:mate.icon/2}]);
assert.equal(images[1].iconSize,mate.icon);assert.equal(view.iconScale_()*mate.icon,36);assert.equal(images[1].overrideImagePath,images[0].overrideImagePath);
// 执行两种卡片的真实文字声明。这里核对完整输入和断行约束，字形排版由设备验证。
function assertTitles(name,count) {
  const titles=ui.records.filter(row=>row.type==='Text' && row.args[0]===name);
  assert.equal(titles.length,count);
  for(const {modifiers:m} of titles) {
    assert.deepEqual(m.maxLines,[2]);assert.deepEqual(m.wordBreak,[g.WordBreak.BREAK_ALL]);
    assert.ok(m.minFontSize[0]<m.maxFontSize[0]);assert.equal(m.textOverflow[0].overflow,g.TextOverflow.Ellipsis);
  }
}
for(const name of ['fabric-loader-0.20.1-26.4.1','1.20.1-forge-47.3.0-2','生存联机・第 03 周目','Test_'+'长'.repeat(60)]) {
  panel.mcVersion=name;panel.availableVersions=[name];renderSide();
  assertTitles(name,2);
  assert.ok(ui.records.some(row=>row.type==='Text' && row.args[0]==='26.3 · Fabric · 6个模组'));
  view.layout=panel.layout=new ShoreLayout(568,320,0,28,true);renderSide();assertTitles(name,2);
  for(const [w,h] of [[374,827],[375,667],[450,300],[1024,768]]) {
    panel.layout=new ShoreLayout(w,h,0,28,true);ui.clear();panel.Version_();assertTitles(name,1);
    assert.ok(id('shore-version').accessibilityText[0].includes(name));
  }
  view.layout=panel.layout=mate;renderSide();
}
assert.equal(id('shore-next'),undefined);assert.equal(id('shore-previous'),undefined);
panel.availableVersions=[];panel.mcVersion='';renderSide();
assert.equal(id('shore-version-detail'),undefined);
assert.equal(id('shore-side-launch').accessibilityText[0],'去下载');
Object.assign(panel,{storeManager:true,managerAction:'session',managerLabel:'返回现有游戏 / 退出',
  onManagerAction:()=>actions.push('session')});
renderSide();tap('shore-side-launch');assert.equal(actions.at(-1),'session');
console.log('PASS 面板横拖、取消、吸附、原图标和封面、版本与配置回调、选中确认和两态主行动');

// 普通状态连拖动识别器都不创建，防止手势回调虽返回、底层的 Tabs 已经输掉本次竞争。
const scenery=actionUiReceiver(), surface=scenery.globals;
let pans=0,pinches=0,taps=0;
const TouchLayer=loadActionComponent('entry/src/main/ets/components/shore/ShoreScene.ets','ShoreTouchLayer',{
  methods:['build','ViewGestures_','tap_'],render:true,
  globals:{...surface,GestureMode:{Exclusive:1},GestureGroup:surface.Row,TapGesture:()=>{taps++;return surface.Row();},
    PanGesture:()=>{pans++;return surface.Row();},PinchGesture:()=>{pinches++;return surface.Row();}}
});
const touch=new TouchLayer();touch.watch=false;touch.build();assert.deepEqual([pans,pinches,taps],[0,0,1]);
touch.watch=true;touch.build();assert.deepEqual([pans,pinches,taps],[1,1,3]);
console.log('PASS 首页背景保留原生翻页，观景手势与面板内置滑动竞争分开处理，标题使用完整实例名');

// 直接执行场景菜单声明和发送路径，检查主题位与暂停、竿、皮肤隐藏位同时存在的情况。
const toolsUi=actionUiReceiver(), tools=toolsUi.globals,chosen=[];
const Tools=loadActionComponent('entry/src/main/ets/components/shore/ShoreControls.ets','ShoreControls',{
  methods:['LightMenu','lightLabel'],render:true,
  globals:{...tools,Menu:tools.Column,MenuItemGroup:tools.Column,MenuItem:tools.Button}});
const control=Object.assign(new Tools(),{layout:mate,light:3,boat:true,onSceneChoice:key=>chosen.push(key)});
control.LightMenu();assert.equal(control.lightLabel(),'月夜');
const items=toolsUi.records.filter(v=>v.modifiers.id?.[0]?.startsWith('shore-'));
for(const m of items)m.modifiers.onClick[0]();
assert.deepEqual(chosen,['meadow','boat','none','auto','mist','day','sunset','night']);
assert.deepEqual(items.filter(v=>v.modifiers.selected[0]).map(v=>v.args[0].content),['湖上小舟','月夜']);
toolsUi.clear();control.plain=true;control.LightMenu();
const backgroundOnly=toolsUi.records.filter(x=>x.type==='Button');
assert.deepEqual(backgroundOnly.map(v=>v.args[0]?.content),['花岸垂钓','湖上小舟','无背景']);
assert.deepEqual(backgroundOnly.map(v=>v.modifiers.selected[0]),[false,false,true]);
toolsUi.clear();control.plain=false;control.automatic=true;control.LightMenu();
assert.deepEqual(toolsUi.records.filter(v=>v.modifiers.selected?.[0]).map(v=>v.args[0].content),['湖上小舟','跟随明暗']);

// 真实画廊声明与事件。三种背景、两套四时段图片以及纯色关闭模型时的交互都由父页面持有。
{
  const wall=actionUiReceiver(),g=wall.globals;let selected=[];
  const Gallery=loadActionComponent('entry/src/main/ets/components/shore/ShoreGallery.ets','ShoreGallery',{
    render:true,methods:['preview_','selected_','Tile_','build'],
    dependencies:{commons:{AppIconName:icons},'../AppIcon':{AppIcon:g.AppIcon},'../AnimatedPillBar':{AnimatedPillBar:g.AppRoundIconButton}},
    globals:{...g,Blank:g.Row,TextAlign:{Center:1},ButtonType:{Normal:0},ImageFit:{Cover:1},Color:{Transparent:0},
      $r:r=>r,VerticalAlign:{Top:0},Alignment:{TopEnd:2},id:id=>g.Button().id(id)}});
  const view=Object.assign(new Gallery(),{theme:{},plain:false,boat:false,automatic:true,light:3,saving:false,
    onChoice:value=>selected.push(value)});
  const render=()=>{wall.clear();view.build();};
  const find=id=>wall.records.find(x=>x.modifiers.id?.[0]===id).modifiers;
  const pills=()=>wall.records.find(x=>x.type==='AppRoundIconButton')?.args[0];
  for(const [n,light] of ['day','sunset','mist','night'].entries()){
    view.light=n;render();
    assert.deepEqual(wall.records.filter(x=>x.type==='Image').map(x=>x.args[0]),
      ['app.media.shore_meadow_'+light,'app.media.shore_boat_'+light]);
    assert.equal(pills().selectedIndex,0);
    view.automatic=false;render();
    assert.equal(pills().labels[pills().selectedIndex],['晴日','夕照','朝雾','月夜'][n]);view.automatic=true;
  }
  find('gallery-meadow').onClick[0]();find('gallery-boat').onClick[0]();find('gallery-none').onClick[0]();
  for(let n=0;n<5;n++)pills().onSelect(n);
  assert.deepEqual(selected,['boat','none','auto','mist','day','sunset','night']);
  view.plain=true;view.boat=true;render();
  assert.equal(pills(),undefined);assert.match(find('gallery-none').accessibilityText[0],/已选择/);
  find('gallery-boat').onClick[0]();assert.equal(selected.at(-1),'boat');
  view.saving=true;render();find('gallery-meadow').onClick[0]();assert.equal(selected.at(-1),'boat');
  console.log('PASS 背景画廊、八张原生预览、纯底色收起光照、自动与四时段选择');
}
// 画廊关掉场景时不创建壁纸，也不等不存在的首帧；标签宿主始终只生成一次。
{
  const root=actionUiReceiver(),g=root.globals,scenes=[],screens=[];
  const Layer=loadActionComponent('entry/src/main/ets/pages/Index.ets','Index',{
    methods:['LauncherLayers_','build'],render:true,
    dependencies:{'../components/shore/ShorePolicy':policy,
      '../components/shore/ShoreScene':{ShoreScene:props=>{scenes.push(props);return g.Row();}},
      '../components/startup/StartupSplash':{StartupSplash:p=>screens.push(p)},
      '../runtime/DesktopLaunchSnapshot':{DesktopLaunchSnapshot:{pending:()=>false}},
      '../components/PrivacyConsentDialog':{PrivacyConsentDialog:()=>assert.fail('已完成初始化的首页不能触发新授权')},
      commons:{resolveIsDark:()=>false}},
    globals:{...g,resolveIsDark:()=>false}});
  let controls=0;
  const subject=Object.assign(new Layer(),{theme:{isDark:false,bgPrimary:'base'},LauncherContent_(){controls++;},
    currentTab:0,launcherInitializationComplete_:true,shorePlain_:true,showPrivacy:false,
    startupHomeLaidOut_:true,launcherStartupReady_:true,startupFinished_:false,startupRouteVisible_:true,
    fabViewportWidth:400,fabViewportHeight:768,shoreBoat_:true,shoreLight_:3,
    shoreUnavailable_:false,startupSceneReady_:false,launchDispatching_:false,desktopPreparing:false,isRunning:false,storeHasSession_:false});
  subject.build();assert.equal(controls,1);assert.equal(scenes.length,0);assert.equal(screens.at(-1).sceneReady,true);
  subject.shorePlain_=false;subject.build();assert.equal(controls,2);assert.equal(scenes.length,1);
  assert.equal(screens.at(-1).sceneReady,false);assert.equal(scenes[0].opening,policy.ShoreOpening.Covered);
  subject.startupAlive_=true;scenes[0].onOpeningFrame(true);subject.build();assert.equal(screens.at(-1).sceneReady,true);
  subject.shorePlain_=true;subject.startupFinished_=true;subject.build();assert.equal(controls,4);
  assert.equal(scenes.length,2);assert.equal(screens.length,3);
}
const snapshots=[];
const Scene=loadActionComponent('entry/src/main/ets/components/shore/ShoreScene.ets','ShoreScene',{
  methods:['send','work'],dependencies:{'./ShorePolicy':policy,'libentry.so':{default:{
    shoreUpdate:(...snapshot)=>snapshots.push(snapshot),shoreStatus:()=>1}}}});
const scene=Object.assign(new Scene(),{alive:true,foreground:true,host:true,home:true,painted:true,channel:2,accountReady:true,
  blocked:false,releaseNow:false,heldByGame:false,preparingSkin:false,widthPx:844,heightPx:390,compact:true,watch:false,
  skinUrl:'real',pendingSkin:true,light:3,boat:true,willow:true,baseOnly:true,still:true,input:{yaw:0,pitch:0,zoom:1,gestureId:0,posX:0,posY:0}});
scene.send();assert.deepEqual(snapshots.at(-1).slice(3,5),[251,3]);
scene.boat=false;scene.pendingSkin=false;scene.send();assert.deepEqual(snapshots.at(-1).slice(3,5),[59,3]);
scene.home=false;scene.send();assert.equal(snapshots.at(-1)[3]&1,0);
scene.home=true;scene.heldByGame=true;scene.send();assert.equal(snapshots.at(-1)[3]&1,0);
console.log('PASS 主题、时段、暂停与真实皮肤位独立，切页和游戏接管均停绘');

// 像素来源、尺寸和预乘标志必须来自当前解码结果。异步换肤期间不允许旧账号回包覆盖新选择。
{
  const sent=[], pending=new Map();
  const image={PixelMapFormat:{RGBA_8888:7}, AlphaType:{PREMUL:2,UNPREMUL:3}};
  const art=makePureEtsLoader()('entry/src/main/ets/components/OfflineSkinPixels.ets');
  const SceneSkin=loadActionComponent('entry/src/main/ets/components/shore/ShoreScene.ets','ShoreScene',{
    methods:['updateSkin','work'], dependencies:{
      './ShorePolicy':policy,'../OfflineSkinPixels':art,'@kit.ImageKit':{image},
      '../AccountTextureLoader':{loadAccountTexture:name=>new Promise(resolve=>pending.set(name,resolve))},
      'libentry.so':{default:{shoreSkin:(...args)=>{sent.push(args);return 1;}}}}});
  const player=Object.assign(new SceneSkin(),{channel:12,painted:true,alive:true,host:true,foreground:true,home:true,accountReady:true,
    blocked:false,heldByGame:false,releaseNow:false,skinEpoch:0,slim:true,skinUrl:'first',send(){}});
  const pm=(width,height,alphaType)=>({
    getImageInfo:async()=>({size:{width,height},alphaType,pixelFormat:7}),
    readPixelsToBuffer:async dest=>new Uint8Array(dest).set([41,13,20,96])
  });
  const slow=player.updateSkin();
  player.skinUrl='second';
  const current=player.updateSkin();pending.get('second')(pm(1024,1024,2));await current;
  pending.get('first')(pm(64,64,3));await slow;
  assert.equal(sent.length,1);assert.deepEqual(sent[0].slice(2),[1024,1,1]);
  assert.deepEqual(Array.from(sent[0][1].slice(0,4)),[41,13,20,96]);
  player.skinUrl='legacy';const old=player.updateSkin();pending.get('legacy')(pm(64,32,3));await old;
  assert.deepEqual(sent.at(-1).slice(2),[64,0,0]);assert.equal(sent.at(-1)[1].length,64*64*4);
  player.skinUrl='bad';const rejected=player.updateSkin();pending.get('bad')(pm(128,40,3));await rejected;
  assert.equal(sent.length,2);assert.equal(player.pendingSkin,true);
  console.log('PASS 原图、高清、预乘标记、旧版臂型、迟到回包与异常尺寸');
}

// 冷启动使用真实 ShoreScene、宿主开屏和窗口回调。替身只模拟资源、原生交换回执与可控时间。
{
  const { ShoreOpening }=policy;
  const { StartupAssemblyClock }=makePureEtsLoader()('entry/src/main/ets/components/startup/StartupTypes.ets');
  const art=makePureEtsLoader()('entry/src/main/ets/components/OfflineSkinPixels.ets');
  const image={PixelMapFormat:{RGBA_8888:7},AlphaType:{PREMUL:2}};
  const microtasks=()=>new Promise(done=>setImmediate(done));
  function harness(options={}){
    const trace=[],timers=new Map(),skins=new Map(),buffers=[];
    let counter=0,frame=0;
    const schedule=(fn,ms)=>{timers.set(++counter,{fn,ms});return counter;};
    const run=ms=>{
      const item=[...timers].find(([,t])=>t.ms===ms);
      assert.ok(item,'没有计划中的 '+ms+'ms 回调');
      timers.delete(item[0]);item[1].fn();
    };
    const bridge={
      shoreOpen(id,_bytes,w,h){trace.push(['open',id,w,h]);return 8;},
      shoreClose(channel){trace.push(['close',channel]);},
      shoreUpdate(channel,w,h,flags,light){trace.push(['snapshot',flags,light,w,h]);frame=0;},
      shoreStatus:()=>frame,
      shoreSkin(_id,bytes,size,slim){trace.push(['skin',size,bytes[0],slim]);return 1;}
    };
    const Test=loadActionComponent('entry/src/main/ets/components/shore/ShoreScene.ets','ShoreScene',{
      dependencies:{'./ShorePolicy':policy,'../OfflineSkinPixels':art,'@kit.ImageKit':{image},
        '../AccountTextureLoader':{loadAccountTexture(src){
          trace.push(['request',src]);return new Promise(resolve=>skins.set(src,resolve));
        }},'libentry.so':{default:bridge}},
      globals:{XComponentController:class{},setTimeout:schedule,clearTimeout:id=>timers.delete(id)}
    });
    const s=Object.assign(new Test(),{
      host:true,foreground:true,home:false,opening:ShoreOpening.Covered,accountReady:true,
      boat:true,light:3,skinUrl:'account',slim:true,
      getUIContext:()=>({getHostContext:()=>({resourceManager:{
        getRawFileContent(path){trace.push(['pack',path]);return new Promise(done=>buffers.push(done));}
      }})}),
      onOpeningFrame:value=>trace.push(['ready',value]),onUnavailable:value=>trace.push(['unavailable',value]),
      ...options
    });
    s.aboutToAppear();
    const entries=k=>trace.filter(a=>a[0]===k);
    return {s,trace,entries,run,timers,skins,submit:status=>{frame=status;run(32);},
      open:async()=>{for(const cb of buffers.splice(0))cb(new Uint8Array(80));await microtasks();},
      skin:async(key,byte)=>{skins.get(key)({getImageInfo:async()=>({size:{width:64,height:64},pixelFormat:7,alphaType:2}),
        readPixelsToBuffer:async dest=>{new Uint8Array(dest)[0]=byte;}});await microtasks();}};
  }
  // 已进入首页后换号：旧人物必须立即遮住，等 B 的真实帧才重新显示。
  for(const still of [false,true]){
    const h=harness({home:true,opening:ShoreOpening.Live,still}),s=h.s;
    s.controller.change('Live',920,600);await h.open();await h.skin('account',19);h.submit(1);
    assert.equal(s.painted,true);s.skinUrl='B';s.inputsChanged();await microtasks();
    assert.equal(s.painted,false);assert.equal(h.entries('snapshot').at(-1)[1]&1,0);
    await h.skin('B',52);assert.equal(s.painted,false);h.submit(1);assert.equal(s.painted,true);
    s.aboutToDisappear();
  }
  for(const still of [false,true]){
    const h=harness({still}),s=h.s;
    assert.ok(s.mounted);s.controller.change('A',1216,2688);
    assert.equal(h.entries('pack').length,2);assert.equal(h.entries('request').length,1);
    await h.skin('account',17);
    assert.equal(h.entries('open').length,0,'模型读取和皮肤解码可以并行');
    await h.open();assert.deepEqual(h.entries('skin'),[['skin',64,17,1]]);
    assert.deepEqual(h.entries('snapshot'),[['snapshot',137,3,1216,2688]]);
    assert.equal(s.painted,false);h.submit(1);
    assert.equal(s.painted,true);assert.deepEqual(h.entries('ready'),[['ready',true]]);
    assert.equal(h.timers.size,0);assert.equal(s.home,false);
    s.controller.change('A',1216,2688);assert.equal(h.entries('snapshot').length,1);
    s.controller.change('A',2688,1216);assert.equal(h.entries('ready').at(-1)[1],false);
    h.submit(0);assert.equal(s.painted,false);h.submit(1);assert.equal(s.painted,true);
    s.opening=ShoreOpening.Revealing;s.openingChanged();
    assert.deepEqual(h.entries('snapshot').at(-1),['snapshot',still?137:129,3,2688,1216]);
    s.home=true;s.opening=ShoreOpening.Live;s.openingChanged();
    assert.equal(h.entries('open').length,1);assert.equal(h.entries('request').length,1);
    s.home=false;s.syncWork();assert.equal(h.entries('snapshot').at(-1)[1]&1,0);
    s.input.stopForGame();assert.equal(s.mounted,false);assert.equal(h.timers.size,0);
    assert.deepEqual(h.entries('close'),[['close',8]]);
  }
  {
    const h=harness({accountReady:false,skinUrl:''}),s=h.s;
    s.controller.change('B',1200,800);await h.open();
    assert.equal(h.entries('snapshot').length,0,'账号未确定时不能先画默认角色');
    s.skinUrl='account';s.inputsChanged();s.accountReady=true;s.inputsChanged();
    assert.equal(h.entries('request').length,1);assert.equal(h.entries('snapshot').length,0);
    h.run(240);assert.equal(h.entries('snapshot').at(-1)[1],201);
    h.submit(2);assert.equal(s.painted,true);assert.equal(h.entries('ready').at(-1)[1],false);
    await h.skin('account',39);assert.equal(h.entries('snapshot').at(-1)[1],137);
    assert.equal(s.painted,false);h.submit(1);assert.equal(h.entries('ready').at(-1)[1],true);
    s.foreground=false;s.syncWork();assert.equal(h.timers.size,0);assert.equal(h.entries('snapshot').at(-1)[1]&1,0);
    s.foreground=true;s.syncWork();h.submit(1);assert.equal(h.entries('ready').at(-1)[1],true);
    s.aboutToDisappear();assert.equal(s.channel,0);
  }
  {
    const h=harness(),s=h.s;
    s.controller.change('C',1216,2688);await h.open();
    s.input.stopForGame();assert.equal(h.timers.size,0);
    await h.skin('account',33);assert.equal(h.entries('skin').length,0);assert.equal(s.mounted,false);
    assert.ok(!h.entries('ready').some(a=>a[1]));
  }
  {
    const h=harness(),s=h.s;
    s.controller.change('X',1200,800);s.controller.lost('X');
    await h.open();assert.equal(h.entries('open').length,0);
    s.controller.change('Y',800,1200);await h.open();
    s.opening=ShoreOpening.Revealing;s.openingChanged();
    assert.equal(h.entries('snapshot').at(-1)[1],193);
    h.submit(2);assert.equal(s.painted,true);
    await h.skin('account',28);assert.equal(h.entries('snapshot').at(-1)[1],129);
    assert.equal(h.entries('request').length,2);assert.equal(h.timers.size,0);
  }
  {
    const h=harness({skinUrl:''}),s=h.s;
    s.controller.change('D',844,390);await h.open();assert.equal(h.entries('request').length,0);
    assert.equal(h.entries('snapshot').at(-1)[1],137);
    h.submit(-1);assert.equal(h.entries('unavailable').at(-1)[1],true);
    assert.equal(s.channel,0);assert.equal(h.timers.size,0);
  }
  for(const blocked of [{releaseNow:true},{blocked:true},{gameBusy:()=>true},{foreground:false},{host:false}]){
    const h=harness(blocked);assert.equal(h.s.mounted,false);
    h.s.controller.change('blocked',1200,800);assert.equal(h.trace.length,0);
  }
  // 使用生产时钟和生产 vsync 决策。慢背景仅在业务和布局均已就绪后占用有限的前台等待。
  const Splash=loadActionComponent('entry/src/main/ets/components/startup/StartupSplash.ets','StartupSplash',{
    methods:['onVsync_','onActiveChanged_'],dependencies:{'./AxeVoxelScene':{AXE_ASSEMBLY_MS:1120}}
  });
  function splash(reduced=false) {
    const calls=[];
    const s=Object.assign(new Splash(),{mounted_:true,active:true,finished_:false,blankFramePassed_:true,
      ready:true,failed:false,sceneReady:false,reducedMotion:reduced,lastFrameNanos_:0,foregroundMs_:0,
      firstMovementPassed_:true,firstCallbackSent_:false,elapsedMs_:0,exitStartedMs_:-1,exitStartedForegroundMs_:-1,
      hintLevel_:0,assemblyClock_:new StartupAssemblyClock(),scene_:{hasVisiblePixels:true},
      drawFrame_(){},scheduleFrame_(){},stopFrames_(){},onFirstFrame(){calls.push('prepare');},
      onReveal(){calls.push('reveal');},onFinished(){calls.push('finish');}});
    return {s,calls,tick:ms=>s.onVsync_((1+ms)*1e6)};
  }
  for(const reduced of [false,true]){
    const h=splash(reduced);
    let ms=0;
    for(;h.s.elapsedMs_<(reduced?160:1120);ms+=16)h.tick(ms);
    const end=ms-16;assert.deepEqual(h.calls,['prepare']);
    h.s.active=false;h.s.onActiveChanged_();h.tick(ms+4000);h.s.active=true;h.s.onActiveChanged_();
    h.tick(ms+5000);assert.deepEqual(h.calls,['prepare']);
    h.tick(ms+5279);assert.deepEqual(h.calls,['prepare']);
    h.tick(ms+5280);assert.deepEqual(h.calls,['prepare','reveal']);
    assert.equal(h.s.exitStartedForegroundMs_,end+280);
    const final=ms+5280+(reduced?160:380);
    h.tick(final);assert.deepEqual(h.calls,['prepare','reveal']);
    h.tick(final+16);assert.deepEqual(h.calls,['prepare','reveal','finish']);
  }
  {
    const h=splash();h.s.ready=false;h.s.sceneReady=true;
    for(let ms=0;ms<=1300;ms+=20)h.tick(ms);
    assert.deepEqual(h.calls,['prepare']);h.s.ready=true;h.s.failed=true;h.tick(1400);
    assert.deepEqual(h.calls,['prepare']);h.s.failed=false;h.tick(1420);
    assert.deepEqual(h.calls,['prepare','reveal']);
  }
  console.log('PASS 冷启动同纹理预绘、身份和尺寸、慢网与中止、前台预算、减弱动态及输入交接');
}

// 夜景截图曾显示深色字标和衣服消失在星空中。横屏侧栏内仍须按应用面板底色选色。
const headerUi=actionUiReceiver(), chrome=headerUi.globals;
const Header=loadActionComponent('entry/src/main/ets/pages/tabs/HomeTab.ets','HomeTab',{
  methods:['Header_','Messages_','Appearance_'],render:true,
  dependencies:{commons:{AppIconName:icons},'../../components/AppIcon':{AppIcon:chrome.AppIcon}},
  globals:{...chrome,Blank:chrome.Row,id:x=>chrome.Row().id(x),$r:key=>key,ImageFit:{Contain:1},ColorFilter:class{constructor(values){this.values=values;}}}});
for(const [sidePanel,isDark,light,bright,plain=false] of [[false,false,3,true],[false,true,0,false],[true,false,3,false],[true,true,0,true],
  [false,true,0,true,true],[false,false,3,false,true]]){
  headerUi.clear();
  const test=Object.assign(new Header(),{theme:{isDark,textPrimary:'panel'},layout:{sidePanel,width:800,compact:true},
    unreadBadge:'',showUpdateDot:false,light,plain,PageHeader(){},Avatar_(){},panelColor_(){return 'panel';}});
  test.Header_();if(sidePanel){test.Messages_();test.Appearance_();}
  const picture=k=>headerUi.records.find(v=>v.args[0]==='app.media.shore_'+k).modifiers;
  assert.equal(picture('word').fillColor[0],plain?'panel':light===3?'#F4F9FF':'#103343');
  assert.equal(!!picture('shirt').colorFilter,bright);
  assert.equal(headerUi.records.find(v=>v.args[0]?.name==='Notification').args[0].color,
    sidePanel||plain?'panel':light===3?'#F4F9FF':'#103343');
}
console.log('PASS 夜景字标与浮动入口提亮，面板内保留应用主题');
