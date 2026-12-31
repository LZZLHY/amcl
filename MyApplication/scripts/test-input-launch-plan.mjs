/**
 * 输入启动子契约的生产纯模块与私有快照回归。
 * 版本/槽判断取真实GraphicsGameFacts，故意用可重命名实例及L2+GLFW证明输入身份独立。
 * 文件、账户与进程边界沿既有布局fixture隔离；不把这些宿主测试称为真实consumer Ready。
 */
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import { makePureEtsLoader } from './lib/load-pure-ets.mjs';
import { fixture } from './lib/game-layout-fixture.mjs';

const load = makePureEtsLoader();
const { graphicsGameFacts } = load('launch/src/main/ets/GraphicsGameFacts.ets');
const { resolveInputPlan, serializeInputPlan, parseInputPlan, inputPlanMatchesRuntime, InputAbi,
  INPUT_PLAN_SCHEMA } = load('launch/src/main/ets/ResolvedInputPlan.ets');
const plans = [];
for (const [libraries, slot, abi, window] of [
  [['org/lwjgl/lwjgl/lwjgl/2.9.4/lwjgl-2.9.4.jar'], 'LWJGL2', InputAbi.LWJGL2, 'GLFW'],
  [['org/lwjgl/lwjgl/3.2.2/lwjgl-3.2.2.jar'], 'LWJGL322', InputAbi.GLFW, 'GLFW'],
  [['org/lwjgl/lwjgl/3.4.3/lwjgl-3.4.3.jar'], 'LWJGL3', InputAbi.GLFW, 'GLFW'],
  [['org/lwjgl/lwjgl/3.4.3/lwjgl-3.4.3.jar', 'org/lwjgl/lwjgl-sdl/3.4.3/lwjgl-sdl-3.4.3.jar'],
    'LWJGL3', InputAbi.SDL3, 'SDL3'],
]) {
  const plan = resolveInputPlan(graphicsGameFacts(libraries, 'renamed-instance'), '/leased/java/' + slot);
  assert.equal(plan.abi, abi);
  assert.equal(plan.lwjglSlot, slot);
  assert.equal(plan.windowProvider, window);
  assert.equal(plan.javaSlotDirectory, '/leased/java/' + slot);
  assert.equal(inputPlanMatchesRuntime(plan, slot, window), true);
  assert.equal(inputPlanMatchesRuntime(plan, slot, 'unselected-window'), false);
  const wire = serializeInputPlan(plan);
  const restored = parseInputPlan(wire);
  assert.deepEqual(restored, { ...plan, javaSlotDirectory: '' });
  plans.push(wire);
}
assert.throws(() => resolveInputPlan(graphicsGameFacts([
  'org/lwjgl/lwjgl/lwjgl/2.9.4/lwjgl-2.9.4.jar', 'org/lwjgl/lwjgl-sdl/3.4.3/lwjgl-sdl-3.4.3.jar'], 'legacy'), '/leased'), /不兼容/);
assert.throws(() => resolveInputPlan(graphicsGameFacts([], 'unknown'), ''), /不兼容/);
for (const wire of plans) {
  for (const invalid of ['', wire + ';', wire + ';unknown=1', wire.replace('v=v1', 'v=v9'),
    wire.replace('binding=', 'unknown='), wire.replace('abi=', 'abi=unknown'), wire.replace('policy=', 'policy=unknown'),
    wire + ';abi=GLFW', 'x'.repeat(257)]) assert.equal(parseInputPlan(invalid), undefined, invalid);
}
console.log('PASS input plan: same manifest facts, four actual ABI/slot routes, strict wire and L2+GLFW identity');

