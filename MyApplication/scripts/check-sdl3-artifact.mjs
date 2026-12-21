#!/usr/bin/env node
// Verify the shipped SDL3 binary against its provenance lock and LWJGL contract.

import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync, statSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import process from 'node:process';
import {
  computeSdl3PatchsetDigest,
} from './sdl3-patchset-digest.mjs';
import { readSdl3ArtifactLock } from './lib/sdl3-artifact-lock.mjs';
import { readUniqueZipEntry } from './zip-entry-buffer.mjs';
import { verifySdl2GamepadArtifacts } from './lib/sdl2-gamepad-artifacts.mjs';

const scriptDir = dirname(fileURLToPath(import.meta.url));
const root = resolve(scriptDir, '..');
const controller = process.argv.includes('--controller');
const name = controller ? 'libamcl_sdl_controller.so' : 'libSDL3.so';
const proofName = controller ? 'controller-build-provenance.json' : 'build-provenance.json';
const soIndex = process.argv.indexOf('--so');
const so = soIndex >= 0 ? resolve(process.argv[soIndex + 1]) : join(root, 'entry/libs/arm64-v8a', name);
const hapIndex = process.argv.indexOf('--hap');
const hap = hapIndex >= 0 ? resolve(process.argv[hapIndex + 1]) : '';
const provenanceOnly = process.argv.includes('--provenance-only');
if (!existsSync(so)) throw new Error(`SDL3 artifact missing: ${so}`);

const lock = readSdl3ArtifactLock(root, controller);

const frozen = JSON.parse(readFileSync(join(root, 'prebuilt/sdl3/runtime-manifest.json'), 'utf8'));

// 构建来源记录同样指向正在交付的 recipe、原 ELF 和 SDK strip 两种字节身份。
const proof = JSON.parse(readFileSync(join(root, 'prebuilt/sdl3', proofName), 'utf8'));
if (proof.source?.commit !== frozen.baseUpstream ||
    proof.recipe?.frozenCommit !== (controller ? frozen.gamepadRecipe : frozen.mainRecipe) ||
    frozen.artifacts[name] !== lock.get('hap_sha256') ||
    proof.source.commit !== lock.get('commit') || proof.recipe?.patchsetSha256 !== lock.get('patchset_sha256') ||
    proof.artifacts?.raw?.size !== Number(lock.get('size')) || proof.artifacts?.raw?.sha256 !== lock.get('sha256') ||
    proof.artifacts?.sdkStripAll?.size !== Number(lock.get('hap_size')) || proof.artifacts?.sdkStripAll?.sha256 !== lock.get('hap_sha256')) {
  throw new Error(proofName + ' differs from locked SDL artifact ' + name);
}

// 主窗口与手柄共用官方源提交；旧开发分支的基底和历史署名不参与制品选择。
const upstreamLock = controller ? readSdl3ArtifactLock(root) : lock;
const official = 'https://github.com/libsdl-org/SDL.git';
if (upstreamLock.get('upstream') !== official || upstreamLock.get('repo') !== official ||
    !upstreamLock.get('branch') || upstreamLock.get('branch') === 'PENDING' ||
    !/^[0-9a-f]{40}$/.test(upstreamLock.get('commit') ?? '') ||
    !/^[0-9a-f]{40}$/.test(upstreamLock.get('abi_base') ?? '') ||
    lock.get('commit') !== upstreamLock.get('commit') || proof.source?.commit !== lock.get('commit') ||
    proof.source?.repository !== official || proof.source?.abiBase !== frozen.nativeBuildAbiBase ||
    !/^[0-9a-f]{40}$/.test(frozen.nativeBuildAbiBase ?? '') ||
    frozen.bindingAbiBase !== upstreamLock.get('abi_base')) {
  throw new Error(name + ' does not match the official SDL source or the locked ABI baseline');
}

if (controller) {
  const window = JSON.parse(readFileSync(join(root, 'prebuilt/sdl3/build-provenance.json'), 'utf8'));
  if (!/^[0-9a-f]{64}$/.test(proof.source.headersSha256 ?? '') ||
      proof.source.headersSha256 !== window.source.headersSha256 ||
      proof.recipe.windowPeerSha256 !== window.artifacts.raw.sha256) {
    throw new Error('交付手柄库与本次主库原件或公开头文件不配套');
  }
}

const soBytes = readFileSync(so);
const size = statSync(so).size;
const digest = createHash('sha256').update(soBytes).digest('hex');
if (size !== Number(lock.get('size'))) throw new Error(`${name} size=${size}, expected=${lock.get('size')}`);
if (digest !== lock.get('sha256')) throw new Error(`${name} sha256=${digest}, expected=${lock.get('sha256')}`);
const expectedPatchset = lock.get('patchset_sha256') ?? '';
if (!/^[0-9a-f]{64}$/.test(expectedPatchset)) {
  throw new Error('deps.lock [sdl3-native].patchset_sha256 must be 64 lowercase hex characters');
}
const actualPatchset = computeSdl3PatchsetDigest(root, controller).sha256;
if (actualPatchset !== expectedPatchset) {
  throw new Error(`SDL3 patchset sha256=${actualPatchset}, expected=${expectedPatchset}`);
}
// 两份实测 ELF 带各自完整的冻结配方提交，摘要同时约束当前补丁正文、宿主头及交付字节。
const recipeCommit = proof.recipe.frozenCommit;
const role = controller ? 'controller' : 'window';
const revision = `SDL-${lock.get('commit').slice(0, 8)}-amcl-${role}-${recipeCommit}`;
if (!/^[0-9a-f]{40}$/.test(recipeCommit) || proof.recipe.revision !== revision ||
    lock.get('version_string') !== revision || !soBytes.includes(Buffer.from(revision+'\0'))) {
  throw new Error(name + ' does not embed its locked upstream revision and role');
}

