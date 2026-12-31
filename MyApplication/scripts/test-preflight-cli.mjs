/** 以真实 CLI 验证只读计划、严格拒绝、仓外收据与缺工具状态；不运行整套预检。 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { test } from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { workspacePath } from './lib/workspace-paths.mjs';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const entry = path.join(root, 'scripts/preflight.mjs');
const outputParent = workspacePath('run', 'preflight-cli-tests');
fs.mkdirSync(outputParent, { recursive: true });
const output = fs.mkdtempSync(path.join(outputParent, 'cases-'));
console.error(`Preflight CLI fixture output: ${output}`);

function invoke(args, env = process.env) {
  const result = spawnSync(process.execPath, [entry, ...args], { cwd: root, env, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 });
  assert.equal(result.error, undefined, result.error?.message);
  assert.equal(result.signal, null, result.stderr);
  return { ...result, receipt: JSON.parse(result.stdout) };
}

test('真实完整计划列出原检查及依赖，不调用任何门函数', () => {
  const report = path.join(output, 'all-plan.json');
  const result = invoke(['--plan', '--json', '--report', report]);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.receipt.status, 'PLANNED');
  assert.equal(result.receipt.ok, null);
  assert.deepEqual(result.receipt.coverage.executedIds, []);
  assert.ok(result.receipt.coverage.registeredIds.includes('runtime-foundation'));
  assert.ok(result.receipt.coverage.registeredIds.includes('download-system'));
  assert.ok(result.receipt.coverage.registeredIds.includes('workspace-layout'));
  // 注释中的失效标识符仍受检查，注释长度只供手动审阅。
  assert.ok(result.receipt.coverage.registeredIds.includes('comment-ids'));
  assert.ok(!result.receipt.coverage.registeredIds.includes('comment-layering'));
  assert.equal(result.receipt.executionOrder.length, result.receipt.coverage.registeredIds.length);
  assert.deepEqual(result.receipt.checks.find(row => row.id === 'java-tests').dependencies, ['java-build']);
  assert.deepEqual(JSON.parse(fs.readFileSync(report, 'utf8')), result.receipt);
});

test('真实 java-tests 选择计划补齐编译，不运行旧 class', () => {
  const result = invoke(['--only=java-tests', '--plan', '--json']);
  assert.equal(result.status, 0);
  assert.deepEqual(result.receipt.executionOrder, ['java-build', 'java-tests']);
  assert.deepEqual(result.receipt.coverage.dependencyAddedIds, ['java-build']);
  assert.deepEqual(result.receipt.coverage.executedIds, []);
});

test('拼错 only/skip、未知参数和全排除均返回失败且零执行', () => {
  const plan = invoke(['--plan', '--json']).receipt;
  for (const args of [
    ['--only=java-test-typo'], ['--skip=missing'], ['--strict'],
    ['--skip=java-build'], [`--skip=${plan.coverage.registeredIds.join(',')}`],
  ]) {
    const result = invoke([...args, '--json']);
    assert.notEqual(result.status, 0, args.join(' '));
    assert.equal(result.receipt.status, 'CONFIGURATION_FAILED');
    assert.deepEqual(result.receipt.coverage.executedIds, []);
    assert.equal(result.receipt.coverage.complete, false);
  }
});

test('选择失败仍可写仓外 JSON；同名收据和仓内路径均在门执行前拒绝', () => {
  const failedReport = path.join(output, 'unknown-plan.json');
  const failed = invoke(['--only=missing', '--json', '--report', failedReport]);
  assert.notEqual(failed.status, 0);
  assert.equal(JSON.parse(fs.readFileSync(failedReport, 'utf8')).error.code, 'UNKNOWN_GATE');
  const sentinel = path.join(output, 'existing.json');
  fs.writeFileSync(sentinel, 'original-receipt', { flag: 'wx' });
  const existing = invoke(['--only=lf-eol', '--json', '--report', sentinel]);
  assert.notEqual(existing.status, 0);
  assert.deepEqual(existing.receipt.coverage.executedIds, []);
  assert.equal(fs.readFileSync(sentinel, 'utf8'), 'original-receipt');
  const inside = invoke(['--plan', '--json', '--report', path.join(root, 'forbidden-preflight-report.json')]);
  assert.notEqual(inside.status, 0);
  assert.deepEqual(inside.receipt.coverage.executedIds, []);
  assert.equal(inside.receipt.coverage.complete, false);
});

test('真实 bash-syntax 缺工具分支报告 SKIPPED 并非 PASS，且退出失败', () => {
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => key.toLowerCase() !== 'path'));
  env.PATH = '';
  const result = invoke(['--only=bash-syntax', '--json', '--report', path.join(output, 'missing-bash.json')], env);
  assert.notEqual(result.status, 0);
  assert.equal(result.receipt.status, 'FAILED');
  assert.deepEqual(result.receipt.coverage.skippedIds, ['bash-syntax']);
  assert.deepEqual(result.receipt.coverage.passedIds, []);
  assert.deepEqual(result.receipt.coverage.executedIds, []);
  assert.equal(result.receipt.checks.find(row => row.id === 'bash-syntax').reason, 'MISSING_TOOL');
});

test('GLFW 和行号汇总拒绝执行异常、伪零值和残缺输出，完整报告可通过', () => {
  // 只在隔离子进程替换检查器的系统执行边界，计划解析、汇总、退出码全部经过真实 CLI。
  const hook=path.join(output,'child-result.mjs');
  fs.writeFileSync(hook,`
    import child from 'node:child_process';
    import {syncBuiltinESMExports} from 'node:module';
    const spawn=child.spawnSync;
    child.spawnSync=(command,args,...rest)=>{
      if(args[0]!==process.env.AMCL_FAKE_CHECK)return spawn(command,args,...rest);
      return JSON.parse(process.env.AMCL_FAKE_RESULT);
    };
    syncBuiltinESMExports();
  `,{flag:'wx'});
  const glfw=JSON.stringify({requiredSymbolCount:20,optionalSymbolCount:2,nativeMissingRequired:[],nativeMissingOptional:[],
    nativeMissingRequiredCount:0,nativeMissingOptionalCount:0,nativeApiVersion:'3.4.0',nativeVersionNum:'3.4.0'});
  const refs='Scanned files: 3\nTotal refs: 2\n  OK: 2\n  SOFTSTALE: 0\n  STALE: 0\n  OOR: 0\n';
  for(const [gate,valid] of [['glfw-surface',glfw],['line-refs',refs]]){
    const cases=[{status:null,error:{message:'ENOENT'}},{status:2,stdout:valid},{status:0,stdout:''},
      {status:0,stdout:'{}'},{status:0,stdout:gate==='line-refs'?refs.replace('  OOR: 0',''):glfw.replace('RequiredCount','Absent')},
      {status:0,stdout:gate==='line-refs'?refs.replace('OOR: 0','OOR: 1'):glfw.replace('Required":[]','Required":["fn"]')}];
    for (const row of [...cases,{status:0,stdout:valid}]) {
      const res=spawnSync(process.execPath,['--import',pathToFileURL(hook).href,entry,'--only='+gate,'--json'],{cwd:root,encoding:'utf8',
        env:{...process.env,AMCL_FAKE_CHECK:'scripts/check-'+gate+'.mjs',AMCL_FAKE_RESULT:JSON.stringify(row)}});
      const passed=row.status===0 && row.stdout===valid;
      assert.equal(res.status,passed?0:1,res.stderr+res.stdout);
      assert.ok(res.stdout,res.stderr);
      assert.equal(JSON.parse(res.stdout).ok,passed);
    }
  }
});

test('严格模式独立传入时扫描同一份默认目录，显式缺失文件必须失败',()=>{
  const refs=args=>spawnSync(process.execPath,['scripts/check-line-refs.mjs',...args],{cwd:root,encoding:'utf8'});
  const ordinary=refs([]),strict=refs(['--strict']);
  assert.equal(ordinary.status,0,ordinary.stderr);
  const counts=text=>text.match(/Scanned files: (\d+)\s+Total refs: (\d+)/)?.slice(1).map(Number);
  assert.ok(counts(ordinary.stdout)?.every(n=>n>0));
  assert.deepEqual(counts(strict.stdout),counts(ordinary.stdout));
  assert.equal(strict.status,/^\s+STALE:\s+[1-9]/m.test(strict.stdout)?1:0);
  assert.equal(refs(['--strict',path.join(output,'not-found.ets')]).status,1);
});
