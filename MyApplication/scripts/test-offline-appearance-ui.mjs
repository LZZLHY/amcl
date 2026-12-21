/** 复用原外观回归中的皮肤像素、官方账号选择、截图与异步状态用例。
 * 下线后的入口拒绝与旧文件保全分别由账号、QA 和发布边界测试覆盖。
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { createHash } from 'node:crypto';
import { makePureEtsLoader } from './lib/load-pure-ets.mjs';
import { environment } from './lib/ets-runtime-fixture.mjs';
import { PROJECT_ROOT, assertExternalOutputPath, resolveWorkspacePath } from './lib/workspace-paths.mjs';

const outputIndex = process.argv.indexOf('--output');
const output = assertExternalOutputPath(outputIndex < 0 ? resolveWorkspacePath('run', 'offline-appearance-ui') : process.argv[outputIndex + 1]);
fs.mkdirSync(output, { recursive: true });
const PIXELS = 'entry/src/main/ets/components/OfflineSkinPixels.ets';
const sources = [PIXELS, 'entry/src/main/ets/components/AccountTextureLoader.ets',
  'entry/src/main/ets/components/AccountListSheet.ets', 'entry/src/main/ets/components/AddAccountSheet.ets',
  'entry/src/main/ets/components/SkinCanvas3D.ets', 'entry/src/main/ets/components/CapePreview.ets',
  'entry/src/main/ets/components/MinecraftHeadAvatar.ets',
  'scripts/test-offline-appearance-ui.mjs'];
const hashes = () => Object.fromEntries(sources.map(file => [file, createHash('sha256').update(fs.readFileSync(path.join(PROJECT_ROOT, file))).digest('hex')]));
const initialHashes = hashes(), groups = [], startedAt = new Date().toISOString();
const pass = label => { groups.push(label); console.log('PASS ' + label); };
const clone = value => JSON.parse(JSON.stringify(value));
const settle = async () => { for (let i = 0; i < 16; i++) await Promise.resolve(); };
const deferred = () => { let resolve; const promise = new Promise(yes => { resolve = yes; }); return { promise, resolve }; };

/** 用不对称坐标色标识不同面，避免常量色测试漏掉水平镜像或左右肢体对调。 */
function pixelsFixture(load) {
  const { normalizePreviewSkinPixels } = load(PIXELS);
  const source = new Uint8Array(64 * 32 * 4);
  for (let y = 0; y < 32; y++) for (let x = 0; x < 64; x++) {
    const p = (y * 64 + x) * 4;
    source[p] = x; source[p + 1] = y; source[p + 2] = (x * 3 + y * 7) & 255; source[p + 3] = 127;
  }
  const original = source.slice(), actual = normalizePreviewSkinPixels(source, 64, 32);
  assert.equal(actual.width, 64); assert.equal(actual.height, 64); assert.equal(actual.pixels.length, 64 * 64 * 4);
  const rgba = (array, x, y) => [...array.slice((y * 64 + x) * 4, (y * 64 + x) * 4 + 4)];
  // 左腿前面从右腿前面翻转；左臂前面独立使用右臂，不能镜像整张64×32纹理。
  assert.deepEqual(rgba(actual.pixels, 20, 52), rgba(source, 7, 20));
  assert.deepEqual(rgba(actual.pixels, 23, 63), rgba(source, 4, 31));
  assert.deepEqual(rgba(actual.pixels, 36, 52), rgba(source, 47, 20));
  assert.deepEqual(rgba(actual.pixels, 39, 63), rgba(source, 44, 31));
  assert.deepEqual(rgba(actual.pixels, 16, 52), rgba(source, 11, 20));
  assert.deepEqual(rgba(actual.pixels, 40, 52), rgba(source, 43, 20));
  assert.deepEqual(rgba(actual.pixels, 0, 48), [0, 0, 0, 0], '不存在的旧版第二层保持透明');
  assert.deepEqual(source, original, '原件像素不能被预览转换写回');
  const modern = new Uint8Array(64 * 64 * 4); modern[4] = 91;
  assert.equal(normalizePreviewSkinPixels(modern, 64, 64).pixels, modern, '现代纹理不重编码');
  assert.throws(() => normalizePreviewSkinPixels(source, 64, 64), /尺寸不匹配/);
}
pixelsFixture(makePureEtsLoader());
pass('64×32不对称UV镜像、原件不变与现代纹理保持');
const opaque = new Uint8Array(64 * 32 * 4).fill(255);
const normalized = makePureEtsLoader()(PIXELS).normalizePreviewSkinPixels(opaque, 64, 32);
assert.equal(normalized.pixels[(8 * 64 + 40) * 4 + 3], 0);
assert.equal(normalized.pixels[(8 * 64 + 8) * 4 + 3], 255);
pass('全不透明旧皮肤的帽子背景不遮盖正脸');
const pixelSource = fs.readFileSync(path.join(PROJECT_ROOT, PIXELS), 'utf8');
const wrongMirror = pixelSource.replace('sx + width - 1 - x', 'sx + x');
assert.notEqual(wrongMirror, pixelSource);
assert.throws(() => pixelsFixture(makePureEtsLoader({}, { [PIXELS]: wrongMirror })), assert.AssertionError);
pass('撤回水平镜像的负对照会被生产像素断言识别');

