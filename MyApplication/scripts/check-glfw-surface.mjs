#!/usr/bin/env node
// scripts/check-glfw-surface.mjs
//
// GLFW native 符号覆盖检查（方案 B）。
//
// 方案 B：lwjgl-glfw.jar 用 LWJGL **上游原版** GLFW.class（252 方法全在），GLFW 的 C 符号
// 由 libglfw.so 导出（标准 GLFW C ABI），上游 Java 绑定经 org.lwjgl.glfw.libname + libffi 直接调。
// 风险点：libglfw.so 若缺某个上游会查的 C 符号 → GLFW 类初始化（必需符号）或调用时（Optional
// 符号被调用，如 MC 26.1 的 IME 回调）抛异常崩溃。
//
// 本脚本核对：上游 generated GLFW.java 里 apiGetFunctionAddress[Optional](GLFW, "glfwXxx") 列出的
// 全部 C 符号（118 必需 + 7 Optional），是否由 entry/src/main/cpp/glfw 的 C/C++ 源文件或其显式引入的实现片段提供。
//   - 必需符号缺失 → 一定崩（类初始化），硬失败。
//   - Optional 符号缺失 → 被实际调用时才崩（MC 26.1 IME NPE 就是这么来的），默认也按硬失败处理
//     （阈值 --max-optional-missing 控制；方案 B 下应 0）。
// 核对 GLFW 的文本标识与同一实现的数字接口。LWJGL 发布版本另列，两者采用不同的版本序列。
//
// 退出码：0 = 通过；非 0 = 超阈值。
// 用法：
//   node scripts/check-glfw-surface.mjs
//   node scripts/check-glfw-surface.mjs --list      # 打印完整缺失清单
//   node scripts/check-glfw-surface.mjs --json       # 机器可读输出
//   node scripts/check-glfw-surface.mjs --max-native-missing=0 --max-optional-missing=0

import fs from 'node:fs';
import path from 'node:path';
import url from 'node:url';

const ROOT = path.resolve(path.dirname(url.fileURLToPath(import.meta.url)), '..');

const argv = process.argv.slice(2);
const hasFlag = (k) => argv.includes(`--${k}`);
const optNum = (k, def) => {
  const m = argv.find((a) => a.startsWith(`--${k}=`));
  return m ? parseInt(m.slice(k.length + 3), 10) : def;
};

// 默认阈值：方案 B 要求 native 导出全部 GLFW 符号（必需 + Optional 都 0 缺失）。
const DEFAULTS = {
  maxNativeMissing: optNum('max-native-missing', 0),
  maxOptionalMissing: optNum('max-optional-missing', 0),
};

const UPSTREAM_GLFW = path.join(
  ROOT,
  'prebuilt/lwjgl3/lwjgl3_src/modules/lwjgl/glfw/src/generated/java/org/lwjgl/glfw/GLFW.java',
);
const NATIVE_GLFW_DIR = path.join(ROOT, 'entry/src/main/cpp/glfw');
const NATIVE_COMPAT = path.join(NATIVE_GLFW_DIR, 'glfw_compat.cpp');

function color(s, c) {
  return process.stdout.isTTY ? `\x1b[${c}m${s}\x1b[0m` : s;
}
const red = (s) => color(s, 31);
const green = (s) => color(s, 32);
const yellow = (s) => color(s, 33);
const dim = (s) => color(s, 90);

function readOrDie(p, label) {
  if (!fs.existsSync(p)) {
    console.error(red(`[check-glfw-surface] missing ${label}: ${p}`));
    console.error(dim('  (submodule not checked out? run `git submodule update --init`)'));
    process.exit(2);
  }
  return fs.readFileSync(p, 'utf8');
}

