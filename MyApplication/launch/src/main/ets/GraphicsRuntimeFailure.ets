/**
 * 图形运行故障属于同局证据。写入方没有结束活动的权限，启动器在原进程退出后再裁决。
 * 原始信息只保留图形阶段、数值和有限身份，不携带路径、账号、JVM 参数或驱动错误正文。
 */
import { ledgerManifestAsync, ledgerDirOf, LedgerManifest, LedgerOutcome, LedgerState,
  writeEvidenceTextAtomicAsync } from 'commons'
import { readRecoveryTextAsync } from './SessionRecoveryState'

function failurePath(filesDir: string, activity: number): string {
  return ledgerDirOf(filesDir, activity) + '/graphics-failure.json'
}

/** 保存之前校验活动所有者，文件只写入同一尝试的首次失败。重复保存只重放原始字节。 */
export async function saveGraphicsRuntimeFailure(filesDir: string, activity: number, pid: number, profile: string,
  stage: string, code: number, sequence: number, count: number): Promise<boolean> {
  if (!Number.isSafeInteger(activity) || activity <= 0 || !Number.isSafeInteger(pid) || pid <= 0 ||
    !/^[a-zA-Z0-9_.-]{1,96}$/.test(stage) || !/^[a-zA-Z0-9_.-]{1,96}$/.test(profile) ||
    !Number.isSafeInteger(sequence) || sequence <= 0 || !Number.isSafeInteger(code) || code < 0 ||
    !Number.isSafeInteger(count) || count < 0) return false
  const record = await ledgerManifestAsync(filesDir, activity)
  if (record === null || record.category !== 'launch' || record.activityId !== activity ||
    record.ownerPid !== pid || !record.runNonce) return false
  const path = failurePath(filesDir, activity)
  const body = JSON.stringify({ 'schema': 1, 'activity': activity, 'pid': pid, 'nonce': record.runNonce,
    'profile': profile, 'stage': stage, 'code': code, 'sequence': sequence, 'count': count })
  const existing = await readRecoveryTextAsync(path, 4096)
  if (existing.length > 0 && existing !== body) return false
  await writeEvidenceTextAtomicAsync(path, body)
  return true
}

/** 精确匹配应用活动、运行 nonce 和 PID。损坏或其他进程的证据不能更改本局结果。 */
export async function readGraphicsRuntimeFailure(filesDir: string, manifest: LedgerManifest): Promise<LedgerOutcome | undefined> {
  if (!manifest.runNonce || !manifest.ownerPid || manifest.activityId <= 0 || manifest.category !== 'launch') return undefined
  const raw = await readRecoveryTextAsync(failurePath(filesDir, manifest.activityId), 4096)
  if (!raw) return undefined
  try {
    const data = JSON.parse(raw) as Record<string, Object>
    if (data === null || data['schema'] !== 1 || data['activity'] !== manifest.activityId ||
      data['pid'] !== manifest.ownerPid || data['nonce'] !== manifest.runNonce ||
      typeof data['stage'] !== 'string' || !/^[a-zA-Z0-9_.-]{1,96}$/.test(data['stage'] as string) ||
      typeof data['profile'] !== 'string' || !/^[a-zA-Z0-9_.-]{1,96}$/.test(data['profile'] as string)) return undefined
    for (const key of ['code', 'sequence', 'count']) {
      if (typeof data[key] !== 'number' || !Number.isSafeInteger(data[key] as number) ||
        (data[key] as number) < (key === 'sequence' ? 1 : 0)) return undefined
    }
    return { state: LedgerState.FAILED, source: 'session.graphics',
      summary: '游戏运行时图形后端发生错误（' + (data['stage'] as string) + '，' + String(data['code']) + '）' }
  } catch (_) { return undefined }
}
