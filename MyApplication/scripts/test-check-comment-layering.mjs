/** 手动报告只给出定位信息。回归同时核对相邻接口、报告内容和只读 CLI。 */
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { measureFile } from './check-comment-layering.mjs';

const report = fileURLToPath(new URL('./check-comment-layering.mjs', import.meta.url));
function invoke(...args) {
  const child = spawnSync(process.execPath, [report, ...args], { encoding: 'utf8' });
  assert.ifError(child.error);
  assert.equal(child.signal, null);
  return child;
}

test('分开相邻接口的说明，保留块注释里的空行和起点', () => {
  const first = ['/**', ...Array(17).fill(' * 字段说明'), ' */'];
  const input = ['const tag = "// 不是注释";', ...first, '/** 下一个接口 */', 'export const next = 1;'];
  const m = measureFile(input.join('\r\n'));
  assert.equal(m.worstBlockAt, 2);
  assert.equal(m.worstBlock, 19);
  assert.equal(m.commentLines, 20);
  assert.equal(m.blocksOverWarn, 0);
  assert.equal(measureFile('/* a\n\nb */').worstBlock, 3);
  assert.equal(measureFile('/* a */ /* b */').commentLines, 1);
});

test('行注释按连续行计数，空行和代码分隔段落，20 与 40 行均可定位', () => {
  const block = n => Array(n).fill('// 当前约束').join('\n');
  const m = measureFile([block(19), '', block(20), 'int n;', block(40)].join('\n'));
  assert.equal(m.blocksOverWarn, 2);
  assert.equal(m.blocksOverLoud, 1);
  assert.equal(m.worstBlockAt, 42);
  assert.equal(m.worstBlock, 40);
  assert.equal(measureFile('const char* s = "// text";').commentLines, 0);
});

test('真实 CLI 正常输出只读统计，旧写入参数被明确拒绝', () => {
  const json = invoke('--json');
  assert.equal(json.status, 0, json.stderr);
  const data = JSON.parse(json.stdout);
  assert.ok(data.measured.fileCount > 0);
  assert.ok(!Object.hasOwn(data, 'diff'));
  const list = invoke('--worst');
  assert.equal(list.status, 0, list.stderr);
  assert.match(list.stdout, /仅供审阅/);
  const obsolete = invoke('--update-baseline');
  assert.equal(obsolete.status, 2);
  assert.match(obsolete.stderr, /无基线写入/);
});