// ── 上游 distinct glfw* 公共方法名（仅供信息展示）──────────────
function upstreamMethods(text) {
  const set = new Set();
  const re = /public static\b[^\n;{]*?\b(glfw[A-Za-z0-9_]+)\s*\(/g;
  let m;
  while ((m = re.exec(text))) set.add(m[1]);
  return set;
}

// ── 上游必需 / 可选 C 符号 ──────────────────────────────────────
function upstreamSymbols(text) {
  const required = new Set();
  const optional = new Set();
  const reReq = /apiGetFunctionAddress\(\s*GLFW\s*,\s*"(glfw[A-Za-z0-9_]+)"\s*\)/g;
  const reOpt = /apiGetFunctionAddressOptional\(\s*GLFW\s*,\s*"(glfw[A-Za-z0-9_]+)"\s*\)/g;
  let m;
  while ((m = reReq.exec(text))) required.add(m[1]);
  while ((m = reOpt.exec(text))) optional.add(m[1]);
  // reReq 锚定 "apiGetFunctionAddress("，不会命中 "...Optional("；保险起见从 required 剔除 optional。
  for (const o of optional) required.delete(o);
  return { required, optional };
}

// ── native 实现的 C 符号（定义或前向声明都算"可导出"）──────────
function nativeImplementedSymbols(dir) {
  const set = new Set();
  // 只读取翻译单元实际引入的同目录实现。孤立的 .inc 和仅有声明的头不提供可调用符号。
  const files = new Set(fs.readdirSync(dir).filter((f) => /\.(c|cpp)$/.test(f)));
  const reAny = /\b(glfw[A-Za-z0-9_]+)\s*\(/g;
  for (const f of files) {
    const txt = fs.readFileSync(path.join(dir, f), 'utf8');
    for (const include of txt.matchAll(/^[ \t]*#[ \t]*include[ \t]+"([\w.-]+\.inc)"/gm)) {
      files.add(include[1]);
    }
    let m;
    while ((m = reAny.exec(txt))) set.add(m[1]);
  }
  return set;
}

// GLFW 数值契约与 JVM 加载的 LWJGL 发布号是两个独立的事实。
function nativeApiVersion() {
  const header = readOrDie(path.join(NATIVE_GLFW_DIR, 'glfw_compat.h'), 'GLFW ABI header');
  const parts = ['MAJOR','MINOR','REVISION'].map(name =>
    header.match(new RegExp('^#define\\s+GLFW_VERSION_' + name + '\\s+([0-9]+)\\s*$', 'm'))?.[1]);
  return parts.every(Boolean) ? parts.join('.') : null;
}

// native glfw_compat.cpp 的版本串
function nativeVersionNum() {
  if (!fs.existsSync(NATIVE_COMPAT)) return { str: null, num: null };
  const txt = fs.readFileSync(NATIVE_COMPAT, 'utf8');
  // 桌面和移动分支分别返回标识。两端均要读到，不再把 #if 后的实际版本误报为 null。
  const body = txt.match(/glfwGetVersionString\(void\)\s*\{([^{}]*)\}/)?.[1] ?? '';
  const api = nativeApiVersion();
  const names = [...body.matchAll(/\breturn\s+(AMCL_GLFW_VERSION_TEXT\s+)?"([^"]+)"\s*;/g)]
    .map(m => (m[1] ? api ?? '' : '') + m[2]);
  const versions = new Set(names.map(name => name.match(/^\d+\.\d+\.\d+/)?.[0] ?? null));
  return { str: names.join(' | ') || null, num: versions.size === 1 ? [...versions][0] : null };
}

// deps.lock [lwjgl-jars].version
function deployedVersion() {
  try {
    const t = fs.readFileSync(path.join(ROOT, 'deps.lock'), 'utf8');
    return (t.match(/\[lwjgl-jars\][\s\S]*?^\s*version\s*=\s*([0-9.]+)/im) || [, null])[1];
  } catch {
    return null;
  }
}

// ── run ────────────────────────────────────────────────────────
const upstreamText = readOrDie(UPSTREAM_GLFW, 'upstream GLFW.java (submodule)');

const upMethods = upstreamMethods(upstreamText);
const { required, optional } = upstreamSymbols(upstreamText);
const nativeSyms = nativeImplementedSymbols(NATIVE_GLFW_DIR);

const nativeMissing = [...required].filter((x) => !nativeSyms.has(x)).sort();
const nativeOptMissing = [...optional].filter((x) => !nativeSyms.has(x)).sort();
const nv = nativeVersionNum();
const depVer = deployedVersion();
const apiVersion = nativeApiVersion();

const result = {
  deployedVersion: depVer,
  nativeApiVersion: apiVersion,
  upstreamDistinctMethods: upMethods.size,
  requiredSymbolCount: required.size,
  optionalSymbolCount: optional.size,
  nativeMissingRequiredCount: nativeMissing.length,
  nativeMissingRequired: nativeMissing,
  nativeMissingOptionalCount: nativeOptMissing.length,
  nativeMissingOptional: nativeOptMissing,
  nativeVersion: nv.str,
  nativeVersionNum: nv.num,
  thresholds: DEFAULTS,
};

if (hasFlag('json')) {
  console.log(JSON.stringify(result, null, 2));
}

const reqOk = nativeMissing.length <= DEFAULTS.maxNativeMissing;
const optOk = nativeOptMissing.length <= DEFAULTS.maxOptionalMissing;
const versionMismatch = !apiVersion || !nv.num || apiVersion !== nv.num;
const ok = reqOk && optOk; // 版本不一致只 WARN，不阻断（升级中途允许临时不一致）

if (!hasFlag('json')) {
  console.log(`\n=== GLFW Surface Check (Plan B) ===\n`);
  console.log(`deployed version (deps.lock): ${depVer}`);
  console.log(`upstream (submodule): ${UPSTREAM_GLFW.replace(ROOT + path.sep, '')}`);
  console.log(`  distinct glfw* methods : ${upMethods.size}`);
  console.log(`  required C symbols     : ${required.size}`);
  console.log(`  optional C symbols     : ${optional.size}`);
  console.log('');
  console.log(
    `${reqOk ? green(' OK ') : red('FAIL')}  native-required    : 缺 ${nativeMissing.length} / ${required.size} 必需符号 (阈值 ${DEFAULTS.maxNativeMissing})`,
  );
  console.log(
    `${optOk ? green(' OK ') : red('FAIL')}  native-optional    : 缺 ${nativeOptMissing.length} / ${optional.size} Optional 符号 (阈值 ${DEFAULTS.maxOptionalMissing})`,
  );
  console.log(
    `${versionMismatch ? yellow('WARN') : green(' OK ')}  version-sync       : glfwGetVersion=${apiVersion}  native="${nv.str}" (${nv.num})`,
  );
  if (versionMismatch) {
    console.log(yellow(`       ⚠️ GLFW 标识串缺失或与数字接口不一致，请核查两个前端分支。`));
  }

  if (hasFlag('list')) {
    if (nativeMissing.length) {
      console.log(`\n${red('native 缺失的必需 C 符号:')}`);
      for (const m of nativeMissing) console.log(`  - ${m}`);
    }
    if (nativeOptMissing.length) {
      console.log(`\n${yellow('native 缺失的 Optional C 符号（被调用即崩，方案 B 也应补全）:')}`);
      for (const m of nativeOptMissing) console.log(`  - ${m}`);
    }
  } else if (nativeMissing.length || nativeOptMissing.length) {
    console.log(dim(`\n  (加 --list 查看完整缺失清单)`));
  }

  console.log(`\n=== ${ok ? green('PASS') : red('FAIL')} ===\n`);
}

process.exit(ok ? 0 : 1);
