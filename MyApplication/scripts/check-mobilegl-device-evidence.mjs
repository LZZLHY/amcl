import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { createHash } from 'node:crypto';
import { parseLockSection } from './check-mobilegl-pin.mjs';
import { verifyDist, verifyHap } from './check-mobilegl-build-contract.mjs';
import { readZipEntries } from './check-mg-build-contract.mjs';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
function requireEvidence(condition, message) { if (!condition) throw new Error(message); }

export function probeEvidence(text, commit) {
  // A prior PASS must never conceal the current attempt's failure.
  const start = text.lastIndexOf('MobileGL DirectVulkan 出帧探针');
  requireEvidence(start >= 0, 'probe start missing');
  const run = text.slice(start);
  requireEvidence(!run.includes('[X]') && !run.includes('FAIL:'), 'latest probe failed');
  requireEvidence(run.includes('✅ PASS') && run.includes('eglTerminate OK'), 'probe did not complete teardown');
  requireEvidence(run.includes(`GIT@${commit.slice(0, 7)}`), 'probe source identity mismatch');
  const addresses = [...run.matchAll(/provider (gl\w+) direct=(0x\w+) proc=(0x\w+) image=([^\r\n]+)/g)];
  for (const name of ['glGetString', 'glGetIntegerv', 'glGetError']) {
    const row = addresses.find(item => item[1] === name);
    requireEvidence(row && row[2] === row[3] && row[4].endsWith('/libmobilegl.so'), `provider split: ${name}`);
  }
  requireEvidence(run.includes('GPU texture content survived pbuffer -> window') &&
    run.includes('GPU texture content survived window -> pbuffer'), 'GPU resource continuity not proved');
  const presents = [...run.matchAll(/AMCL_MOBILEGL_PRESENT successful=(\d+)/g)].map(m => Number(m[1]));
  requireEvidence(presents.length >= 5 && presents.every((v, i) => v > (i ? presents[i - 1] : 0)),
    'successful present counter did not advance through both rounds');
  return { presents: presents.length, lastPresent: presents.at(-1), providerIdentity: 'local', gpuContent: 'preserved' };
}

export function launchEvidence(text, commit) {
  const rows = text.split(/\r?\n/);
  const identity = rows.filter(line => line.includes('Using graphics backend ')).at(-1);
  requireEvidence(identity?.includes('MobileGL') && identity.includes(`GIT@${commit.slice(0, 7)}`),
    'Minecraft did not report the expected MobileGL build');
  const pid = identity.trim().split(/\s+/)[2];
  const run = rows.filter(line => line.trim().split(/\s+/)[2] === pid).join('\n');
  requireEvidence(run.includes('event=create role=presented'), 'Minecraft presented window missing');
  return { pid, backend: identity.slice(identity.indexOf('Using graphics backend')) };
}

export function exitEvidence(text) {
  const rows = text.split(/\r?\n/);
  const summary = rows.filter(line => line.includes('OPENHARMONY_WINDOW schema=1 event=summary')).at(-1);
  requireEvidence(summary, 'SDL final lifecycle summary missing');
  const fields = Object.fromEntries([...summary.matchAll(/\b(\w+)=(\d+)/g)].map(m => [m[1], Number(m[2])]));
  const pid = summary.trim().split(/\s+/)[2];
  requireEvidence(rows.some(line => line.trim().split(/\s+/)[2] === pid && line.includes('Stopping!')),
    'same-process normal Minecraft shutdown missing');
  for (const field of ['swap_fail', 'makecurrent_fail', 'config_mismatch', 'input_to_auxiliary']) {
    requireEvidence(fields[field] === 0, `${field} is nonzero or missing`);
  }
  requireEvidence(fields.swap_ok > 0 && fields.presented_notify === fields.swap_ok &&
    fields.presented_swap_success === fields.swap_ok, 'successful presentation accounting mismatch');
  requireEvidence(fields.balanced === 1 && fields.lease_acquire === fields.lease_release &&
    fields.aux_create_ok === fields.aux_destroy && fields.presented_create_ok === fields.presented_destroy,
    'window or lease lifetime unbalanced');
  return { pid, ...fields };
}