// 执行完整Builder.build的真实装配/参数发布。这里只替换版本读取、ZIP IO和图形
// 提供者选择边界，输入决议/两契约对账/用户参数合并仍执行生产实现。
let libraries = [];
let snapshotVulkan = false;
let exactGame = '', template = [];
let parses = 0;
let graphicsWindowOverride = '';
let versionJvmArgs = ['-Xlog:gc=off'];
let diagnosticDirectoryWrites = 0;
class Logger { info() {} warn() {} error() {} debug() {} id() { return 0; } }
// 兼容包的准入需要完整快照标识、加载器、窗口与图形需求全部一致。
const recovery = load('launch/src/main/ets/GameCompatibility.ets');
const { LoaderGeneration } = load('launch/src/main/ets/LoaderGenerationRegistry.ets');
// 26.3 的宿主只向 Fabric Knot 注入兼容 JAR，实际 Controlify 身份由其 Mixin 插件选择。
assert.deepEqual(recovery.applyGameCompatibility([], '26.3', LoaderGeneration.FabricKnot, '/test'),
  ['-Dfabric.addMods=' + recovery.gameCompatibilityPath('/test')]);
assert.deepEqual(recovery.applyGameCompatibility([], '26.3', LoaderGeneration.Vanilla, '/test'), []);
const selected = ['26.4-snapshot-1', LoaderGeneration.FabricKnot, 'minecraft-vulkan', 'SDL3',
  'minecraft-26.4-snapshot1-sdl-vulkan-v1'];
assert.equal(recovery.usesVulkanSurfaceRecovery(...selected), true);
for (const [index, other] of [[0, '26.4'], [0, '26.4-rc-1'], [1, 'vanilla'], [2, 'mobilegl'],
  [3, 'GLFW'], [4, 'minecraft-26.3-sdl-vulkan-conservative-v1']]) {
  const args = [...selected];
  args[index] = other;
  assert.equal(recovery.usesVulkanSurfaceRecovery(...args), false);
}
for (const version of ['0.18.6', '0.19.0-rc.1', '', 'unknown', '0.x']) {
  assert.throws(() => recovery.applyVulkanSurfaceRecovery([], '/test', version), /需要 Fabric Loader 0\.19/);
}
for (const version of ['0.19.0', '0.19.5', '0.19.0+build.2', '0.20.0-beta.1']) {
  assert.equal(recovery.applyVulkanSurfaceRecovery([], '/test', version).length, 1);
}
const injected = recovery.applyVulkanSurfaceRecovery(['-ea',
  '-Dfabric.addMods=/opt/other.jar:/test/runtime-compat/amcl-vulkan-recovery-old.jar'], '/test', '0.19.5');
assert.deepEqual(injected, ['-ea', '-Dfabric.addMods=/opt/other.jar:' + recovery.vulkanRecoveryPath('/test')]);
assert.deepEqual(recovery.applyVulkanSurfaceRecovery(injected, '/test', '0.19.5'), injected);

