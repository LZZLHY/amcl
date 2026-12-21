#!/usr/bin/env node
/** 普通 OHOS 进程内配方的源码准备入口。外部依赖来自当前 gitlink 与 glslang 的提交清单。 */
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync, spawnSync } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parseLockSection, SUBMODULE_REL } from './check-mobilegl-pin.mjs';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const environment = { ...process.env, GIT_LFS_SKIP_SMUDGE: '1' };
const nested = ['3rdparty/glslang', '3rdparty/SPIRV-Cross', '3rdparty/xxHash', '3rdparty/VulkanMemoryAllocator',
  '3rdparty/Vulkan-Headers', '3rdparty/Vulkan-Utility-Libraries', '3rdparty/SPIRV-Reflect', '3rdparty/asio', 'include/ska'];
const externalPins = new Map([['spirv-tools', 'spirv_tools_commit'], ['spirv-tools/external/spirv-headers', 'spirv_headers_commit']]);

function git(directory, ...args) {
  return execFileSync('git', ['-c', 'core.longpaths=true', '-C', directory, ...args],
    { encoding: 'utf8', env: environment, maxBuffer: 16 * 1024 * 1024 }).trim();
}

/** 只有这里就是 Git 工作树根且本地改动为空，才能采用或更新它；不能让 Git 退回查询父仓。 */
function cleanHead(directory) {
  if (!fs.existsSync(path.join(directory, '.git')) || fs.lstatSync(directory).isSymbolicLink() ||
      path.relative(fs.realpathSync(directory), fs.realpathSync(git(directory, 'rev-parse', '--show-toplevel'))) !== '') {
    throw new Error(`Missing Git checkout at ${directory}`);
  }
  if (git(directory, 'status', '--porcelain=v1', '--untracked-files=all')) throw new Error(`Dirty source: ${directory}`);
  const head = spawnSync('git', ['-C', directory, 'rev-parse', '--verify', '--quiet', 'HEAD'], { encoding: 'utf8' });
  if (head.status === 1) return ''; // 上次刚 init 即中断的空仓允许继续拉取。
  if (head.status !== 0) throw new Error(`Cannot identify HEAD: ${directory}`);
  return head.stdout.trim();
}

function requirePin(directory, pin) {
  const head = cleanHead(directory);
  if (head !== pin) throw new Error(`Wrong commit at ${directory}: expected ${pin}, got ${head}`);
}

function preserveExisting(directory) {
  if (fs.existsSync(path.join(directory, '.git'))) return cleanHead(directory);
  if (fs.existsSync(directory) && (fs.lstatSync(directory).isSymbolicLink() || fs.readdirSync(directory).length)) {
    throw new Error(`Nonempty directory without its Git checkout: ${directory}`);
  }
  return '';
}

/** 用索引内的 gitlink 准备子模块，检查模式不修改目录或访问网络。 */
function moduleAt(parent, relative, checkOnly, expected) {
  const pin = git(parent, 'ls-files', '--stage', '--', relative).match(/^160000 ([0-9a-f]{40}) 0\t/)?.[1];
  if (!pin || (expected && expected !== pin)) throw new Error(`Missing or mismatched gitlink: ${relative}`);
  const directory = path.join(parent, relative);
  if (!checkOnly && preserveExisting(directory) !== pin) {
    git(parent, 'submodule', 'update', '--init', '--depth', expected ? '64' : '1', '--', relative);
  }
  requirePin(directory, pin);
  return directory;
}

/** 逐级拒绝链接，防止被忽略的 External 目录把读取或 checkout 导向别的工作树。 */
export function prepareExternals(glslang, fields, checkOnly) {
  const { commits } = JSON.parse(fs.readFileSync(path.join(glslang, 'known_good.json'), 'utf8'));
  for (const [name, key] of externalPins) {
    const matches = commits.filter(item => item.name === name);
    const entry = matches[0];
    if (matches.length !== 1 || entry.site !== 'github' || !/^[\w.-]+\/[\w.-]+$/.test(entry.subrepo) ||
        entry.subdir !== `External/${name}` || !/^[0-9a-f]{40}$/.test(entry.commit) || entry.commit !== fields[key]) {
      throw new Error(`known_good.json and deps.lock disagree: ${name}`);
    }
    let directory = glslang;
    for (const part of entry.subdir.split('/')) {
      directory = path.join(directory, part);
      if (fs.lstatSync(directory, { throwIfNoEntry: false })?.isSymbolicLink()) throw new Error(`Linked External: ${directory}`);
    }
    if (!checkOnly && preserveExisting(directory) !== entry.commit) {
      if (!fs.existsSync(path.join(directory, '.git'))) {
        fs.mkdirSync(directory, { recursive: true });
        git(directory, 'init', '--quiet');
      }
      git(directory, 'fetch', '--no-tags', '--depth', '1', `https://github.com/${entry.subrepo}.git`, entry.commit);
      git(directory, 'checkout', '--detach', '--no-overwrite-ignore', entry.commit);
    }
    requirePin(directory, entry.commit);
  }
}

export function prepareSource(project, checkOnly) {
  const { fields, problems } = parseLockSection(fs.readFileSync(path.join(project, 'deps.lock'), 'utf8'));
  if (problems.length) throw new Error(problems.join('\n'));
  const mobile = moduleAt(project, SUBMODULE_REL, checkOnly, fields.commit);
  for (const dependency of nested) moduleAt(mobile, dependency, checkOnly);
  prepareExternals(path.join(mobile, '3rdparty/glslang'), fields, checkOnly);
  console.log(`MobileGL source verified: ${fields.commit}, ${nested.length} gitlinks and ${externalPins.size} Externals`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const args = process.argv.slice(2);
    if (args.length && (args.length !== 1 || args[0] !== '--check')) throw new Error('Usage: node scripts/prepare-mobilegl-source.mjs [--check]');
    prepareSource(root, args.includes('--check'));
  } catch (error) { console.error(error.message); process.exitCode = 1; }
}