export function swapchainEvidence(text) {
  const transforms = new Map();
  const images = [];
  const failed = new Set();
  const changed = new Map();
  for (const line of text.split(/\r?\n/)) {
    const prefix = line.trim().split(/\s+/);
    const key = `${prefix[2]}:${prefix[3]}`;
    // 一次逻辑宽高反转也可能稳定在错误值。出现同一进程的几何终局时，
    // 不能因交换链没有持续振荡而把本次故障当作通过。允许已恢复的瞬时不匹配。
    if (line.includes('[AMCL-RESOLUTION]') &&
        /\b(?:phase=6\b|reason=(?:geometry-confirmation-timeout|egl-surface-renewal-rejected|physical-geometry-unconfirmed)\b)/.test(line)) {
      failed.add(prefix[2]);
    }
    // 单次反转可能一直停在错误值。只有同进程后续主目标的独立确认才能消除疑点。
    const rebuild = line.match(/swapchain rebuilt at (\d+)x(\d+) \(was (\d+)x(\d+)\)/i);
    if (rebuild && rebuild[1] !== rebuild[2] && rebuild[1] === rebuild[4] && rebuild[2] === rebuild[3])
      changed.set(prefix[2], true);
    if (changed.get(prefix[2]) && line.includes('[AMCL-RESOLUTION] observed') && /\bphase=3\b/.test(line)) {
      const actual = line.match(/\bactual=(\d+x\d+)\b/);
      const logical = line.match(/\blogical=(\d+x\d+)\b/);
      if (actual && logical && actual[1] === logical[1] && /\bsource=[12]\b/.test(line)) changed.delete(prefix[2]);
    }
    const transform = line.match(/Swapchain currentTransform = (\S+)/);
    if (transform) transforms.set(key, transform[1]);
    const extent = line.match(/Swapchain created, extent = (\d+)x(\d+)/);
    if (extent) images.push({ pid: prefix[2], key, transform: transforms.get(key), width: +extent[1], height: +extent[2] });
  }
  requireEvidence(images.length > 0, 'swapchain creation evidence missing');
  const pid = images.at(-1).pid;
  requireEvidence(!failed.has(pid), 'game drawable confirmation failed for the swapchain process');
  requireEvidence(/^[1-9]\d*$/.test(pid), 'swapchain process identity missing');
  requireEvidence(!changed.has(pid), 'unconfirmed swapchain extent reversal');
  const current = images.filter(row => row.pid === pid);
  let oscillations = 0;
  for (let i = 1; i < current.length; i++) {
    const a = current[i - 1], b = current[i];
    const transposed = a.key === b.key && a.transform && a.transform === b.transform &&
      a.width !== a.height && a.width === b.height && a.height === b.width;
    oscillations = transposed ? oscillations + 1 : 0;
    requireEvidence(oscillations < 3, 'swapchain repeatedly transposes extent without a surface transform change');
  }
  return { pid, scope: 'swapchain-only', recovery: 'insufficient', creations: current.length, extents: current.map(row => `${row.width}x${row.height}`), oscillation: false };
}

// 只核对明确采集的结构化标记。缺失时绝不凭锁定提交、一次成功交换或同一张截图补值。
// 三个采样点由专用 QA 场景独立读出，红绿蓝数值使用 24 位整型，坐标均为正向逻辑坐标。
const positive = value => Number.isSafeInteger(value) && value > 0;
const digest = bytes => createHash('sha256').update(bytes).digest('hex');
const tags = ['topLeft','topRight','bottomLeft','bottomRight','scene','hud','center'];

function verifyPattern(points, expected, phase) {
  requireEvidence(points && tags.every(name => Number.isInteger(points[name]) && points[name] >= 0
    && points[name] <= 0xffffff && points[name] === expected[name]), phase + ' marker mismatch or missing');
  requireEvidence(new Set(tags.map(name => points[name])).size === tags.length, phase + ' ambiguous pattern');
}

