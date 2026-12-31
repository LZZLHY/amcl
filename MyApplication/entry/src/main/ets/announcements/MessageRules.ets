/**
 * 下行规则只表达内容和条件，不接受脚本、任意路由、包地址或远程运行许可。
 * 计数、免打扰状态与灰度种子只保留在安装沙箱。排序沿用真实发行规则。
 */
import { AppUpdatePolicy } from 'update';

export const DAY_MS: number = 86400000;
export const MESSAGE_PREFIX: string = 'remote-';
// 统一使用本地活动标识。更换后台公告、编辑天数和切换账号都不能重复打扰同一台设备。
export const LOGIN_REMINDER_ID: string = 'a8cbb435-55be-4579-ab09-f11481e21030';
export class ReminderSettings {
  enabled: boolean = true;
  dailyLimit: number = 1;
  promoDays: number = 7;
  refreshMinutes: number = 20;
  returnMinutes: number = 30;
  storeEnabled: boolean = false;
}
export class MessageOptions {
  official: boolean = true;
  feature: boolean = true;
  community: boolean = true;
  support: boolean = true;
  popups: boolean = true;
  inboxOnly: boolean = false;
  statistics: boolean = false;
  system: boolean = false;
  storeService: boolean = false;
}
export class Audience {
  id: string = '';
  title: string = '';
  body: string = '';
  titleEn: string = '';
  bodyEn: string = '';
  start: number = 0;
  end: number = 0;
  product: string = 'all';
  device: string = 'all';
  channel: string = 'all';
  release: string = 'all';
  minVersion: string = '';
  maxVersion: string = '';
  minApi: number = 0;
  maxApi: number = 0;
  rollout: number = 100;
  testOnly: boolean = false;
}
export class MessageRule extends Audience {
  style: string = 'inbox';
  category: string = 'official';
  theme: string = 'notice';
  priority: number = 1;
  language: string = 'all';
  image: string = '';
  action: string = 'close';
  primary: string = '';
  secondary: string = '';
  primaryEn: string = '';
  secondaryEn: string = '';
  value: string = '';
  keep: boolean = true;
  dismissible: boolean = true;
  stopOnAction: boolean = true;
  minOpens: number = 1;
  minVersionOpens: number = 0;
  minCampaignOpens: number = 0;
  minDays: number = 0;
  minGames: number = 0;
  minFinishes: number = 0;
  newOnly: boolean = false;
  delay: number = 3;
  intervalHours: number = 24;
  intervalOpens: number = 0;
  limit: number = 1;
  push: boolean = false;
}
export class UpgradeRule extends Audience {
  level: string = '';
  deadline: number = 0;
  minimum: string = '';
  publication: string = '';
  consequence: string = '';
  storeCode: number = 0;
  /** 四段目标类型来自签名策略绑定的实际发行，旧声明继续从名称核定。 */
  targetKind?: string;
  targetName: string = '';
  targetCode: number = 0;
  sha: string = '';
}
export class MessageReceipt {
  id: string = '';
  firstOpen: number = 0;
  shown: number = 0;
  last: number = 0;
  lastOpen: number = 0;
  muted: boolean = false;
  cleared: boolean = false;
  delivered: boolean = false;
  read: boolean = false;
  hidden: boolean = false;
  detailSeen: boolean = false;
  until: number = 0;
}
export class LocalAudience {
  releaseKind?: string;
  product: string = '';
  channel: string = '';
  device: string = '';
  version: string = '';
  code: number = 0;
  api: number = 0;
  test: boolean = false;
  language: string = 'zh';
}
export class MessageUsage {
  /** 仅记录首次发现待迁移身份的本机时刻，不持久化用户名、玩家档案或凭据。 */
  loginFirstAt?: number;
  seed: string = '';
  newInstall: boolean = false;
  first: number = 0;
  opens: number = 0;
  version: string = '';
  versionOpens: number = 0;
  games: number = 0;
  finishes: number = 0;
  finishIds: number[] = [];
  dialogs: number[] = [];
  lastPromo: number = 0;
  receipts: MessageReceipt[] = [];
  options: MessageOptions = new MessageOptions();
}
export class MessageFeed {
  schema: number = 1;
  sequence: number = 0;
  test: boolean = false;
  items: MessageRule[] = [];
  // 与普通项分开，1.0.9 及更早的读取器可忽略扩展，不会因新动作整份拒绝普通清单。
  loginReminders?: MessageRule[];
  settings: ReminderSettings = new ReminderSettings();
  pushReady: boolean = false;
}
export interface PolicyFeed {
  schema: number;
  sequence: number;
  test: boolean;
  scope: string;
  issued: number;
  expires: number;
  items: UpgradeRule[];
}
export function bounded(n: number, min: number, max: number): boolean {
  return Number.isSafeInteger(n) && n >= min && n <= max;
}
function shortText(text: string, limit: number): boolean {
  return typeof text === 'string' && text.length <= limit &&
    !new RegExp('[\\x00-\\x08\\x0b-\\x1f\\x7f\\u202a-\\u202e\\u2066-\\u2069]').test(text);
}
function member(value: string, choices: string[]): boolean { return typeof value === 'string' && choices.includes(value); }
/** 同一安装、同一消息的分组在刷新、重启与灰度扩量后稳定，服务端不知道种子。 */
export function cohort(seed: string, id: string): number {
  const key = seed + '/' + id;
  let value: number = 2166136261;
  for (let i = 0; i < key.length; i++) value = Math.imul(value ^ key.charCodeAt(i), 16777619);
  return (value >>> 0) % 100;
}
function validAudience(r: Audience, test: boolean): boolean {
  return r !== null && typeof r === 'object' && typeof r.id === 'string' && new RegExp('^[a-f0-9-]{36}$').test(r.id)
    && r.testOnly === test && shortText(r.title, 90) && r.title.trim().length > 0 && shortText(r.body, 1600) && r.body.trim().length > 0
    && shortText(r.titleEn, 120) && shortText(r.bodyEn, 2600) && bounded(r.start, 1, 4102444800000)
    && (r.end === 0 || bounded(r.end, r.start + 1, 4102444800000)) && bounded(r.rollout, 1, 100)
    && member(r.product, ['all','sideload','desktop','store']) && member(r.device, ['all','phone','tablet','desktop'])
    && member(r.channel, ['all','stable','preview']) && member(r.release, ['all','stable','preview','developer'])
    && bounded(r.minApi, 0, 1000) && (r.maxApi === 0 || bounded(r.maxApi, r.minApi, 1000))
    && (r.minVersion === '' || AppUpdatePolicy.validVersion(r.minVersion))
    && (r.maxVersion === '' || AppUpdatePolicy.validVersion(r.maxVersion));
}
function validMessage(r: MessageRule, test: boolean, login: boolean = false): boolean {
  return validAudience(r,test) && member(r.style,['inbox','dialog','toast','banner']) && member(r.category,['official','feature','community','support'])
    && member(r.theme,['notice','star','festival','feature','feedback','beta','warning','maintenance']) && member(r.language,['all','zh','en'])
    && (login ? r.action === 'microsoftLogin' && r.category === 'official' && r.theme === 'notice' &&
      r.style === 'dialog' && r.limit === 1 && r.keep && !r.newOnly && r.stopOnAction && r.push === false && !r.image &&
      r.priority === 3 && r.minOpens === 1 && r.minVersionOpens === 0 && r.minCampaignOpens === 0 &&
      r.minDays === 0 && r.minGames === 0 && r.minFinishes === 0 && !r.dismissible :
      member(r.action,['close','github','changelog','update','feedback','sponsor','docs','market','settings','copy']))
    && (!['github','sponsor'].includes(r.action) && r.theme !== 'star' || r.category === 'support')
    && shortText(r.value,256) && (login ? new RegExp('^([1-9]|[12][0-9]|30)$').test(r.value) :
      (r.action === 'copy' ? r.value.length > 0 : r.value === ''))
    && (r.image === '' || typeof r.image === 'string' && new RegExp('^[0-9a-f]{64}$').test(r.image))
    && shortText(r.primary,20) && shortText(r.secondary,20) && shortText(r.primaryEn,36) && shortText(r.secondaryEn,36)
    && (r.limit===1 || r.dismissible===true) && typeof r.keep === 'boolean' && typeof r.dismissible === 'boolean' && typeof r.stopOnAction === 'boolean' && typeof r.newOnly === 'boolean'
    && bounded(r.priority,1,3) && bounded(r.delay,0,300) && bounded(r.limit,1,100) && bounded(r.intervalHours,1,87600)
    && bounded(r.minOpens,1,1000000) && [r.minVersionOpens,r.minCampaignOpens,r.minDays,r.minGames,r.minFinishes,r.intervalOpens]
      .every((n: number): boolean => bounded(n,0,1000000)) && (r.style !== 'inbox' || r.keep && r.limit === 1);
}
/** 无法验证的整份快照不覆盖最后一次成功缓存。重复 ID 拒绝，避免同一消息身份含义分裂。 */
export function parseMessages(raw: string, test: boolean): MessageFeed {
  if (raw.length > 400000) throw new Error('消息清单过大');
  const feed = JSON.parse(raw) as MessageFeed;
  const c = feed.settings;
  const ids = new Set<string>();
  if (feed.schema !== 1 || feed.test !== test || !bounded(feed.sequence,0,Number.MAX_SAFE_INTEGER) ||
    typeof feed.pushReady !== 'boolean' || !Array.isArray(feed.items) || feed.items.length > 80 ||
    typeof c.enabled !== 'boolean' || typeof c.storeEnabled !== 'boolean' || !bounded(c.dailyLimit,1,3) ||
    !bounded(c.promoDays,7,365) || !bounded(c.refreshMinutes,5,120) || !bounded(c.returnMinutes,10,1440)) throw new Error('消息清单无效');
  for (const item of feed.items) {
    if (!validMessage(item,test) || item.id === LOGIN_REMINDER_ID || ids.has(item.id)) throw new Error('消息规则无效');
    ids.add(item.id);
  }
  if (feed.loginReminders !== undefined) {
    if (!Array.isArray(feed.loginReminders) || feed.loginReminders.length > 80 ||
      feed.loginReminders.length + feed.items.length > 80) throw new Error('登录提醒清单无效');
    for (const r of feed.loginReminders) {
      if (!validMessage(r,test,true) || r.id === LOGIN_REMINDER_ID || ids.has(r.id)) throw new Error('登录提醒规则无效');
      ids.add(r.id);
    }
  }
  return feed;
}