/** 账号列表必须等待选中/删除的持久Promise，失败时不能预先改主卡或广播成功。 */
{
  const makeAccount = id => ({ id, uuid: id, type: 'msa', isUsable:async()=>true, getDisplayName: () => id,
    getSkinUrl: () => null, getSkinVariant: () => null, getCapeUrl: () => null, getCapeAlias: () => null });
  const state = { selected: 'one', accounts: [makeAccount('one'), makeAccount('two')], failure: false,
    barrier: deferred(), selectCalls: 0, removeCalls: 0, summaries: [] };
  const manager = { list: () => [...state.accounts], getSelectedId: () => state.selected,
    // 当前卡只能展示已选且可读取的身份，不能把其他账号误当成用户的选择。
    getAvailableSelection: () => state.accounts.find(row => row.id === state.selected),
    findById: id => state.accounts.find(row => row.id === id),
    select: async id => { state.selectCalls++; await state.barrier.promise; if (state.failure) throw new Error('disk rejected'); state.selected = id; },
    remove: async id => { state.removeCalls++; await state.barrier.promise; if (state.failure) throw new Error('disk rejected'); state.accounts = state.accounts.filter(item => item.id !== id); } };
  const env = environment({ commons: { DeviceForm: { PHONE: 'phone' }, Breakpoint: { SM: 'sm' } },
    imports: { feature_core: { getTaskActivityOwner: () => ({ recordSummary: async (...args) => { state.summaries.push(args); } }) },
      account: { getAccountManager: () => manager,
    AccountType: { MICROSOFT: 'msa' } } } });
  const Subject = env.load('entry/src/main/ets/components/AccountListSheet.ets', true).AccountListSheet;
  const subject = new Subject(); let notifications = 0; subject.onAccountsChanged = () => { notifications++; };
  state.selected = 'unavailable';
  subject.aboutToAppear();
  assert.equal(subject.currentId, ''); assert.equal(subject.selectedId, '');
  assert.equal(subject.accounts.length, 2, '不可读取的当前账号不隐藏其他可切换账号');
  state.selected = 'one'; subject.refresh();
  const selecting = subject.selectAccount('two'); await settle();
  assert.equal(subject.selectedId, 'one'); assert.equal(subject.accountMutationId, 'two'); assert.equal(notifications, 0);
  await subject.removeAccount('one'); assert.equal(state.removeCalls, 0, '等待确认时拒绝并发界面操作');
  state.barrier.resolve(); await selecting;
  assert.equal(subject.selectedId, 'two'); assert.equal(subject.accountMutationId, ''); assert.equal(notifications, 1);
  state.barrier = deferred(); state.failure = true;
  const rejected = subject.selectAccount('one'); state.barrier.resolve(); await rejected;
  assert.equal(subject.selectedId, 'two'); assert.equal(notifications, 1); assert.match(subject.refreshErrorMsg, /切换失败/);
  pass('账号切换等待持久确认，失败保留原选择并提示且不广播成功');
  state.barrier = deferred(); state.failure = false;
  const removing = subject.removeAccount('one'); await settle();
  assert.equal(subject.accounts.length, 2); assert.equal(subject.accountMutationAction, 'remove');
  assert.equal(state.summaries.length, 0, '持久化尚未确认不能记录删除成功');
  state.barrier.resolve(); await removing;
  assert.equal(subject.accounts.length, 1); assert.equal(subject.accountMutationId, ''); assert.equal(notifications, 2);
  assert.deepEqual(state.summaries.map(args => args.slice(0, 3)), [['account', '删除账户', 'success']]);
  subject.aboutToDisappear();
  pass('账号删除等待持久确认才更新列表与通知owner');
}

