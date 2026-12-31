/** 签名准备的可恢复原因。账号授权与安装身份分开，网络/服务错误不能被误报成缺原材料。 */
export enum SigningPreparationIssue {
  None = '',
  Identity = 'identity',
  Material = 'material',
  Service = 'service',
  Quota = 'quota',
  Permission = 'permission',
  Response = 'response',
  Preparation = 'preparation'
}

/** 仅携带安全的用户提示和恢复分类；不保留云端响应、账号标识、证书正文或认证头。 */
export class SigningPreparationError extends Error {
  readonly issue: SigningPreparationIssue;

  /** 仅当前失败界面可带回的重试标记。只关联本地批次，不进入提示、日志或持久事务。 */
  readonly retryKey: string;

  constructor(issue: SigningPreparationIssue, message: string, retryKey: string = '') {
    super(message);
    this.name = 'SigningPreparationError';
    this.issue = issue;
    this.retryKey = retryKey;
  }
}