const environment = {
  '@kit.CoreFileKit': { fileIo: {
    mkdirSync: () => { diagnosticDirectoryWrites++; }, statSync: () => ({ size: 0 }),
  } },
  feature_core: { VersionParser: { parse: () => { parses++; return {
    mainClass: (snapshotVulkan || exactGame) ? 'net.fabricmc.loader.impl.launch.knot.KnotClient' : 'net.minecraft.client.main.Main', type: 'release', libraries: [...libraries],
    jvmArgs: [...versionJvmArgs], gameArgs: template.slice(), assetIndex: 'fixture', inheritsFrom: '',
  }; } }, parseLibraryPathGav: makePureEtsLoader({
    commons: { LogTags: {} }, '@kit.NetworkKit': {}, '@kit.CoreFileKit': {}, '@kit.PerformanceAnalysisKit': {},
    '@kit.CryptoArchitectureKit': {}, '../download/DownloadManager': {}, '../download/SourceProber': {},
    './MavenSpecBuilder': {},
  })('feature_core/src/main/ets/modloader/MavenUtils.ets').parseLibraryPathGav },
  commons: { evidenceTextDigest: text => createHash('sha256').update(text).digest('hex'), ActivityLogger: Logger, DiagnosticPolicy: { isDeveloperBuild: () => false }, isMcVersionAtLeast: () => false,
    // 本套件不访问设备CPU；显式提供“未知”事实，CPU参数装配仍执行生产模块。
    collectHostCpuInfo: () => ({ model: '', abi: 'arm64-v8a', logicalIds: [], topology: '', physicalCount: 0, packageCount: 0 }),
    ...load('commons/src/main/ets/utils/JvmArgumentTokens.ets'),
    ...load('commons/src/main/ets/common/GameResolutionPolicy.ets') },
  account: {}, mods: { resolveInstalledMcVersion: () => exactGame ? '26.2' : '1.20.4', resolveInstalledGameId: () => snapshotVulkan ? '26.4-snapshot-1' : (exactGame || '1.20.4'), resolveInstalledLoader: () => 'vanilla' },
  './LaunchNativeBridge': { launchNative: () => ({ getCommonJvmArgs: () => ['-XX:-UseCompressedOops'] }) },
  './GraphicsBackendPlan': { VulkanPolicy: { ALLOW: 'ALLOW' }, resolveGraphicsPlan: input => ({
    lwjglSlot: input.lwjglVersion === 2 ? 'LWJGL2' : (input.needsLwjgl322Slot ? 'LWJGL322' : 'LWJGL3'),
    windowProvider: graphicsWindowOverride || (input.usesSdl3 ? 'SDL3' : 'GLFW'), apiFamily: 'OPENGL',
    profile: snapshotVulkan ? 'minecraft-vulkan' : 'mobilegl', requirementId: snapshotVulkan ? selected[4] : '',
    legacyGlBackendMarker: '', decision: { backendId: 'mobileglues', logLine: 'graph fixture' },
  }), serializeGraphicsPlan: () => 'graph-fixture' },
};
const builderLoad = makePureEtsLoader(environment);
const { LaunchProfileBuilder } = builderLoad('launch/src/main/ets/LaunchProfileBuilder.ets');
function build(custom = '', resolutionPercent = 0) {
  parses = 0;
  const builder = new LaunchProfileBuilder().setFilesDir('/files').setMcDir('/mc').setGameDir('/game')
    .setVersion('renamed-instance').setJdkVersion('17').setCustomJvmArgs(custom)
    .setUsername('Fixture').setUuid('0123-abcd').setUserType('msa').setAccessToken('fixture-only')
    .setResolutionScalePercent(resolutionPercent).setWindowSize(2688, 1216);
  builder.buildClasspath = () => ({ classpath: '/mc/client.jar', jars: ['/mc/client.jar'], missingJars: [] });
  builder.validateAllJarsZipHeader = () => [];
  return { builder, profile: builder.build() };
}
snapshotVulkan = true;
for (const [versions, allowed] of [[['0.18.6'], false], [['0.19.0'], true], [['0.19.5'], true],
  [[], false], [['0.18.6', '0.19.5'], false]]) {
  libraries = ['org/lwjgl/lwjgl-sdl/3.4.2/lwjgl-sdl-3.4.2.jar',
    ...versions.map(v => 'net/fabricmc/fabric-loader/' + v + '/fabric-loader-' + v + '.jar')];
  const { profile, builder } = build();
  if (allowed) assert.ok(profile?.extraJvmArgs.some(arg => arg.includes(recovery.vulkanRecoveryPath('/files'))), builder.getLastBuildError());
  else {
    assert.equal(profile, null);
    assert.match(builder.getLastBuildError(), /升级此实例的 Fabric Loader/);
    assert.ok(builder.getLastContractReport().verdict.violations.some(row => row.code === 'vulkan-recovery-loader'));
  }
}
snapshotVulkan = false;
for (const [library, abi] of [
  ['org/lwjgl/lwjgl/lwjgl/2.9.4/lwjgl-2.9.4.jar', InputAbi.LWJGL2],
  ['org/lwjgl/lwjgl/3.2.2/lwjgl-3.2.2.jar', InputAbi.GLFW],
  ['org/lwjgl/lwjgl/3.4.3/lwjgl-3.4.3.jar', InputAbi.GLFW],
  ['org/lwjgl/lwjgl-sdl/3.4.3/lwjgl-sdl-3.4.3.jar', InputAbi.SDL3],
]) {
  libraries = [library];
  const { profile, builder } = build();
  assert.ok(profile, builder.getLastBuildError());
  assert.equal(parses, 1, '两个子契约必须共享同次版本解析');
  assert.equal(profile.inputPlan.abi, abi);
  assert.equal(profile.inputPlan.javaSlotDirectory, profile.lwjglJarDir);
  assert.equal(profile.extraJvmArgs.includes('-Damcl.gpuWaitDiagnostics=true'), false,
    '任何窗口路线都不能默认安装GPU等待诊断');
  assert.deepEqual(profile.extraJvmArgs.filter(arg => arg.startsWith('-Damcl.input.plan=')),
    ['-Damcl.input.plan=' + profile.inputPlanWire]);
  // 四个实际前端均执行完整Builder装配：显式政策覆盖旧marker，初始游戏参数与政策同源。
  // Native还会按平台接受尺寸作最终校准；这里不能把候选参数当作设备实际图像。
  for (const [percent, width, height] of [[50, 1344, 608], [75, 2016, 912], [100, 2688, 1216]]) {
    const scaled = build('"-Damcl.render.scale=0.6" -Dkeep="a b"', percent).profile;
    assert.ok(scaled);
    assert.equal(scaled.resolutionScalePercent, percent);
    assert.deepEqual(scaled.extraJvmArgs.filter(arg => arg.startsWith('-Damcl.render.scale=')),
      ['-Damcl.render.scale=' + percent / 100]);
    assert.ok(scaled.extraJvmArgs.includes('-Dkeep=a b'));
    assert.equal(scaled.mcArgs[scaled.mcArgs.indexOf('--width') + 1], String(width));
    assert.equal(scaled.mcArgs[scaled.mcArgs.indexOf('--height') + 1], String(height));
  }
  assert.equal(build('-Damcl.render.scale=0.75').profile.resolutionScalePercent, 75,
    '未显式保存新政策时兼容既有marker');
  const denied = build('-Damcl.input.plan=' + profile.inputPlanWire);
  assert.equal(denied.profile, null);
  assert.match(denied.builder.getLastBuildError(), /输入启动计划/);
}
// 同一个重命名目录、搜索版本相同，配套 Fabric 模块只能跟随安装元数据中的精确游戏标识。
libraries = ['org/lwjgl/lwjgl/3.4.3/lwjgl-3.4.3.jar', 'net/fabricmc/fabric-loader/0.19.5/fabric-loader-0.19.5.jar'];
for (exactGame of ['26.2', '26.2-pre-1', '26.2-snapshot-8']) {
  const { builder, profile } = build();
  assert.ok(profile, builder.getLastBuildError());
  assert.equal(profile.extraJvmArgs.some(arg => arg.includes(recovery.gameCompatibilityPath('/files'))), exactGame === '26.2');
}
exactGame = '';
// 老清单仍由正式解析器读入。仅用合成的身份检查选项和值，绝不回退到离线玩家。
const parser = makePureEtsLoader({ '@kit.CoreFileKit': {}, '@kit.PerformanceAnalysisKit': {},
  '../modloader/MavenUtils': {}, commons: {} })('feature_core/src/main/ets/version/VersionParser.ets').VersionParser;
