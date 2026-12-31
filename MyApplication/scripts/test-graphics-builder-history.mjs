/**
 * 执行生产 builder 的环境 setter、图形输入组装和真实 resolver，验证历史接线。
 * 仅构造纯数据，不加载 ArkUI、不启动 JVM、不改游戏偏好或生产代码。
 * 系统边界仅为纯数据，最终计划必须保留合法历史作用域；不冒充设备验证。
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { makePureEtsLoader } from './lib/load-pure-ets.mjs';
import compiler from './lib/ets-compiler.mjs';
import { loadActionComponent } from './lib/unified-actions-fixture.mjs';
import { evidenceRuntime } from './lib/evidence-test-runtime.mjs';

const load = makePureEtsLoader();
const { GraphicsGameApi } = load('launch/src/main/ets/GraphicsProfileRegistry.ets');
const { resolveGraphicsPlan } = load('launch/src/main/ets/GraphicsBackendPlan.ets');
const source = fs.readFileSync(new URL('../launch/src/main/ets/LaunchProfileBuilder.ets', import.meta.url), 'utf8').replaceAll('\r\n', '\n');

// 依 AST 提取生产 setter、输入组装及实际解析调用。在解析边界记录真正传入的对象。
const ast = compiler.createSourceFile('LaunchProfileBuilder.ets', source, compiler.ScriptTarget.Latest, true);
const component = ast.statements.find(node => node.name?.getText(ast) === 'LaunchProfileBuilder');
const method = name => component.members.find(member => member.name?.getText(ast) === name);
const statements = method('build').body.statements;
const declaration = name => statements.find(node => node.declarationList?.declarations.some(d=>d.name.getText(ast)===name));
const setter = method('setGraphicsEnvironment'), first = declaration('graphicsInput'), last = declaration('graphicsPlan');
assert.ok(setter?.body && first && last && last.pos >= first.end);
const harness = 'class Builder {\n' + setter.getText(ast)
  + '\n assemble(gameFacts, lwjglVersion, needs322, usesSdl3) {\n'
  + source.slice(first.getStart(ast),last.end) + '\n return graphicsPlan; }\n}\nreturn Builder;';
const emitted = compiler.transpileModule(harness, {
  compilerOptions: { target: compiler.ScriptTarget.ES2020 }
}).outputText;
let reconstructed;
const Builder = new Function('GraphicsGameApi','resolveGraphicsPlan',emitted)(GraphicsGameApi, actual => {
  reconstructed=actual;
  return resolveGraphicsPlan(actual);
});

// 同一设备/版本/制品范围内，已有 MG 成功、MobileGL 连续首帧前失败的合法排序提示。
const scope = 'a'.repeat(64);
const input = {
  realMcVersion: '26.2', lwjglVersion: 3, needsLwjgl322Slot: false, usesSdl3: false,
  gameApi: 'OPENGL', userPreferredBackendId: 'auto', graphicsProfilePreference: 'auto',
  graphicsProfileExplicit: false, nativePreflightPending: true,
  deviceFacts: { platformFamily: 'MOBILE' }, availableProfileIds: ['mobilegl', 'mobileglues'],
  capabilityResults: [{ evidenceProfileId: 'mobilegl', requirementId: 'mobilegl-direct-vulkan-v1',
    windowProvider: 'GLFW', gameVersion: '26.2', loader: 'YES', instance: 'YES', windowSurface: 'YES',
    physicalDevice: 'YES', apiVersion: '1.3', deviceExtensions: 'YES', featureBits: 'YES',
    queuePresentation: 'YES', shaderToolchain: 'YES', nativeArtifacts: 'YES', lifecycleSmoke: 'NOT_RUN' }],
  graphicsHistoryScope: scope,
  graphicsHistory: [{ profile: 'mobileglues', scopeHash: scope, priority: 1, reason: 'verified-presentation' },
    { profile: 'mobilegl', scopeHash: scope, priority: -1, reason: 'repeated-startup-failure' }]
};
const builder = new Builder();
Object.assign(builder, { glRendererPref: 'auto', nativeGlAvailable: false, vulkanPolicy: 'ALLOW',
  capabilityResult: undefined, devRendererOverride: '' });
builder.setGraphicsEnvironment(input);
const throughBuilder = builder.assemble(input, 3, false, false).profile;
const direct = resolveGraphicsPlan(input).profile;
assert.equal(direct, 'mobileglues');
assert.equal(throughBuilder, 'mobileglues');
assert.equal(reconstructed.graphicsHistoryScope, scope);
assert.deepEqual(reconstructed.graphicsHistory, input.graphicsHistory);
// builder 保存每个记录的快照，调用方随后修改数组和对象不能改变本次启动的排序。
input.graphicsHistory[0].priority = -1;
input.graphicsHistory[1].priority = 1;
input.graphicsHistory.length = 0;
assert.equal(builder.assemble(input, 3, false, false).profile, 'mobileglues');
// 复用 builder 时清空历史会回到静态优先级，不能借用上一局的成功证据。
builder.setGraphicsEnvironment({ ...input, graphicsHistoryScope: undefined, graphicsHistory: undefined });
assert.equal(builder.assemble(input, 3, false, false).profile, 'mobilegl');
console.log('Graphics builder history handoff PASS: actual setter/input/resolver, immutable hint snapshot and empty reset');

// 页面给出的 API 策略必须穿过实际 setter/输入组装，避免 26.4 的游戏 OpenGL 偏好被丢弃。
builder.setGraphicsEnvironment({ ...input, vulkanPolicy: 'DISABLE_VULKAN' });
builder.assemble(input, 3, false, false);
assert.equal(reconstructed.vulkanPolicy, 'DISABLE_VULKAN');
builder.setGraphicsEnvironment({ ...input, vulkanPolicy: 'ALLOW' });
builder.assemble(input, 3, false, false);
assert.equal(reconstructed.vulkanPolicy, 'ALLOW');
console.log('Graphics builder API policy handoff PASS');

// 配置读失败不能当作没有文件。使用真实原子写入器验证短写、重复启用键和失败回滚。
{
  const disk=evidenceRuntime();
  try {
    const io=disk.kitFs, root=disk.context.filesDir, file=root+'/config/splash.properties';
    const original='userColor=红色\r\nenabled=true\r\n# 用户设置\r\nenabled : true\r\n';
    const {readTextSync,writeSync}=io;
    const Builder=loadActionComponent('launch/src/main/ets/LaunchProfileBuilder.ets','LaunchProfileBuilder',{
      methods:['disableLegacyForgeSplash'],globals:{TAG:'LaunchProfileBuilder'},
      dependencies:{'@kit.CoreFileKit':{fileIo:io},commons:{LOG_DOMAIN_LAUNCH:1,
        ...disk.load('commons/src/main/ets/utils/AtomicFileWriter.ets')}}});
    const launcher=Object.assign(new Builder(),{gameDir:root,mcDir:root,filesDir:root,alog:{info(){},warn(){}}});
    io.readTextSync=()=>{throw Object.assign(Error('missing'),{code:13900002});};
    launcher.disableLegacyForgeSplash();
    assert.match(readTextSync(file),/enabled=false/);
    fs.writeFileSync(file,original);
    io.readTextSync=()=>{throw Object.assign(Error('busy'),{code:13900005});};
    launcher.disableLegacyForgeSplash();assert.equal(readTextSync(file),original);
    io.readTextSync=readTextSync;
    io.writeSync=()=>0;
    launcher.disableLegacyForgeSplash();assert.equal(readTextSync(file),original);
    io.writeSync=(fd,data)=>writeSync(fd,data.slice(0,4));
    launcher.disableLegacyForgeSplash();
    assert.equal(readTextSync(file),'userColor=红色\r\nenabled=false\r\n# 用户设置\r\nenabled=false\r\n');
    console.log('PASS legacy Forge splash keeps player settings on read/write failure and completes short writes');
  } finally { disk.close(); }
}