/** 运行真实模型投影、光栅和发布，只接住系统 PixelMap 和 Canvas 边界。 */
function skinPreview(width, height, density, beforeCreate = async () => {}) {
  const frames = [], draws = [];
  const image = { PixelMapFormat: { RGBA_8888: 1 }, AlphaType: { UNPREMUL: 3, PREMUL: 2 },
    async createPixelMap(buffer, options) {
      const frame = { pixels: new Uint8Array(buffer), ...options.size, released: 0,
        release() { this.released++; } };
      assert.equal(frame.pixels.length, frame.width * frame.height * 4);
      frames.push(frame); await beforeCreate(frame); return frame;
    } };
  const env = environment({ commons: { DiagnosticPolicy: { isDeveloperBuild: () => false } },
    imports: { '@kit.ImageKit': { image }, './AccountTextureLoader': {} },
    globals: { RenderingContextSettings: class {}, CanvasRenderingContext2D: class {} } });
  const Subject = env.load('entry/src/main/ets/components/SkinCanvas3D.ets', true).SkinCanvas3D;
  const view = new Subject();
  Object.assign(view, { _alive: true, _canvasReady: true, _measuredW: width, _measuredH: height,
    _skinW: 64, _skinH: 64, _skinRGBA: new Uint8Array(64 * 64 * 4).fill(255),
    slim: true, getUIContext: () => ({ vp2px: vp => vp * density }),
    ctx: { setTransform() {}, clearRect() {}, drawImage(frame, ...rect) { draws.push({frame, rect}); } } });
  return { view, frames, draws };
}

{
  const {view, frames, draws} = skinPreview(88, 152, 3);
  await view.drawPlayer();
  const f = frames[0], alpha = f.pixels.filter((_, i) => i % 4 === 3);
  assert.deepEqual([f.width, f.height], [264, 456], '按设备密度创建像素缓冲');
  assert.deepEqual(draws[0].rect, [0, 0, 88, 152], '设备像素不能扩大布局');
  assert.equal(f.released, 1); assert.equal(view.ctx.imageSmoothingEnabled, false);
  assert(alpha.some(a => a === 0) && alpha.some(a => a === 255) && alpha.some(a => a > 0 && a < 255));
  for (let i = 0; i < f.pixels.length; i += 4) {
    if (f.pixels[i+3]) assert.equal(f.pixels[i], 255, '半覆盖白色轮廓不得变暗');
  }
  view._dragging = true; await view.drawPlayer(); const drag = frames.at(-1);
  assert(drag.width * drag.height < f.width * f.height);
  view.finishDrag(); await settle();
  assert.equal(draws.at(-1).frame.width, f.width, '手势结束或取消后必须恢复最终清晰度');
  view.slim = false; view._measuredW = 2048; view._measuredH = 3072;
  await view.drawPlayer(); const large = frames.at(-1);
  assert(large.width * large.height <= 262144 && large.width > 100);
  assert(Math.abs(large.width / large.height - 2 / 3) < 0.005);
  pass('预览按密度绘制，轮廓抗锯齿、透明度、手势恢复与大画布预算');
}

