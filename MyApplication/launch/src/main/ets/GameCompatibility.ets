import { LoaderGeneration } from './LoaderGenerationRegistry';
import { GAME_COMPAT_RUNTIME_JAR } from './GameCompatibilityArtifact';
import { VULKAN_RECOVERY_RUNTIME_JAR, VULKAN_RECOVERY_MIN_LOADER } from './VulkanRecoveryArtifact';

interface GameCompatibilityRule {
  minecraft: string;
  generation: LoaderGeneration;
}

const GAME_COMPATIBILITY_RULES: GameCompatibilityRule[] = [
  { minecraft: '1.21.11', generation: LoaderGeneration.FabricKnot },
  // 26.2 的 Create Fly 补丁在 JAR 内继续按实际类 SHA-256 门控；未安装该模组时不应用变换。
  { minecraft: '26.2', generation: LoaderGeneration.FabricKnot },
  // Controlify 的实际版本与类指纹由 Knot 内的兼容插件核实。
  { minecraft: '26.3', generation: LoaderGeneration.FabricKnot },
];

export function gameCompatibilityPath(filesDir: string): string {
  return filesDir + '/runtime-compat/' + GAME_COMPAT_RUNTIME_JAR;
}

/** Compatibility delivery is separate from classpath ownership and renderer policy. */
export function applyGameCompatibility(args: string[], minecraft: string,
  generation: LoaderGeneration, filesDir: string): string[] {
  let enabled = false;
  for (const rule of GAME_COMPATIBILITY_RULES) {
    if (rule.minecraft === minecraft && rule.generation === generation) enabled = true;
  }
  if (!enabled) return args;
  return appendManagedFabricMod(args, filesDir + '/runtime-compat/amcl-fabric-compat-', gameCompatibilityPath(filesDir));
}

/** 发布代次和 VkSurface 所有权只对已审计的快照、Knot 与原生 SDL/Vulkan 路由成立。 */
export function usesVulkanSurfaceRecovery(gameId: string, generation: LoaderGeneration, profile: string,
  windowProvider: string, requirementId: string): boolean {
  return gameId === '26.4-snapshot-1' && generation === LoaderGeneration.FabricKnot &&
    (profile === 'minecraft-vulkan' || profile === 'panvk') && windowProvider === 'SDL3' &&
    requirementId === 'minecraft-26.4-snapshot1-sdl-vulkan-v1';
}

export function vulkanRecoveryPath(filesDir: string): string {
  return filesDir + '/runtime-compat/' + VULKAN_RECOVERY_RUNTIME_JAR;
}

/** Fabric 的数字段可省略尾部的零，同号预览版低于正式版。 */
function meetsRecoveryLoader(version: string): boolean {
  const parsed = /^([0-9]+(?:\.[0-9]+)*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/.exec(version);
  if (!parsed) return false;
  const parts: number[] = parsed[1].split('.').map((part: string): number => Number(part));
  if (parts.some((part: number): boolean => !Number.isSafeInteger(part) || part > 2147483647)) return false;
  const minimum: string[] = VULKAN_RECOVERY_MIN_LOADER.split('.');
  for (let i = 0; i < Math.max(parts.length, minimum.length); i++) {
    const actual: number = parts[i] ?? 0;
    const required: number = Number(minimum[i] ?? '0');
    if (actual !== required) return actual > required;
  }
  return !parsed[2];
}

export function applyVulkanSurfaceRecovery(args: string[], filesDir: string, loaderVersion: string): string[] {
  if (!meetsRecoveryLoader(loaderVersion)) {
    throw new Error('26.4 Snapshot 1 原生 Vulkan 需要 Fabric Loader ' + VULKAN_RECOVERY_MIN_LOADER +
      ' 或更高版本。当前实例的 Loader 版本为 ' + (loaderVersion || '未知') + '，请先升级此实例的 Fabric Loader。');
  }
  return appendManagedFabricMod(args, filesDir + '/runtime-compat/amcl-vulkan-recovery-', vulkanRecoveryPath(filesDir));
}

function appendManagedFabricMod(args: string[], managedPrefix: string, modPath: string): string[] {
  const key = '-Dfabric.addMods=';
  const result: string[] = [];
  const mods: string[] = [];
  for (const arg of args) {
    if (!arg.startsWith(key)) {
      result.push(arg);
      continue;
    }
    for (const path of arg.substring(key.length).split(':')) {
      if (path.length > 0 && !path.startsWith(managedPrefix) && mods.indexOf(path) < 0) mods.push(path);
    }
  }
  mods.push(modPath);
  result.push(key + mods.join(':'));
  return result;
}