template = parser.parseData({ id:'legacy', libraries:[], minecraftArguments:
  '--username ${auth_player_name}  --session   ${auth_session} --gameDir ${game_directory} --assetsDir ${game_assets}' }).gameArgs;
const legacy = build().profile;
assert.deepEqual(legacy.mcArgs.slice(0, 8), ['--username','Fixture','--session','token:fixture-only:0123abcd',
  '--gameDir','/game','--assetsDir','/mc/assets/virtual/legacy']);
const logs = load('commons/src/main/ets/utils/LogExport.ets');
assert.doesNotMatch(logs.redactGameLog(legacy.mcArgs.join(' ')), /fixture-only|0123abcd/);
for (template of [['--session', '--gameDir', '/game'], ['--session=literal'], ['--other', '${auth_session}']]) {
  const { builder, profile } = build();
  assert.equal(profile, null); assert.match(builder.getLastBuildError(), /会话/);
}
template = [];

// 用完整生产Builder证明默认静默且显式诊断仍可传递，文件Kit边界保留可计数反控。
// 原自动GC日志代码在这个可写目录下会产生mkdir及-Xlog参数，不能用IO故障假装静默。
versionJvmArgs = [];
libraries = ['org/lwjgl/lwjgl-sdl/3.4.3/lwjgl-sdl-3.4.3.jar'];
const quiet = build().profile;
assert.ok(quiet);
assert.equal(quiet.extraJvmArgs.some(arg => arg.startsWith('-Xlog:gc')), false);
assert.equal(diagnosticDirectoryWrites, 0);
const requestedDiagnostics = ['-Damcl.gpuWaitDiagnostics=true', '-Damcl.graphics.observation=1',
  '-Damcl.log.mirror=1', '-Damcl.audio.diagnostics=1', '-Xlog:gc=off'];
