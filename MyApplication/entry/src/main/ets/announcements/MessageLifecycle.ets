/** 只有可操作首页确认后才消费一次打开。页面回退、游戏和更新回流不当作用户主动使用。 */
import { common, Want, bundleManager } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { AtomicFileWriter } from 'commons';
import { ProductBuildProfile } from 'entry/ProductBuildProfile';

interface GameCounter { count: number; last: number; }
export interface VerifiedLaunchLimit {
  product: string;
  version: string;
  code: number;
  channel: string;
  issued: number;
  expires: number;
  from: number;
  title: string;
  id: string;
  /** 旧记录没有身份字段，下一份已验证策略到达时重新确认，不能用同名 ID 延续旧目标。 */
  ruleIdentity?: string;
}
export class MessageLifecycle {
  private static initialized: boolean = false;
  private static pending: boolean = false;
  private static excluded: boolean = false;
  private static background: number = 0;
  private static skipReturn: boolean = false;
  private static gate: VerifiedLaunchLimit | null = null;
  private static channel: string = '';

  /** 首次 QA 唤醒与自动恢复不会写入玩家进度。重建启动 Ability 时不重复计数。 */
  static created(want: Want, qa: boolean): void {
    if (MessageLifecycle.initialized) return;
    MessageLifecycle.initialized = true;
    const p = want.parameters;
    MessageLifecycle.excluded = qa || p?.['amclReturnFromGame'] === true || p?.['gameExitActivityId'] !== undefined ||
      p?.['desktopLaunchError'] !== undefined || p?.['amclSideloadUpdateTransaction'] !== undefined;
    MessageLifecycle.pending = !MessageLifecycle.excluded;
  }
  static left(now: number): void { MessageLifecycle.background = now; }
  static internalReturn(): void { MessageLifecycle.skipReturn = true; }
  static consume(now: number, threshold: number, game: boolean): boolean {
    const elapsed = MessageLifecycle.background > 0 ? now - MessageLifecycle.background : 0;
    const fresh = MessageLifecycle.pending || (!game && !MessageLifecycle.skipReturn && elapsed >= threshold*60000);
    MessageLifecycle.background = 0; MessageLifecycle.pending = false; MessageLifecycle.skipReturn = false;
    if (fresh) MessageLifecycle.excluded = false;
    return fresh;
  }
  static suppressed(): boolean { return MessageLifecycle.excluded; }

  /** 游戏窗口可处于独立进程。只记录 Native 成功派发后的活动编号与累计数，无玩家或实例信息。 */
  static recordGame(context: common.UIAbilityContext, activity: number): void {
    if (!Number.isSafeInteger(activity) || activity <= 0) return;
    try {
      const file = context.filesDir + '/amcl-message-games.json';
      const state = MessageLifecycle.gameCount(context);
      if (state.last === activity) return;
      state.last = activity; state.count++;
      AtomicFileWriter.write(file,JSON.stringify(state));
    } catch (_) { /* 非必要统计不能改变游戏执行结果。 */ }
  }
  static gameCount(context: common.UIAbilityContext): GameCounter {
    try {
      const data = JSON.parse(fs.readTextSync(context.filesDir + '/amcl-message-games.json')) as GameCounter;
      if (Number.isSafeInteger(data.count) && data.count >= 0 && Number.isSafeInteger(data.last)) return data;
    } catch (_) { /* 首次使用没有记录。 */ }
    return { count:0,last:0 };
  }
  /** 仅落盘已验签、已核对当前原件和确切安装身份的短期决定，供子进程最后派发前重读。 */
  static publish(context: common.UIAbilityContext, value: VerifiedLaunchLimit | null, channel: string): void {
    AtomicFileWriter.write(context.filesDir+'/amcl-update-restriction.json', JSON.stringify(value));
    MessageLifecycle.channel = channel;
    MessageLifecycle.gate = value;
  }
  static currentChannel(channel: string): void { MessageLifecycle.channel = channel; }
  static limit(context: common.UIAbilityContext, includeScheduled: boolean = false): VerifiedLaunchLimit | null {
    let current = MessageLifecycle.gate;
    try {
      const file = context.filesDir + '/amcl-update-restriction.json';
      if (fs.accessSync(file)) current = JSON.parse(fs.readTextSync(file)) as VerifiedLaunchLimit | null;
    } catch (_) { /* 不从损坏的记录创造新限制。 */ }
    const now = Date.now();
    if (!current || current.product !== ProductBuildProfile.product || !Number.isSafeInteger(current.issued) ||
      !Number.isSafeInteger(current.expires) || !Number.isSafeInteger(current.from) || current.issued>now+60000 ||
      current.expires-current.issued > 1800000 || current.expires<=now || (!includeScheduled && current.from>now) ||
      MessageLifecycle.channel !== '' && current.channel !== MessageLifecycle.channel) return null;
    try {
      const app=bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      if (app.versionCode !== current.code || app.versionName !== current.version) return null;
    } catch (_) { return null; }
    return current;
  }
  /** 仅在捕获和派发新会话时调用。恢复现有窗口、保存及退出不受影响。 */
  static assertStart(context: common.UIAbilityContext): void {
    if (MessageLifecycle.limit(context) !== null) throw new Error('启动游戏需要更新 AMCL，请在消息与提醒中查看原因');
  }
}
