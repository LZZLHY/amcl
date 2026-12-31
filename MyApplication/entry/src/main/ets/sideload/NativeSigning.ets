/** 侧载签名唯一的原生入口。响应只在当前 Promise 内消费，签名材料和短期授权不写磁盘或日志。 */
import testNapi from 'libentry.so';
import { SigningPreparationError, SigningPreparationIssue } from './SigningPreparationError';

interface NativeSigningRequest {
  op: string;
  input?: string;
  trial?: boolean;
  request?: Object;
  profileBase64?: string;
  vault?: Object;
  job?: Object;
}

export class NativeSigning {
  /** 调用方只接触当前操作需要的字段。原生层错误按固定错误表投影，禁止回显第三方原始异常。 */
  private static async submit(request: NativeSigningRequest): Promise<Record<string, Object>> {
    try {
      const reply = await testNapi.sideloadSigningRequest(JSON.stringify(request));
      if (reply.length > 0 && reply.length <= 512 * 1024) {
        const value = JSON.parse(reply) as Record<string, Object>;
        if (value !== null && typeof value === 'object' && !Array.isArray(value)) return value;
      }
    } catch (_) { /* 本机桥接异常不得携带请求、证书或底层文件路径交给 UI。 */ }
    throw new SigningPreparationError(SigningPreparationIssue.Preparation, '应用内签名组件暂不可用，请重试更新');
  }

  static async generate(): Promise<Record<string, Object>> { return NativeSigning.submit({ op: 'generate' }); }
  static async restore(request: Object): Promise<Record<string, Object>> {
    return NativeSigning.submit({ op: 'restore', request: request });
  }
  static async profile(profileBase64: string): Promise<Record<string, Object>> {
    return NativeSigning.submit({ op: 'profile', profileBase64: profileBase64 });
  }
  static async inspect(path: string, trial: boolean = false): Promise<Record<string, Object>> {
    return NativeSigning.submit({ op: 'inspect', input: path, trial: trial });
  }
  static async sign(path: string, job: Object, vault: Object): Promise<Record<string, Object>> {
    return NativeSigning.submit({ op: 'sign', input: path, job: job, vault: vault });
  }
}