const explicit = build(requestedDiagnostics.join(' ')).profile;
assert.ok(explicit);
for (const argument of requestedDiagnostics) assert.ok(explicit.extraJvmArgs.includes(argument), argument);
assert.equal(diagnosticDirectoryWrites, 0);
console.log('PASS production Builder diagnostics: silent defaults, zero directory IO, explicit arguments preserved');

graphicsWindowOverride = 'unselected-window';
const conflict = build();
assert.equal(conflict.profile, null);
assert.match(conflict.builder.getLastBuildError(), /不一致/);
console.log('PASS production Builder: one parse, selected leased slot, one owned marker, user override and cross-contract conflict rejected');

// 新父进程schema3票据必须保留版本/计划版本；错Want不能在安装设置/布局前越过核验。
for (const change of [ticket => { ticket.version = 'other-instance'; },
  ticket => { ticket.inputPlanSchema = 'v999'; }, ticket => { delete ticket.inputPlanSchema; }]) {
  const f = fixture();
  try {
    const ref = await f.owner.snapshot.prepare(f.disk.context, 100, '1.16.5', f.activity);
    const path = f.disk.directory + '/desktop-launch/' + ref.id + '.json';
    const ticket = JSON.parse(fs.readFileSync(path, 'utf8'));
    assert.equal(ticket.schema, 3);
    assert.equal(ticket.version, '1.16.5');
    assert.equal(ticket.inputPlanSchema, INPUT_PLAN_SCHEMA);
    change(ticket); fs.writeFileSync(path, JSON.stringify(ticket));
    f.state.lock = 1;
    assert.throws(() => f.child.snapshot.consume(f.disk.context, ref.id, ref.account, 100, f.activity, 200, '1.16.5'), /mismatched/);
    assert.equal(f.child.process.isGameProcess(), false, '核验失败不能提前安装跨进程设置');
    assert.equal(fs.existsSync(path), true, '拒绝保留原票据以供取证');
  } finally { f.disk.close(); }
}
{
  const f = fixture();
  try { await f.launchV2(); assert.equal(f.child.process.isGameProcess(), true); }
  finally { f.disk.close(); }
}
console.log('PASS private snapshot: schema3 version/contract mismatch rejected before side effects, valid launch retained');

// 复用真实装配器。选好同一个实例之后只改其库集，旧能力与历史均不能进入新参数。
{
  const { graphicsInstallation }=builderLoad('launch/src/main/ets/GraphicsInstallation.ets');
  snapshotVulkan=false;
  graphicsWindowOverride='';
  exactGame='26.4.1';
  libraries=['org/lwjgl/lwjgl-sdl/3.4.2/lwjgl-sdl-3.4.2.jar'];
  const {builder}=build();
  const initial=environment.feature_core.VersionParser.parse();
  const before=graphicsInstallation('/mc','renamed-instance',initial);
  builder.setGraphicsEnvironment({installationRevision:before.revision});
  const same=builder.build();
  assert.ok(same,builder.getLastBuildError());
  assert.equal(same.graphicsInstallationRevision,before.revision);
  assert.equal(same.graphicsInstallationRoot,'/mc');
  libraries=[...libraries,'unexpected.jar'];
  assert.equal(builder.build(),null);
  assert.match(builder.getLastBuildError(),/游戏实例与本次图形准备不一致/);
}
console.log('PASS builder refuses a changed installation before profile assembly');
