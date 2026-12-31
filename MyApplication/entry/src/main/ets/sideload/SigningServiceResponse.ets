/** 华为签名服务的数字字段兼容整数和十进制字符串，不把缺项、空值或布尔值转成成功。 */
export function signingResultCode(reply: Record<string, Object>): number | undefined {
  const ret = reply['ret'] as Record<string, Object>;
  if (!ret || Array.isArray(ret) || typeof ret !== 'object') return undefined;
  const code = ret['code'];
  if (typeof code !== 'number' && (typeof code !== 'string' || !/^(?:0|-?[1-9][0-9]*)$/.test(code))) return undefined;
  return Number.isSafeInteger(Number(code)) ? Number(code) : undefined;
}

/** 兼容未给总数的原列表。一旦声明了总数，必须与实际收到的证书逐项相符。 */
export function completeCertificateCount(reply: Record<string, Object>, length: number): boolean {
  const count = reply['total'];
  return count === undefined || count === length || count === String(length);
}
