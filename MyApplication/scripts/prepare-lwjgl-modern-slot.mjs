// Build AMCL-owned bridge classes, normalize the modern LWJGL jars, sync them
// into rawfile, then enforce the locked modern manifest as one atomic slot.

import { locateLwjglPython, lwjglPostprocessEnvironment } from './lib/lwjgl-postprocess-jdk.mjs';
import { createHash } from 'node:crypto';
import { execFileSync, spawnSync } from 'node:child_process';
import { copyFileSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import process from 'node:process';

const SCRIPT_DIR = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(SCRIPT_DIR, '..');
const PREBUILT = join(ROOT, 'prebuilt', 'lwjgl3', 'jars');
const RAWFILE = join(ROOT, 'entry', 'src', 'main', 'resources', 'rawfile', 'lwjgl');
const CHECKER = join(SCRIPT_DIR, 'check-lwjgl-modern-slot.mjs');

function run(command, args, env = process.env) {
  execFileSync(command, args, { cwd: ROOT, stdio: 'inherit', env });
}

function syncExact() {
  mkdirSync(RAWFILE, { recursive: true });
  const expected = readdirSync(PREBUILT).filter((name) => name.endsWith('.jar')).sort();
  for (const name of readdirSync(RAWFILE)) {
    if (name.endsWith('.jar') && !expected.includes(name)) rmSync(join(RAWFILE, name), { force: true });
  }
  for (const name of expected) copyFileSync(join(PREBUILT, name), join(RAWFILE, name));
}

function checkQuietly() {
  const result = spawnSync(process.execPath, [CHECKER], { cwd: ROOT, encoding: 'utf8' });
  return result.status === 0;
}

// 已验收的上一个整槽按全部 JAR 的内容识别，升级时由正式下载入口原子替换。
function previousReleaseInstalled() {
  if (!existsSync(PREBUILT)) return false;
  const manifest = JSON.parse(readFileSync(join(ROOT, 'prebuilt/lwjgl3/modern-slot.manifest.json'), 'utf8'));
  const names = readdirSync(PREBUILT).filter(name => name.endsWith('.jar')).sort((a, b) => a.localeCompare(b));
  const identity = createHash('sha256');
  for (const name of names) {
    const data = readFileSync(join(PREBUILT, name));
    identity.update(`${name}|${data.length}|${createHash('sha256').update(data).digest('hex')}\n`);
  }
  return identity.digest('hex') === manifest.previousManifestEntrySha256;
}
// 全新检出只有制品清单；由同一个正式下载/后处理入口生成，不依赖上次构建的 rawfile。
if (!existsSync(PREBUILT) || !readdirSync(PREBUILT).some(name => name.endsWith('.jar')) || previousReleaseInstalled()) {
  run(process.execPath, [join(SCRIPT_DIR, 'download-lwjgl-modern-slot.mjs'), '--force']);
}
const python = locateLwjglPython();
const jdkEnvironment = lwjglPostprocessEnvironment(python.command, python.prefix);
run(process.execPath, [join(SCRIPT_DIR, 'build-prebuilt-jars.mjs')], jdkEnvironment);
syncExact();

// The common incremental path is already byte-exact and avoids touching the jars.
// A fresh Maven download needs every normalization and compatibility pass below.
if (!checkQuietly()) {
  run(python.command, [...python.prefix, join(SCRIPT_DIR, 'patch-lwjgl-module-info.py'), PREBUILT]);
  // 与干净下载入口共用 core/NanoVG 的 ModulePackages 后处理顺序，
  // 避免本机同步成功而独立克隆无法生成同一组锁定 JAR。
  run(python.command, [...python.prefix, join(SCRIPT_DIR, 'patch-lwjgl-modulepackages.py'),
    join(PREBUILT, 'lwjgl.jar'), join(PREBUILT, 'lwjgl-nanovg.jar')]);
  run(process.execPath, [join(SCRIPT_DIR, 'lwjgl-stack-backfill', 'apply.mjs'), PREBUILT], jdkEnvironment);
  run(process.execPath, [join(SCRIPT_DIR, 'build-prebuilt-jars.mjs'), '--force']);
  run(python.command, [...python.prefix, join(SCRIPT_DIR, 'lwjgl-stb-compat', 'prepare.py'), '--module', 'stb'], jdkEnvironment);
  run(python.command, [...python.prefix, join(SCRIPT_DIR, 'lwjgl-stb-compat', 'prepare.py'), '--module', 'tinyfd'], jdkEnvironment);
  // 与公开下载入口保持同一字节流水线：TinyFD 的 Java ZIP 重写先完成，
  // 再绑定最终 OHOS Native 指纹，避免本地补处理得到另一个容器摘要。
  run(python.command, [...python.prefix, join(SCRIPT_DIR, 'finalize-lwjgl-native-hashes.py')]);
  run(python.command, [...python.prefix, join(SCRIPT_DIR, 'lwjgl-sdl-compat/build.py'),
    '--source', join(ROOT, 'prebuilt/lwjgl3/lwjgl3_src'), '--jar-dir', PREBUILT,
    '--output', join(PREBUILT, 'lwjgl-sdl.jar')]);
  syncExact();
}

const checkArgs = [CHECKER];
if (process.argv.includes('--require-source')) checkArgs.push('--require-source');
run(process.execPath, checkArgs);
// 源槽最终后处理完成后只读审核已锁定的 JDK 派生视图。源码升级需要维护者显式
// --update-lock；常规 preBuild 不接受新摘要，也不在手机上临时转换 ZIP。
const viewPython = locateLwjglPython();
run(viewPython.command, [...viewPython.prefix, join(SCRIPT_DIR, 'build-lwjgl-jdk-views.py')]);
run(process.execPath, [join(SCRIPT_DIR, 'check-lwjgl-native-surface.mjs'), join(ROOT, 'entry', 'libs', 'arm64-v8a')]);
console.log('[prepare-lwjgl-modern-slot] modern slot ready');
