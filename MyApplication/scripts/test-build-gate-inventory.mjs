/**
 * 构建入口完整性回归，只读取目录、基线和入口文本，不运行任何实际业务门禁。
 *
 * 正向校验固定旧调用在包装器归一后仍按原顺序存在，覆盖 foreach、动态参数数组、
 * preflight 回调、Hvigor task 与 CI 内联脚本。负向样本直接撤回当前真实输入中的一项，
 * 证明删除成员、调序、注释伪装或放宽产物缓存不能被静态目录掩盖。
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';
import { stripComments, stripStringLiterals } from './lib/source-noise.mjs';
import { exportGateInventory, readGateCatalog, gateCatalogIssues, normalizePowerShellWitness,
  findUnregisteredHapScripts, findUnregisteredCurrentEntryScripts } from './lib/build-gate-inventory.mjs';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const baseline = JSON.parse(fs.readFileSync(path.join(ROOT, 'config/build-gate-baseline.json'), 'utf8'));
const catalog = readGateCatalog({ root: ROOT });
const sources = Object.fromEntries(baseline.sourceFiles.map(item => [item.path,
  fs.readFileSync(path.join(ROOT, item.path), 'utf8').replace(/^\uFEFF/, '').replace(/\r\n/g, '\n')]));
const normalizeJs = text => stripComments(text).replace(/\s+/g, ' ').trim();
const normalizeText = text => text.replace(/\s+/g, ' ').trim();

/**
 * 使用既有共享词法器抹白字符串、正则与注释后配对调用括号，避免把注释或字符串中
 * 的 add('x') 误当实际注册。这里只读取 add 回调，不执行它，也不依赖 TypeScript 安装。
 */
