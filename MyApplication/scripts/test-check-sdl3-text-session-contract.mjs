#!/usr/bin/env node
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createHostTestScope } from './lib/host-test-lifecycle.mjs';
import { computeSdl3PatchsetDigest, readSdl3SourceCopies, readWindowPatches } from './sdl3-patchset-digest.mjs';
import { analyzeTextSessionContract, readContract } from './check-sdl3-text-session-contract.mjs';

function check(label, value) {
  if (!value) throw new Error(`FAIL ${label}`);
  console.log(`PASS ${label}`);
}

const active = readContract();
check('active upstream text contract', analyzeTextSessionContract(active).ok);
check('event pump is wired', !analyzeTextSessionContract({ ...active, events: '' }).ok);
check('missing owned-text release fails closed', !analyzeTextSessionContract({
  ...active, source: active.source.replaceAll('TextRelease', 'MissingRelease'),
}).ok);
// 其它输入源的清理不能掩盖 typed RESET 漏清。
const typedReset = /OPENHARMONY_RetireControls\(2, 0, false, false\);\s*SDL_SendEditingText\("", 0, 0\);/;
for (const [label, replacement] of [
  ['skips typed control retirement', 'SDL_SendEditingText("", 0, 0);'],
  ['leaks preedit', 'OPENHARMONY_RetireControls(2, 0, false, false);'],
]) {
  const mutated = active.source.replace(typedReset, replacement);
  check('production RESET mutation applied: ' + label, mutated !== active.source);
  const report = analyzeTextSessionContract({ ...active, source: mutated });
  check('production RESET rejects: ' + label, report.checks.some(row =>
    row.label === 'RESET retires typed controls and clears preedit' && !row.ok));
}
// 改名只影响构建身份。后续补丁若真正撤走事件泵，则检查最终源码时必须发现。
const root = fileURLToPath(new URL('../', import.meta.url));
const scope = createHostTestScope('sdl-text-recipe');
const copy = scope.directory;
function copyInput(rel) {
  const output = path.join(copy, rel);
  fs.mkdirSync(path.dirname(output), { recursive: true });
  fs.cpSync(path.join(root, rel), output, { recursive: true });
}
const directory = 'prebuilt/sdl3/upstream';
for (const rel of ['deps.lock', 'prebuilt/sdl3/tests/fixtures', directory + '/source-headers.json',
  ...readSdl3SourceCopies(root).map(row => row.file)]) copyInput(rel);
const patches = readWindowPatches(root);
const files = patches.map(row => row.name);
files[0] = '0001-renamed-for-test.patch';
for (const [i, row] of patches.entries()) fs.writeFileSync(path.join(copy, directory, files[i]), row.text);
const series = path.join(copy, directory, 'series');
fs.writeFileSync(series, files.join('\n') + '\n');
assert.ok(analyzeTextSessionContract(readContract(copy)).ok);
assert.notEqual(computeSdl3PatchsetDigest(copy).sha256, computeSdl3PatchsetDigest(root).sha256);
const file = 'src/video/openharmony/SDL_openharmonyevents.c';
const lines = readContract(copy).events.split('\n');
const n = lines.findIndex(line => line.trim() === 'OPENHARMONY_AMCL_PumpEvents();');
assert.ok(n > 0);
const followup = '9999-disconnect-text-pump.patch';
fs.writeFileSync(path.join(copy, directory, followup), [
  'diff --git a/' + file + ' b/' + file, '--- a/' + file, '+++ b/' + file,
  '@@ -' + n + ',3 +' + n + ',3 @@', ' ' + lines[n - 1], '-' + lines[n],
  '+    (void)_this;', ' ' + lines[n + 1], '',
].join('\n'));
fs.appendFileSync(series, followup + '\n');
assert.ok(!analyzeTextSessionContract(readContract(copy)).ok);
await scope.close();
console.log('[test-check-sdl3-text-session-contract] ALL PASS');
