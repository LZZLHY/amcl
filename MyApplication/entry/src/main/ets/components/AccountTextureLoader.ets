/** 账户的游戏外观只接受官方纹理地址。历史本地引用保持不可用，也不会触发远程头像回退。 */
import { image } from '@kit.ImageKit';
import { getRemotePixelMap } from 'commons';

export function isLocalAccountTexture(source: string): boolean {
  return source.startsWith('amcl-texture:');
}

/** 旧档案可能使用 HTTP，统一以 HTTPS 请求；不允许外置域、查询参数和其他本地路径。 */
export async function loadAccountTexture(source: string): Promise<image.PixelMap | null> {
  if (!/^https?:\/\/textures\.minecraft\.net\/texture\/[0-9a-f]{32,64}$/i.test(source)) return null;
  return getRemotePixelMap(source.replace(/^http:/i, 'https:'));
}