/** 登录提示文案固定在本机。后台只能配置展示条件和建议天数，不能指定认证地址或改变启动准入。 */
export function loginReminder(feed: MessageFeed, a: LocalAudience, u: MessageUsage, kind: string,
  now: number, fresh: boolean): MessageRule | null {
  const first = u.loginFirstAt ?? 0;
  if (!['microsoft','choose','retired','unreadable'].includes(kind) || !Number.isSafeInteger(first) ||
    first <= 0 || first > now || !feed.settings.enabled || !u.options.official) return null;
  const rules = feed.loginReminders;
  // 升级离线首开也有一份本地说明。收到专项配置后尊重暂停、到期、灰度及撤回，不再退回本地默认。
  let days = 7;
  let delay = 3;
  if (rules !== undefined) {
    if (!fresh) return null;
    const matched = rules.filter((row: MessageRule): boolean => matches(row,a,u.seed,now) &&
      (row.language === 'all' || row.language === a.language));
    matched.sort((left: MessageRule, right: MessageRule): number => right.start-left.start || left.id.localeCompare(right.id));
    if (!matched.length) return null;
    days = Number(matched[0].value);
    delay = matched[0].delay;
  }
  const reminder = new MessageRule();
  reminder.id = LOGIN_REMINDER_ID; reminder.style = 'dialog'; reminder.priority = 3;
  reminder.action = 'microsoftLogin'; reminder.testOnly = a.test; reminder.start = first;
  reminder.delay = delay; reminder.dismissible = false; reminder.value = days.toString();
  const deadline = first + days * DAY_MS;
  const date = new Date(deadline);
  const zhDate = date.getFullYear().toString() + ' 年 ' + (date.getMonth()+1).toString() + ' 月 ' + date.getDate().toString() + ' 日';
  const enDate = date.getFullYear().toString() + '-' + (date.getMonth()+1).toString().padStart(2,'0') + '-' + date.getDate().toString().padStart(2,'0');
  const original = kind === 'microsoft' || kind === 'choose';
  reminder.title = original ? '请重新登录微软账号' : '请登录微软账号';
  reminder.titleEn = original ? 'Sign in to Microsoft again' : 'Sign in to Microsoft';
  reminder.body = (now < deadline ? '建议在 ' + zhDate + '前完成，之后仍可登录。' : '现在仍可登录。') +
    (original ? '使用原账号，存档和设置会保留。' : '旧数据已保留。更换玩家前请备份世界。');
  reminder.bodyEn = (now < deadline ? 'Sign in by ' + enDate + ' if possible. You can still sign in later. ' : 'You can still sign in. ') +
    (original ? 'Use the same account to keep your player identity. Your worlds and settings stay on this device.' :
      'Your data is still here. Back up worlds before changing players.');
  reminder.primary = kind === 'choose' ? '选择账号' : original ? '重新登录' : '去登录';
  reminder.secondary = '稍后'; reminder.primaryEn = kind === 'choose' ? 'Choose account' : 'Sign in'; reminder.secondaryEn = 'Later';
  return reminder;
}