// 边缘两侧各覆盖半个像素。若提前把两个面分别平均后混色，共边会出现半透明细缝。
{
  const {view} = skinPreview(1, 1, 1);
  const target = new Uint8Array(16);
  const face = (x0, x1, sx) => ({ p0x:x0, p0y:0, p1x:x1, p1y:0, p2x:x1, p2y:1, p3x:x0, p3y:1,
    sx, sy:0, sw:1, sh:1 });
  view._skinRGBA.set([255, 0, 0, 255, 0, 0, 255, 255, 40, 200, 80, 128]);
  view.rasterizeFaceToBuffer(face(0, 0.5, 0), 0, 0, target, 1, 1, 4);
  view.rasterizeFaceToBuffer(face(0.5, 1, 1), 0, 0, target, 1, 1, 4);
  assert.deepEqual([...target], [255,0,0,255, 0,0,255,255, 255,0,0,255, 0,0,255,255]);
  target.fill(0);
  view.rasterizeFaceToBuffer(face(0, 1, 2), 0, 0, target, 1, 1, 4);
  assert.deepEqual([...target.slice(0, 4)], [40,200,80,128]);
  const original = Uint8Array.of(20,100,40,128);
  const copy = await view.cacheSkinPixels({ getImageInfo:async()=>({ size:{width:1,height:1},alphaType:2 }),
    readPixelsToBuffer:async buffer=>new Uint8Array(buffer).set(original) });
  assert.deepEqual([...copy.pixels], [40,199,80,128]); assert.deepEqual([...original], [20,100,40,128]);
  pass('共边样本无透底、相邻UV不串色、预乘解码在副本上恢复');
}

{
  // 同一张面上的两种纯色保持最近邻。斜边覆盖只改变几何样本，不模糊内部色块。
  const {view} = skinPreview(4, 1, 1);
  const target = new Uint8Array(64);
  view._skinRGBA.set([12,34,56,255, 200,100,10,255]);
  view.rasterizeFaceToBuffer({ p0x:0,p0y:0,p1x:4,p1y:0,p2x:4,p2y:1,p3x:0,p3y:1,sx:0,sy:0,sw:2,sh:1 },
    0, 0, target, 4, 1, 4);
  for (let i=0;i<16;i++) assert.deepEqual([...target.slice(i*4,i*4+4)], i<8?[12,34,56,255]:[200,100,10,255]);
  pass('像素图案在面内无插值');
}

{
  // 等待 PixelMap 的间隙发生换肤、改变尺寸、关闭或结束手势，旧帧不得覆盖新状态。
  for (const action of ['skin','resize','close','end']) {
    const wait = deferred();
    const {view,frames,draws} = skinPreview(88,152,2,() => wait.promise);
    view._dragging = action === 'end'; view.tryDraw();
    assert.equal(frames.length,1);
    if (action === 'skin') { view.skinUrl = ''; view.onInputsChange('skinUrl'); }
    if (action === 'resize') { view._measuredW = 110; view.tryDraw(); }
    if (action === 'close') view.aboutToDisappear();
    if (action === 'end') view.finishDrag();
    wait.resolve(); await settle(); await settle();
    assert.equal(frames[0].released,1); assert(!draws.some(x=>x.frame===frames[0]),action);
    assert.equal(draws.length,action==='close'?0:1,action);
    assert(frames.every(frame=>frame.released===1)); assert.equal(view._drawInProgress,false);
  }
  const {view,frames} = skinPreview(88,152,NaN);
  view.ctx.drawImage=()=>{throw Error('Canvas offline');};
  await assert.rejects(view.drawPlayer(),/Canvas offline/);
  assert.equal(frames[0].released,1); assert.equal(frames[0].width,88);
  pass('旧帧、关闭及绘制失败均归还临时 PixelMap，尾帧按最新尺寸和皮肤绘制');
}