/** 每条恢复只核同一活动的一次边沿。检查器不派发动作，不把设备截图或账号材料上传。 */
export function recoveryEvidence(record, image) {
  requireEvidence(record?.schema === 1 && record.provider === 'mobilegl' && /^[a-f0-9]{40}$/.test(image.commit)
    && /^[a-f0-9]{64}$/.test(image.hapSha256) && /^[a-f0-9]{64}$/.test(image.loadedSha256)
    && record.hapSha256 === image.hapSha256 && record.loadedSha256 === image.loadedSha256
    && record.commit === image.commit, 'runtime image not bound to the supplied HAP');
  const { before, after, boundary, input } = record;
  requireEvidence(positive(record.pid) && positive(record.activity) && positive(record.window)
    && /^[a-f0-9]{32}$/.test(record.session), 'missing activity identity');
  const belongs = item => item && item.session === record.session && item.pid === record.pid
    && item.activity === record.activity && item.window === record.window;
  requireEvidence(belongs(boundary) && ['resume','resize','rotate','rebuild'].includes(boundary.kind)
    && positive(boundary.order), 'no matching lifecycle boundary');
  for (const frame of [before, after]) {
    requireEvidence(belongs(frame) && frame.role === 'main' && positive(frame.order)
      && positive(frame.sequence) && positive(frame.copy) && positive(frame.review)
      && positive(frame.generation) && frame.result === 'presented', 'missing main-frame receipt');
    requireEvidence(positive(frame.logicalWidth) && positive(frame.logicalHeight)
      && frame.actualWidth === frame.logicalWidth && frame.actualHeight === frame.logicalHeight
      && frame.orientation === frame.expectedOrientation && [0,90,180,270].includes(frame.orientation),
      'incorrect drawable mapping');
    for (const key of ['source','back','screen']) {
      const observation = frame[key];
      requireEvidence(belongs(observation) && observation.copy === frame.copy
        && observation.generation === frame.generation && observation.review === frame.review
        && observation.stage === key, key + ' sample belongs to another frame');
      verifyPattern(observation.marks, frame.pattern ?? {}, key);
    }
  }
  requireEvidence(before.order < boundary.order && boundary.order < after.order && after.sequence > before.sequence
    && after.copy > before.copy && after.review > before.review && after.generation >= before.generation,
    'stale post-boundary frame');
  requireEvidence(after.pattern.scene !== before.pattern.scene && after.pattern.hud !== before.pattern.hud
    && before.pattern.center === after.pattern.center, 'missing independent motion or stationary control');
  requireEvidence(belongs(input) && positive(input.order) && input.order > after.order
    && input.review === after.review && input.generation === after.generation
    && input.action === 'menu-click' && input.accepted === true && input.clickCount === 1
    && typeof input.expectedTarget === 'string' && input.expectedTarget.length > 0
    && input.actualTarget === input.expectedTarget, 'missing or mismatched input receipt');
  return { pid: String(record.pid), scope:'recovery', activity: record.activity, kind: boundary.kind,
    actualCommit: image.commit, loadedSha256: image.loadedSha256, postSequence: after.sequence };
}

function main() {
  const args = process.argv.slice(2);
  const { fields } = parseLockSection(fs.readFileSync(path.join(root, 'deps.lock'), 'utf8'));
  const evidence = [], options = new Map();
  for (let i = 0; i < args.length; i += 2) {
    const type = args[i], file = args[i + 1];
    requireEvidence(['--probe','--launch','--exit','--swapchain','--recovery','--hap','--write'].includes(type) &&
      file && !file.startsWith('--') && !options.has(type), 'unknown, duplicate or incomplete evidence argument');
    options.set(type,file);
  }
  requireEvidence(options.has('--hap') === options.has('--recovery'), 'recovery requires the matching HAP');
  for (const [type, file] of options) {
    if (type === '--write' || type === '--hap') continue;
    const bytes = fs.readFileSync(file);
    const check = { '--probe': probeEvidence, '--launch': launchEvidence, '--exit': exitEvidence,
      '--swapchain': swapchainEvidence }[type];
    let result;
    if (type === '--recovery') {
      const hap = fs.readFileSync(options.get('--hap'));
      const members = readZipEntries(hap);
      verifyHap(members, true, verifyDist().runtimeIdentity);
      const image = members.find(item => item.name === 'libs/arm64-v8a/libmobilegl.so');
      result = recoveryEvidence(JSON.parse(bytes.toString('utf8')), {
        commit: fields.commit, hapSha256: digest(hap), loadedSha256: digest(image.data) });
    } else result = check(bytes.toString('utf8'), fields.commit);
    evidence.push({ type: type.slice(2), file, sha256:digest(bytes), result });
  }
  requireEvidence(evidence.length > 0, 'no device evidence supplied');
  const pids = new Set(evidence.filter(x => x.result.pid).map(x => x.result.pid));
  requireEvidence(pids.size <= 1, 'mixed process evidence');
  const recovery = options.has('--recovery');
  const partial = options.has('--swapchain') && !recovery;
  // 明确区分待核版本和实际加载身份。旧格式只检查给定片段的范围，不能升级成整局证明。
  const result = { schema:2, expectedCommit:fields.commit, sourceCommit:recovery ? fields.commit : null,
    status:partial ? 'insufficient' : 'passed', scope:recovery ? 'recovery' : 'selected-checks', evidence };
  if (options.has('--write')) fs.writeFileSync(options.get('--write'),JSON.stringify(result,null,2)+'\n',{flag:'wx'});
  if (partial) {
    console.log('INSUFFICIENT: swapchain diagnostics only. No independent recovery evidence.');
    process.exitCode = 2;
  } else console.log('MobileGL evidence PASS (' + result.scope + ', records=' + evidence.length + ')');
}
if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
  try { main(); } catch (error) { console.error(error.message); process.exitCode = 1; }
}