export function parsePolicies(raw: string, test: boolean, now: number): PolicyFeed {
  const feed = JSON.parse(raw) as PolicyFeed;
  if (feed.schema !== 1 || feed.scope !== 'amcl.update.v1' || feed.test !== test || !bounded(feed.sequence,0,Number.MAX_SAFE_INTEGER) ||
    !bounded(feed.issued,1,now+60000) || !bounded(feed.expires,now+1,feed.issued+1800000) ||
    !Array.isArray(feed.items) || feed.items.length > 24) throw new Error('更新策略已失效');
  const ids = new Set<string>();
  for (const r of feed.items) {
    if (!validAudience(r,test) || ids.has(r.id) || r.product === 'all' || r.channel === 'all' || r.release === 'developer' ||
      !member(r.level,['normal','important','deadline','required']) || !shortText(r.consequence,300) || !r.consequence ||
      !r.end || r.end-r.start > 90*DAY_MS || r.level === 'deadline' && !bounded(r.deadline,r.start+1,r.end-1) ||
      !bounded(r.targetCode,1,2147483647)) throw new Error('不支持的更新策略');
    if (r.product === 'store') {
      if (r.storeCode !== r.targetCode || r.channel !== 'stable' || r.publication !== '' || r.sha !== '') throw new Error('商店更新目标无效');
    } else if (!AppUpdatePolicy.validVersion(r.minimum) || !AppUpdatePolicy.validVersion(r.targetName) ||
      AppUpdatePolicy.releaseKind(r.targetName,r.targetKind) === 'invalid' ||
      AppUpdatePolicy.releaseKind(r.targetName,r.targetKind) === 'developer' || AppUpdatePolicy.compare(r.targetName,r.minimum) < 0 ||
      !shortText(r.publication,128) || !r.publication || !new RegExp('^[0-9a-f]{64}$').test(r.sha)) throw new Error('更新目标无效');
    ids.add(r.id);
  }
  return feed;
}
/** 分发行、订阅和设备独立匹配，禁用通道切换和未识别版本兜底。 */
export function matches(r: Audience, a: LocalAudience, seed: string, now: number): boolean {
  const kind = AppUpdatePolicy.releaseKind(a.version,a.releaseKind);
  return r.testOnly === a.test && kind !== 'invalid' && r.start <= now && (!r.end || now < r.end)
    && (r.product === 'all' || a.product === r.product) && (r.channel === 'all' || a.channel === r.channel)
    && (r.device === 'all' || a.device === r.device) && (r.release === 'all' || kind === r.release)
    && (!r.minVersion || AppUpdatePolicy.compare(a.version,r.minVersion) >= 0)
    && (!r.maxVersion || AppUpdatePolicy.compare(a.version,r.maxVersion) <= 0)
    && a.api >= r.minApi && (!r.maxApi || a.api <= r.maxApi) && cohort(seed,r.id) < r.rollout;
}
export function needsUpgrade(r: UpgradeRule, a: LocalAudience, seed: string, now: number): boolean {
  return matches(r,a,seed,now) && AppUpdatePolicy.automaticAllowed(a.version) && (a.product === 'store' ? a.code < r.storeCode :
    AppUpdatePolicy.compare(a.version,r.minimum) < 0 && AppUpdatePolicy.canInstall(a.code,a.version,r.targetCode,r.targetName,a.channel,false,a.releaseKind,r.targetKind));
}
export function mandatoryAt(r: UpgradeRule, now: number): boolean {
  return now >= r.start && now < r.end && (r.level === 'required' || r.level === 'deadline' && now >= r.deadline);
}
export function getReceipt(u: MessageUsage, r: MessageRule): MessageReceipt {
  const known = u.receipts.find((v: MessageReceipt): boolean => v.id === r.id);
  if (known) { known.until=r.end; return known; }
  const item = new MessageReceipt();
  item.id = r.id; item.firstOpen = Math.max(1,u.opens); item.until = r.end;
  u.receipts.push(item);
  return item;
}
export function categoryAllowed(r: MessageRule, o: MessageOptions): boolean {
  if (r.category === 'community') return o.community;
  if (r.category === 'support') return o.support;
  if (r.category === 'feature') return o.feature;
  return o.official;
}
/** 入箱不挤占弹窗额度。消息被清空、停用后刷新不得重新标未读。 */
export function qualified(r: MessageRule,a: LocalAudience,u: MessageUsage,c: ReminderSettings,now: number): boolean {
  if (!c.enabled || !matches(r,a,u.seed,now) || !categoryAllowed(r,u.options) || (r.language !== 'all' && r.language !== a.language)) return false;
  if (a.product === 'store' && (!u.options.storeService || !c.storeEnabled || r.category !== 'official' ||
    !['close','settings','update','changelog','microsoftLogin'].includes(r.action))) return false;
  const receipt = getReceipt(u,r);
  return !receipt.cleared && (!r.newOnly || u.newInstall) && u.opens >= r.minOpens && u.versionOpens >= r.minVersionOpens &&
    u.opens - receipt.firstOpen + 1 >= r.minCampaignOpens && now-u.first >= r.minDays*DAY_MS &&
    u.games >= r.minGames && u.finishes >= r.minFinishes;
}
export function canPresent(r: MessageRule,a: LocalAudience,u: MessageUsage,c: ReminderSettings,now: number): boolean {
  if (!qualified(r,a,u,c,now) || r.style === 'inbox' || u.options.inboxOnly || !u.options.popups) return false;
  const receipt = getReceipt(u,r);
  if (receipt.muted || receipt.shown >= r.limit || receipt.shown > 0 && (now-receipt.last < r.intervalHours*3600000 ||
    u.opens-receipt.lastOpen < r.intervalOpens)) return false;
  if (r.style === 'dialog' && u.dialogs.filter((t: number): boolean => now-t < DAY_MS).length >= c.dailyLimit) return false;
  return r.category !== 'support' || !u.lastPromo || now-u.lastPromo >= c.promoDays*DAY_MS;
}
/** 延期从真实呈现时刻开始，排队、离开首页或下载失败不计曝光。 */
export function displayed(u: MessageUsage,r: MessageRule,now: number): void {
  const receipt = getReceipt(u,r);
  receipt.shown++; receipt.last = now; receipt.lastOpen = u.opens;
  if (r.style === 'dialog') { u.dialogs = u.dialogs.filter((v: number): boolean => now-v < DAY_MS); u.dialogs.push(now); }
  if (r.category === 'support') u.lastPromo = now;
}
export function recordOpen(u: MessageUsage, version: string, now: number): void {
  if (!u.first) u.first = now;
  u.opens++;
  if (version !== u.version) { u.version = version; u.versionOpens = 0; }
  u.versionOpens++;
}
export function titleOf(r: Audience, en: boolean): string { return en && r.titleEn ? r.titleEn : r.title; }
export function bodyOf(r: Audience, en: boolean): string { return en && r.bodyEn ? r.bodyEn : r.body; }