function registeredGroups(text) {
  const code = stripComments(text), skeleton = stripStringLiterals(code);
  const groups = new Map();
  for (const match of code.matchAll(/\badd\s*\(\s*(['"])([^'"]+)\1\s*,/g)) {
    if (!/^add\b/.test(skeleton.slice(match.index))) continue;
    const open = code.indexOf('(', match.index);
    let depth = 0, end = -1;
    for (let index = open; index < skeleton.length; index++) {
      if (skeleton[index] === '(') depth++;
      if (skeleton[index] === ')' && --depth === 0) { end = index + 1; break; }
    }
    if (end < 0) throw new Error(`preflight 注册未闭合：${match[2]}`);
    if (groups.has(match[2])) throw new Error(`preflight 重复注册：${match[2]}`);
    groups.set(match[2], code.slice(match.index, end));
  }
  return groups;
}

// 旧快照保留当时的表达式。正式构建已经允许只找到一条 Hvigor 路径，必须先固定为数组，
// 否则 PowerShell 会把单个路径当成字符串并只取首字符。其余动态绑定仍逐条核对原文。
const oldHvigorBinding = '$Hvigorw = [System.IO.Path]::GetFullPath($HvigorCandidates[0])';
const fullHvigorBinding = '$Hvigorw = [System.IO.Path]::GetFullPath(@($HvigorCandidates)[0])';
const fullHvigorSites = new Set(['build-hap.ps1:call-017', 'build-hap.ps1:call-130', 'build-hap.ps1:call-134']);

/** 检查完整性；返回所有问题供正向断言和定向撤回样本共同使用。 */
function inventoryIssues({ currentCatalog = catalog, currentSources = sources } = {}) {
  const issues = [...gateCatalogIssues(currentCatalog)];
  const gates = new Map(currentCatalog.gates.map(gate => [gate.script, gate]));
  for (const script of baseline.catalogScripts) {
    if (!gates.has(script)) issues.push(`遗漏目录脚本：${script}`);
  }
  const allowedCache = new Set(baseline.pureCacheAllowlist);
  for (const gate of currentCatalog.gates) {
    if (gate.cachePolicy === 'pass' && !allowedCache.has(gate.script)) issues.push(`未批准的缓存：${gate.script}`);
    if (gate.kind === 'artifact' && (gate.cachePolicy !== 'never' || gate.quick !== 'always')) issues.push(`产物门被减弱：${gate.script}`);
  }
  for (const row of baseline.powershellCalls) {
    for (const script of row.scripts) {
      const gate = gates.get(script);
      if (!gate) continue;
      const artifactArguments = /--hap\b|--require-artifact\b|--verify-signature\b|--write-provenance\b|--verify-provenance\b/;
      if (artifactArguments.test(row.text + row.argumentBindings.join('\n')) &&
          (gate.kind !== 'artifact' || gate.quick !== 'always' || gate.cachePolicy !== 'never')) {
        issues.push(`动态产物调用未保持 always/never：${row.id}/${script}`);
      }
    }
  }
  // 原调用作为每个入口的有序子序列；允许新增计时和基础设施回归，不能删除或调换旧调用。
  const cursors = new Map();
  for (const row of baseline.powershellCalls) {
    const actual = normalizePowerShellWitness(currentSources[row.source]);
    let expected = normalizePowerShellWitness(row.text);
    const adapter = baseline.approvedWitnessAdapters.find(item => item.callsite === row.id);
    // 已退休的入口仍保留历史见证，但当前源码必须使用经过审核的替代调用。
    if (adapter && (adapter.requiredInCurrentSource || actual.includes(normalizePowerShellWitness(adapter.invocation)))) {
      expected = normalizePowerShellWitness(adapter.invocation);
      for (const fragment of adapter.required) {
        if (!actual.includes(normalizePowerShellWitness(fragment))) issues.push(`批准的调用约束缺失：${row.id} ${adapter.adapter}`);
      }
    }
    const cursor = cursors.get(row.source) ?? 0;
    const position = actual.indexOf(expected, cursor);
    if (position < 0) issues.push(`旧调用遗漏或调序：${row.id} ${expected}`);
    else cursors.set(row.source, position + expected.length);
    for (const context of row.contexts) {
      const required = normalizePowerShellWitness(context.kind === 'foreach' ? context.values : context.expression);
      if (!actual.includes(required)) issues.push(`条件或foreach成员缺失：${row.id} ${required}`);
    }
    for (const binding of [...row.argumentBindings, ...(row.selectorWitness ? [row.selectorWitness] : [])]) {
      const requiredBinding = fullHvigorSites.has(row.id) && binding === oldHvigorBinding ? fullHvigorBinding : binding;
      if (!actual.includes(normalizePowerShellWitness(requiredBinding))) issues.push(`动态参数绑定缺失：${row.id}`);
    }
  }
  for (const guard of baseline.inlineGuardWitnesses) {
    const ps = guard.source.endsWith('.ps1');
    const normalize = ps ? normalizePowerShellWitness : normalizeJs;
    const actual = normalize(currentSources[guard.source]);
    for (const fragment of guard.required) {
      if (!actual.includes(normalize(fragment))) issues.push(`入口内联约束缺失：${guard.source}: ${fragment}`);
    }
  }
  const groups = registeredGroups(currentSources['scripts/preflight.mjs']);
  for (const group of baseline.preflightGroups) {
    const current = groups.get(group.id);
    if (!current) { issues.push(`preflight组缺失：${group.id}`); continue; }
    const actual = normalizeJs(current);
    let cursor = 0;
    // 两个子检查以真实失败、空报告、字段缺失及正常结果验收。这里仅固定不可换掉的输入与检查范围。
    if (group.id === 'line-refs' || group.id === 'glfw-surface') {
      const required = group.id === 'line-refs'
        ? ['scripts/check-line-refs.mjs','mOOR','mSoft','mStale','r.status','oor === 0']
        : ['scripts/check-glfw-surface.mjs',"'--json'",'r.status','data.nativeApiVersion','data.nativeVersionNum',
          'data.nativeMissingRequiredCount','data.nativeMissingOptionalCount','nativeMissing === 0 && optMissing === 0'];
      for (const part of required) if (!actual.includes(part)) issues.push('preflight 关键检查缺失：'+group.id+' '+part);
      continue;
    }
    // 其余历史入口的命令与参数仍按原有顺序逐项核对。
    for (const line of stripComments(group.body).split('\n')) {
      let expected = normalizeText(line);
      if (!expected) continue;
      // 旧的测试编译器仅能看到启动器类。只允许这一处扩充为带校验的探针类路径，
      // 正式编译、版本参数、测试输入和失败处理仍按原有顺序逐项核对。
      if (group.id === 'java-build' && expected.startsWith('const r2 = spawnSync(javac,')) {
        for (const part of [
          "['lwjgl.jar', 'lwjgl-glfw.jar', 'lwjgl-opengl.jar']",
          "createHash('sha256').update(fs.readFileSync(file)).digest('hex') !== record.sha256",
          "return { ok: false, summary: 'Java probe classpath mismatch: '"
        ]) {
          const next = actual.indexOf(part, cursor);
          if (next < 0) issues.push('Java探针来源检查缺失：' + part);
          else cursor = next + part.length;
        }
        expected = expected.replace("'-cp', cls, ...tests", "'-cp', [cls, ...probes].join(path.delimiter), ...tests");
      }
      if (group.id === 'bash-syntax' && expected.includes("summary: 'bash not available, skipped'")) {
        expected = "return { ok: false, status: 'SKIPPED', reason: 'MISSING_TOOL', missingTools: ['bash'], summary: 'bash not available; syntax checks were not executed' };";
      }
      const position = actual.indexOf(expected, cursor);
      if (position < 0) { issues.push(`preflight原回调缺失：${group.id}: ${expected}`); break; }
      cursor = position + expected.length;
    }
  }
  for (const task of baseline.hvigorTasks) {
    const actual = normalizeJs(currentSources[task.source]);
    let cursor = 0;
    for (const line of stripComments(task.body).split('\n')) {
      const expected = normalizeText(line);
      if (!expected) continue;
      const position = actual.indexOf(expected, cursor);
      if (position < 0) { issues.push(`Hvigor任务或前后依赖缺失：${task.id}: ${expected}`); break; }
      cursor = position + expected.length;
    }
  }
  const ci = normalizeText(currentSources['.github/workflows/ci.yml']);
  let ciCursor = 0;
  for (const step of baseline.ciSteps) {
    const name = normalizeText(`- name: ${step.name}`);
    const position = ci.indexOf(name, ciCursor);
    if (position < 0) { issues.push(`CI步骤缺失或调序：${step.id}`); continue; }
    ciCursor = position + name.length;
    let cursor = ciCursor;
    // 只有登记到原始步骤及原始正文摘要的委托，才可替换内联实现。
    const delegation = baseline.approvedCiDelegations.find(item => item.step === step.id);
    if (delegation && createHash('sha256').update(step.run).digest('hex') !== delegation.originalRunSha256) {
      issues.push(`CI 委托与历史输入不匹配：${step.id}`);
    }
    for (const line of (delegation?.run ?? step.run ?? '').split('\n')) {
      if (!line.trim() || line.trimStart().startsWith('#')) continue;
      // 保留原始 CI 快照；源码迁移只替换登记步骤中匹配的原路径。
      const migration = baseline.ciPathMigrations.find(item => item.step === step.id && line.trim().split(/\s+/)[0] === item.from);
      const required = normalizeText(migration ? line.replace(migration.from, migration.to) : line);
      const next = ci.indexOf(required, cursor);
      if (next < 0) { issues.push(`CI内联门禁缺失：${step.id}: ${required}`); break; }
      cursor = next + required.length;
    }
    if (step.uses && !ci.includes(`uses: ${step.uses}`)) issues.push(`CI工具来源缺失：${step.id}`);
  }
  return issues;
}

test('实际入口与catalog保留完整基线；只导出清单而不执行gate', () => {
  assert.equal(baseline.schema, 1);
  assert.equal(baseline.sourceCommit, '8ee89d352c13bfb40db9e92773578af3f454b67b');
  // 历史 42 组逐项保留去向，退役项不能再出现在现役计划里。
  const retired = baseline.retiredPreflightGroups.map(group => group.id);
  assert.deepEqual(retired, ['device-automation', 'comment-layering']);
  const active = baseline.preflightGroups.map(group => group.id);
  assert.equal(new Set([...active, ...retired]).size, 42);
  assert.equal(active.length + retired.length, 42);
  const registered = registeredGroups(sources['scripts/preflight.mjs']);
  // 读取真实 CLI 计划，防止回调文本仍在但注册器实际漏掉、重复或过滤某个门。
  const plan = spawnSync(process.execPath,['scripts/preflight.mjs','--plan','--json'],{cwd:ROOT,encoding:'utf8'});
  assert.equal(plan.status,0,plan.stderr);
  const receipt=JSON.parse(plan.stdout);
  assert.equal(receipt.status,'PLANNED');
  assert.deepEqual(receipt.coverage.executedIds,[]);
  assert.deepEqual(receipt.coverage.registeredIds,[...registered.keys()]);
  assert.deepEqual([...receipt.executionOrder].sort(),[...registered.keys()].sort());
  for (const id of active) assert(receipt.executionOrder.includes(id),id);
  for (const id of retired) assert(!registered.has(id), `已退役的检查重新注册：${id}`);
  assert.equal(baseline.hvigorTasks.length, 5);
  const issues = inventoryIssues();
  assert.deepEqual(issues, [], issues.join('\n'));
  assert.deepEqual(findUnregisteredCurrentEntryScripts({ catalog,
    preflightSource: sources['scripts/preflight.mjs'], ciSource: sources['.github/workflows/ci.yml'] }), [],
  '当前preflight/CI新增显式脚本也必须登记，不能只满足8ee旧调用见证');
  const inventory = exportGateInventory({ catalog });
  assert.equal(inventory.length, catalog.gates.length);
  inventory[0].id = 'local-mutation';
  assert.notEqual(exportGateInventory({ catalog })[0].id, 'local-mutation');
});

test('GLFW 版本门禁不能删掉数字接口检查，也不能用 Java 发行版本冒充', () => {
  const file = 'scripts/preflight.mjs';
  const original = sources[file];
  for (const name of ['data.deployedVersion','undefined']) {
    const modified = original.replaceAll('data.nativeApiVersion',name);
    assert.notEqual(modified,original);
    assert(inventoryIssues({currentSources:{...sources,[file]:modified}}).some(issue=>issue.includes('glfw-surface')));
  }
});

test('图形探针不可缩回到旧类路径、拿掉来源核验或进入正式编译', () => {
  const name = 'scripts/preflight.mjs';
  const input = sources[name];
  for (const [from, to] of [
    ["[cls, ...probes].join(path.delimiter), ...tests", "cls, ...tests"],
    ["!== record.sha256", "=== record.sha256"],
    ["'17', ...srcs", "'17', '-cp', 'unexpected', ...srcs"],
    ["'lwjgl-glfw.jar', 'lwjgl-opengl.jar'", "'lwjgl-opengl.jar'"]
  ]) {
    const modified = input.replace(from,to);
    assert.notEqual(modified,input);
    const issues = inventoryIssues({currentSources:{...sources,[name]:modified}});
    assert(issues.some(issue=>issue.includes('java-build') || issue.includes('Java探针来源')),from);
  }
});

test('完整构建必须保留单路径和多路径兼容的 Hvigor 选择', () => {
  for (const removed of [oldHvigorBinding, '# ' + fullHvigorBinding, '']) {
    const file = 'build-hap.ps1';
    const changed = sources[file].replace(fullHvigorBinding, removed);
    assert.notEqual(changed, sources[file]);
    const issues = inventoryIssues({ currentSources: { ...sources, [file]: changed } });
    for (const site of fullHvigorSites) assert(issues.some(issue => issue.includes(site)), site);
  }
});

test('下载库核验必须读取 quick 和 full 各自选定的实际 HAP', () => {
  const gate = catalog.gates.find(item => item.script === 'scripts/check-curl-delivery.py');
  assert.deepEqual([gate.tool, gate.kind, gate.quick, gate.cachePolicy], ['python', 'artifact', 'always', 'never']);
  assert(gate.surfaces.includes('build-hap.ps1'));
  const src = sources['build-hap.ps1'];
  const boundary = src.indexOf('$ProductHvigorCandidates =');
  assert(boundary > 0);
  const call = 'Invoke-AmclPython "$ProjectRoot\\scripts\\check-curl-delivery.py" --hap $Hap';
  for (const part of [src.slice(0, boundary), src.slice(boundary)]) {
    const expected = normalizePowerShellWitness(call);
    assert(normalizePowerShellWitness(part).includes(expected));
    assert(!normalizePowerShellWitness(part.replace(call, '# ' + call)).includes(expected));
  }
});

test('删除foreach的真实成员会被拒绝', () => {
  const modified = { ...sources, 'build-hap.ps1': sources['build-hap.ps1'].replace("'test-control-groups-editor.mjs',", '') };
  assert(inventoryIssues({ currentSources: modified }).some(issue => issue.includes('foreach成员缺失')));
});

test('交换旧调用、删除命令或只留墓碑注释均不能覆盖原门禁', () => {
  const first = baseline.powershellCalls.find(row => row.text.includes('test-sideload-update.mjs'));
  const second = baseline.powershellCalls.find(row => row.text.includes('test-sideload-recovery.mjs'));
  const currentFirst = first.text.replace('& node', 'Invoke-AmclNode');
  const currentSecond = second.text.replace('& node', 'Invoke-AmclNode');
  const input = sources['build-hap.ps1'];
  const switched = input.replace(currentFirst, '__FIRST_GATE__').replace(currentSecond, currentFirst).replace('__FIRST_GATE__', currentSecond);
  assert(inventoryIssues({ currentSources: { ...sources, 'build-hap.ps1': switched } }).some(issue => issue.includes('遗漏或调序')));
  const commented = input.replace(currentFirst, '# ' + currentFirst);
  assert(inventoryIssues({ currentSources: { ...sources, 'build-hap.ps1': commented } }).some(issue => issue.includes('遗漏或调序')));
});

test('更新界面回归绑定本轮 SDK 转换目录，失败会阻止构建', () => {
  const input = sources['build-hap.ps1'];
  const callsite = 'build-hap.ps1:call-135';
  const adapter = baseline.approvedWitnessAdapters.find(item => item.callsite === callsite);
  const invocation = adapter.invocation.replace('& node', 'Invoke-AmclNode');
  const failures = [
    ['其它目录', '$SdkUiRoot = Join-Path $ProjectRoot', '$SdkUiRoot = Join-Path $env:TEMP'],
    ['其它实参', invocation, invocation.replace('$SdkUiRoot', '$OtherSdkRoot')],
    ['退休夹具', invocation, invocation.replace('$SdkUiRoot', '$SdkUiFixture')],
    ['只剩注释', invocation, '# ' + invocation],
    ['只告警不阻断', "throw 'SDK update dialog runtime regression failed'", "Write-Warning 'SDK update dialog runtime regression failed'"],
  ];
  for (const [name, before, after] of failures) {
    const changed = input.replace(before, after);
    assert.notEqual(changed, input, name);
    const issues = inventoryIssues({ currentSources: { ...sources, 'build-hap.ps1': changed } });
    assert(issues.some(issue => issue.includes(callsite)), name);
  }
});

test('现役 SDL pin 的独立 CI 委托不可移除或替换为旧版本文字检查', () => {
  const file = '.github/workflows/ci.yml';
  const command = 'run: node scripts/check-sdl3-artifact.mjs --provenance-only';
  const changed = sources[file].replace(command, 'run: echo SDL pin');
  assert.notEqual(changed, sources[file]);
  assert(inventoryIssues({ currentSources: { ...sources, [file]: changed } }).some(issue =>
    issue.includes('ci:structure-check:08') && issue.includes('--provenance-only')));
});

test('最终HAP/动态provenance不能退化为可缓存或可延期检查', () => {
  const changed = structuredClone(catalog);
  const gate = changed.gates.find(item => item.script === 'scripts/check-diagnostics-contract.mjs');
  gate.kind = 'static'; gate.cachePolicy = 'pass'; gate.quick = 'affected'; gate.deterministic = true;
  gate.inputs = { files: [gate.script] };
  const issues = inventoryIssues({ currentCatalog: changed });
  assert(issues.some(issue => issue.includes('动态产物调用')));
  assert(issues.some(issue => issue.includes('未批准的缓存')));
});

test('新增 Native provider 门仍校验实际产品/HAP，不能改为缓存或只登记不执行', () => {
  const gate = catalog.gates.find(item => item.script === 'scripts/check-hap-native-providers.mjs');
  assert(gate, 'Native provider 产物门必须登记');
  assert.equal(gate.kind, 'artifact');
  assert.equal(gate.quick, 'always');
  assert.equal(gate.cachePolicy, 'never');
  const invocation = String.raw`Invoke-AmclNode "$ProjectRoot\scripts\check-hap-native-providers.mjs" --root $ProjectRoot
    --product $Product --mode $BuildMode --hap $Hap --out $NativeProviderEvidence`;
  const expected = normalizePowerShellWitness(invocation);
  const actual = normalizePowerShellWitness(sources['build-hap.ps1']);
  assert(actual.includes(expected), '须保留实际产品、模式、当前HAP和独立证据参数');
  // 正向正文与注释墓碑必须分开，不能把删掉的实际调用算成已执行。
  assert(!normalizePowerShellWitness('# '+invocation.replaceAll('\n', '\n# ')).includes(expected));
});

test('目录漏项、重复ID与依赖环均被拒绝', () => {
  const missing = structuredClone(catalog);
  missing.gates = missing.gates.filter(gate => gate.script !== 'scripts/test-control-groups-editor.mjs');
  assert(inventoryIssues({ currentCatalog: missing }).some(issue => issue.includes('遗漏目录脚本')));
  const duplicate = structuredClone(catalog); duplicate.gates.push(structuredClone(duplicate.gates[0]));
  assert(gateCatalogIssues(duplicate).some(issue => issue.includes('重复')));
  const cycle = structuredClone(catalog); cycle.gates[0].dependsOn = [cycle.gates[1].id]; cycle.gates[1].dependsOn = [cycle.gates[0].id];
  assert(gateCatalogIssues(cycle).some(issue => issue.includes('依赖环')));
});

test('清单审计发现未知静态脚本，注释不能制造未知命令；普通quick不运行该审计', () => {
  assert.deepEqual(findUnregisteredHapScripts({ catalog, source: sources['build-hap.ps1'] }), []);
  const added = sources['build-hap.ps1'] + '\nInvoke-AmclNode "$ProjectRoot\\scripts\\test-unregistered-safety.mjs"\n';
  assert.deepEqual(findUnregisteredHapScripts({ catalog, source: added }), ['scripts/test-unregistered-safety.mjs']);
  assert.deepEqual(findUnregisteredHapScripts({ catalog, source: 'Invoke-AmclNode "$ProjectRoot\\scripts\\arbitrary-audit.mjs"' }), ['scripts/arbitrary-audit.mjs']);
  assert.deepEqual(findUnregisteredHapScripts({ catalog, source: sources['build-hap.ps1'] + '\n# node scripts/test-unregistered-safety.mjs\n' }), []);
});

test('原preflight组、Hvigor依赖与CI内联判据都有独立撤回反控', () => {
  const preflight = sources['scripts/preflight.mjs'].replace("add('input-runtime'", "add('removed-input-runtime'");
  assert(inventoryIssues({ currentSources: { ...sources, 'scripts/preflight.mjs': preflight } }).some(issue => issue.includes('preflight组缺失')));
  const hook = sources['entry/hvigorfile.ts'].replace("dependencies: ['prepareProductArtifact']", "dependencies: []");
  assert(inventoryIssues({ currentSources: { ...sources, 'entry/hvigorfile.ts': hook } }).some(issue => issue.includes('Hvigor任务')));
  const ci = sources['.github/workflows/ci.yml'].replace('test -f feature_core/src/main/ets/modloader/ForgelikeInstaller.ets', 'true # removed actual file assertion');
  assert(inventoryIssues({ currentSources: { ...sources, '.github/workflows/ci.yml': ci } }).some(issue => issue.includes('CI内联门禁')));
});

test('当前preflight/CI新增漏项被拒绝，注释/env/lib helper不冒充gate调用', () => {
  // 新SDK测试在主仓与8ee编排投影中均为真实CI调用；撤回登记必须立即暴露漏项。
  const withoutSdkTest = structuredClone(catalog);
  withoutSdkTest.gates = withoutSdkTest.gates.filter(gate => gate.script !== 'scripts/test-sdk-build-inputs.mjs');
  const currentMissing = findUnregisteredCurrentEntryScripts({ catalog: withoutSdkTest,
    preflightSource: sources['scripts/preflight.mjs'], ciSource: sources['.github/workflows/ci.yml'] });
  assert(currentMissing.some(row => row.source === '.github/workflows/ci.yml' &&
    row.script === 'scripts/test-sdk-build-inputs.mjs' && row.evidence === 'explicit-interpreter-command'));
  const preflightSource = `
// add('old', () => spawn('node', ['scripts/test-dead-comment.mjs']));
const helper = 'scripts/lib/not-a-gate.mjs';
const gates = ['scripts/test-current-preflight-missing.mjs'];
`;
  const ciSource = `jobs:
  fixture:
    steps:
      - name: not a run
        env:
          NOTE: node scripts/test-env-is-not-call.mjs
        # run: node scripts/test-yaml-comment.mjs
      - name: current calls
        run: |
          # node scripts/test-shell-comment.mjs
          node scripts/test-current-ci-missing.mjs # python scripts/test-tail-comment.py
          files=(scripts/test-current-table-a.mjs scripts/test-current-table-b.py)
          for script in "\${files[@]}"; do
            python "$script"
          done
`;
  const missing = findUnregisteredCurrentEntryScripts({ catalog, preflightSource, ciSource });
  assert.deepEqual(missing.map(row => row.script).sort(), [
    'scripts/test-current-preflight-missing.mjs', 'scripts/test-current-ci-missing.mjs',
    'scripts/test-current-table-a.mjs', 'scripts/test-current-table-b.py'].sort());
  assert(missing.every(row => row.line > 0));
  const commentsOnly = findUnregisteredCurrentEntryScripts({ catalog,
    preflightSource: '// "scripts/test-removed.mjs"\n', ciSource: 'jobs:\n  x:\n    # run: node scripts/test-removed.mjs\n' });
  assert.deepEqual(commentsOnly, []);
});