/** 真实预览组件的非布局逻辑：像素读取延后返回，检验publish前的世代围栏。 */
{
  const requests = new Map();
  const env = environment({ commons: { DiagnosticPolicy: { isDeveloperBuild: () => false } },
    imports: { '@kit.ImageKit': { image: {} }, './AccountTextureLoader': { loadAccountTexture: source => {
      const request = deferred(); requests.set(source, request); return request.promise;
    } } }, globals: { RenderingContextSettings: class {}, CanvasRenderingContext2D: class {} } });
  const Subject = env.load('entry/src/main/ets/components/SkinCanvas3D.ets', true).SkinCanvas3D;
  const subject = new Subject(); subject.skinUrl = 'amcl-texture:A'; subject.aboutToAppear();
  const pixelsA = deferred();
  requests.get('amcl-texture:A').resolve({ getImageInfo: async () => ({ size: { width: 64, height: 64 } }),
    readPixelsToBuffer: async buffer => { await pixelsA.promise; new Uint8Array(buffer).fill(11); } });
  await settle();
  subject.skinUrl = 'amcl-texture:B'; subject.onInputsChange('skinUrl');
  requests.get('amcl-texture:B').resolve({ getImageInfo: async () => ({ size: { width: 64, height: 64 } }),
    readPixelsToBuffer: async buffer => { new Uint8Array(buffer).fill(77); } });
  await settle(); assert.equal(subject._skinRGBA[0], 77);
  pixelsA.resolve(); await settle(); assert.equal(subject._skinRGBA[0], 77, '旧像素读取不能覆盖新账号');
  subject.skinUrl = ''; subject.onInputsChange('skinUrl');
  assert.equal(subject._skinRGBA.length, 64 * 64 * 4, '无自定义皮肤仍建立程序化默认RGBA');
  subject.aboutToDisappear();
  pass('3D预览的迟到像素读取不串账号，默认RGBA不被空来源拦截');
}
{
  const requests = new Map(), pendingCrop = deferred(); let retired = 0;
  const env = environment({ imports: { '@kit.ImageKit': { image: {} }, './AccountTextureLoader': { loadAccountTexture: source => {
    const request = deferred(); requests.set(source, request); return request.promise;
  } } }, globals: { RenderingContextSettings: class {}, CanvasRenderingContext2D: class {} } });
  const Subject = env.load('entry/src/main/ets/components/CapePreview.ets', true).CapePreview;
  const subject = new Subject();
  const staleCrop = { release: async () => { retired++; } }, activeCrop = {};
  subject.cropCapePM = async original => original.name === 'A' ? pendingCrop.promise : activeCrop;
  subject.capeUrl = 'amcl-texture:A'; subject.aboutToAppear(); requests.get(subject.capeUrl).resolve({ name: 'A' }); await settle();
  subject.capeUrl = 'amcl-texture:B'; subject.onUrlChange(); requests.get(subject.capeUrl).resolve({ name: 'B' }); await settle();
  pendingCrop.resolve(staleCrop); await settle();
  assert.equal(subject._capePM, activeCrop); assert.equal(retired, 1);
  subject.aboutToDisappear();
  pass('披风裁剪过期结果退役，不能覆盖新的披风');
}
{
  let remoteRequests = 0;
  const env = environment({ commons: { getRemotePixelMap: async () => { remoteRequests++; return null; } },
    imports: { '@kit.ImageKit': { image: {} }, './AccountTextureLoader': { loadAccountTexture: async () => null,
      isLocalAccountTexture: source => source.startsWith('amcl-texture:') } } });
  const Subject = env.load('entry/src/main/ets/components/MinecraftHeadAvatar.ets', true).MinecraftHeadAvatar;
  const subject = new Subject(); subject.uuid = '00000000-0000-4000-8000-000000000000'; subject.skinUrl = 'amcl-texture:missing';
  subject.aboutToAppear(); await settle(); assert.equal(remoteRequests, 0); assert.equal(subject.pixelMap, null);
  subject.aboutToDisappear();
  pass('本地头像失败不泄漏到第三方UUID头像请求');
}

assert.deepEqual(hashes(), initialHashes, '测试执行期间生产源码不能被改写');
fs.writeFileSync(path.join(output, 'receipt.json'), JSON.stringify({ schemaVersion: 1, startedAt,
  completedAt: new Date().toISOString(), status: 'PASS', groups, sourceHashes: initialHashes,
  limitations: ['未执行ArkUI Builder', '未进行SDK编译', '未进行设备界面验收'] }, null, 2) + '\n');
console.log('PASS account appearance UI host regressions; receipt=' + path.join(output, 'receipt.json'));