if (controller && soIndex < 0) verifySdl2GamepadArtifacts(root, null);
if (hap) {
  if (!existsSync(hap)) throw new Error(`HAP artifact missing: ${hap}`);
  const hapBytes = readFileSync(hap);
  if (controller && soIndex < 0) verifySdl2GamepadArtifacts(root, hapBytes);
  const embedded = readUniqueZipEntry(hapBytes, 'libs/arm64-v8a/' + name);
  const embeddedDigest = createHash('sha256').update(embedded).digest('hex');
  const expectedHapSize = Number(lock.get('hap_size'));
  const expectedHapDigest = lock.get('hap_sha256') ?? '';
  if (!Number.isSafeInteger(expectedHapSize) || expectedHapSize <= 0 ||
      !/^[0-9a-f]{64}$/.test(expectedHapDigest)) {
    throw new Error('deps.lock SDL3 HAP stripped size/hash contract is missing or malformed');
  }
  if (embedded.length !== expectedHapSize ||
      embeddedDigest !== expectedHapDigest ||
      !embedded.includes(Buffer.from(revision+'\0'))) {
    throw new Error(`HAP ${name} drifted: size=${embedded.length} sha256=${embeddedDigest}; expected stripped size=${expectedHapSize} sha256=${expectedHapDigest}`);
  }
  if (!controller) {
    // 同一 HAP 同时核验现代绑定、恢复模块和 ArkTS 的实际资源身份。
    const slot = JSON.parse(readFileSync(join(root, 'prebuilt/lwjgl3/modern-slot.manifest.json'), 'utf8'));
    const sdlJar = slot.jars.find(jar => jar.name === 'lwjgl-sdl.jar');
    const recovery = readFileSync(join(root, 'launch/src/main/ets/VulkanRecoveryArtifact.ets'), 'utf8')
      .match(/VULKAN_RECOVERY_SHA256 = '([0-9a-f]{64})'/)?.[1];
    if (slot.sourceCommit !== frozen.lwjglSource || slot.manifestEntrySha256 !== frozen.modernSlot || !sdlJar || sdlJar.sha256 !== frozen.artifacts['lwjgl-sdl.jar'] ||
        !recovery || recovery !== frozen.artifacts['amcl-vulkan-recovery.jar']) {
      throw new Error('LWJGL slot or Vulkan recovery identity differs from the frozen SDL runtime');
    }
    for (const [file, expected] of [['lwjgl/lwjgl-sdl.jar', sdlJar.sha256], ['amcl-vulkan-recovery.jar', recovery]]) {
      const digest = createHash('sha256').update(readUniqueZipEntry(hapBytes, 'resources/rawfile/' + file)).digest('hex');
      if (digest !== expected) throw new Error('HAP SDL runtime pairing mismatch: ' + file);
    }
    if (!readUniqueZipEntry(hapBytes, 'ets/modules.abc').includes(recovery)) throw new Error('HAP has stale compiled Vulkan recovery identity');
  }

}

if (!provenanceOnly) {
  execFileSync(process.execPath, [
    join(scriptDir, 'check-sdl3-surface.mjs'),
    '--so', so, ...(controller ? ['--controller', '--main-so', join(root, 'entry/libs/arm64-v8a/libSDL3.so')] : []),
    '--jar', join(root, 'prebuilt/lwjgl3/jars/lwjgl-sdl.jar'),
  ], { cwd: root, stdio: 'inherit' });
  execFileSync(process.execPath, [join(scriptDir, 'check-sdl3-launch-contract.mjs')], {
    cwd: root,
    stdio: 'inherit',
  });
// The ELF hash proves which locked binary is shipped; the source contract
// proves that its reproducible patch recipe still contains the hybrid-window
// mechanism needed by Snapshot 9+ (and rejects title/version/hash selectors).
// Applied-source validation runs in build-sdl3-ohos.ps1 after patching.
  if (!controller) execFileSync(process.execPath, [
    join(scriptDir, 'check-sdl3-multiwindow-contract.mjs'),
    '--patch-series', join(root, 'prebuilt/sdl3/upstream/series'),
  ], { cwd: root, stdio: 'inherit' });
  execFileSync(process.execPath, [
    join(scriptDir, 'check-sdl3-text-session-contract.mjs'),
  ], { cwd: root, stdio: 'inherit' });
}

// 默认交付门同时核两个实际 HAP 成员。显式 --so 仅针对调用者提供的那一个制品。
if (!controller && soIndex < 0) {
  execFileSync(process.execPath, [process.argv[1], '--controller', ...process.argv.slice(2)], {cwd: root, stdio: 'inherit'});
}
console.log(`[sdl3-artifact] PASS ${size} bytes ${digest} patchset=${actualPatchset}${hap ? ' hap-embedded=match' : ''}`);
