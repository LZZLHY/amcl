import { evidenceTextDigest } from 'commons'
import { ParsedVersion, VersionParser } from 'feature_core'
import { resolveInstalledGameId } from 'mods'

/** 仅跨启动准备、装配和最后一次租约核对。只把摘要交给图形决议，不携带清单正文、账户或凭据。 */
export interface GraphicsInstallation {
  gameId: string
  revision: string
}

/** 对所选目录、完整游戏身份和输入清单的解析结果建立可比较的同次身份。
 * 解析结果包含有序库集、主类、继承和客户端校验值，不按文件名、长度或 mtime 猜测。
 * 兼容代码可能在构建中改数组，须在所有修改前采样。此摘要不替代客户端和运行库各自的字节校验。
 */
export function graphicsInstallation(mcDir: string, versionId: string,
  parsed: ParsedVersion | null): GraphicsInstallation {
  if (parsed === null || !versionId || !mcDir) return { gameId: '', revision: '' }
  const gameId = resolveInstalledGameId(mcDir, versionId, true)
  const facts: string[] = [mcDir, versionId, gameId, JSON.stringify(parsed)]
  return { gameId: gameId, revision: evidenceTextDigest(JSON.stringify(facts)) }
}

/** 异步探测或准备之后，只允许同一份安装继续。失败由原有准备失败路径接手，不自动换路线。 */
export function verifyGraphicsInstallation(mcDir: string, versionId: string, expected: string): void {
  if (!mcDir || !versionId || !expected) throw new Error('图形准备缺少有效的安装身份')
  const manifest = VersionParser.parse(mcDir + '/versions/' + versionId + '/' + versionId + '.json')
  if (graphicsInstallation(mcDir, versionId, manifest).revision !== expected) {
    throw new Error('游戏实例在图形准备期间发生变化，请确认版本后重新启动')
  }
}
