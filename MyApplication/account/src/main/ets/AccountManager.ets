/**
 * AccountManager.ets — 账户列表与选中态管理（单例）
 *
 * 职责：
 *   - 维护账户列表（保留顺序）和选中索引
 *   - 提供 add/remove/select/getSelected API
 *   - 透明委托持久化给 AccountStorage
 *
 * 单例风格参考 LayoutStore.ets：模块级 getAccountManager() 工厂 + init(context)。
 * 只加载微软账号。保全旧索引、历史凭据与存档，未选择账号时不创建替代玩家。
 *
 * 创建日期：2026-05-09（M1）
 */

import {
  Account,
  AccountType,
  AccountRecord,
  AccountError,
} from './Account';
import { MicrosoftAccount } from './MicrosoftAccount';
import { AccountStorage } from './AccountStorage';

import { AppLogger } from 'commons';
import { LOG_DOMAIN_ACCOUNT } from 'commons';

const TAG = 'AccountManager';

// ============================================================
//  AccountManager
// ============================================================

export class AccountManager {
  private storage: AccountStorage | null = null;
  private accounts: Account[] = [];
  /** 索引仍拥有暂时不可读的账号；打开面板或下次启动时只重试这些记录。 */
  private deferredIds: Set<string> = new Set<string>();
  get hasUnavailableAccounts(): boolean { return this.deferredIds.size > 0; }
  private selectedId: string = '';
  private _ready: boolean = false;
  private _initPromise: Promise<void> | null = null;
  /** 串行化异步账号写入；一次失败不阻塞下一次重试或另一个账号的编辑。 */
  private mutationTail: Promise<void> = Promise.resolve();

  isReady(): boolean { return this._ready; }

  async init(context: Context): Promise<void> {
    if (this._initPromise) {
      await this._initPromise;
      if (this.hasUnavailableAccounts) await this.reload(true);
      return;
    }
    this._initPromise = this._doInit(context);
    try { await this._initPromise; }
    catch (error) { this._initPromise = null; throw error as Error; }
  }

  private async _doInit(context: Context): Promise<void> {
    this.storage = new AccountStorage(context);
    await this.reload();
    this._ready = true;
    AppLogger.info(TAG, `init complete: ${this.accounts.length} accounts, selected=${this.selectedId}`,
      LOG_DOMAIN_ACCOUNT);
  }

  async waitReady(): Promise<void> {
    if (this._initPromise) await this._initPromise;
  }

  /**
   * 从持久化重新加载所有账户。
   *
   * 与账号写入串行。重试时保留已加载对象，避免失效已打开的编辑草稿或确认操作。
   */
  async reload(onlyUnavailable: boolean = false): Promise<void> {
    await this.enqueueMutation(async (): Promise<void> => { await this.loadAccounts(onlyUnavailable); });
  }

  private async loadAccounts(onlyUnavailable: boolean): Promise<void> {
    if (!this.storage) {
      this.accounts = [];
      this.selectedId = '';
      return;
    }
    if (onlyUnavailable && !this.hasUnavailableAccounts) return;
    const ids = this.storage.getAccountIds();
    const deferred = new Set<string>();
    let loaded: Account[] = [];
    for (let id of ids) {
      const current = onlyUnavailable ? this.findById(id) : undefined;
      if (current !== undefined) { loaded.push(current); continue; }
      try {
        const rec = this.storage.loadRecord(id);
        // 旧条目不加载、不解密、不重排，新增账号继续使用完整索引。
        if (!rec || rec.id !== id || rec.type !== AccountType.MICROSOFT) continue;
        if (rec.encrypted) {
          const plaintext = await this.storage.readCredentials(rec, rec.encrypted);
          rec.encrypted = { iv: '', ciphertext: plaintext, tag: '' };
        }
        const account = this.deserializeAccount(rec);
        if (account) loaded.push(account);
      } catch (_) {
        AppLogger.warn(TAG, '账号暂不可读，保留原记录和索引以便重试', null, LOG_DOMAIN_ACCOUNT);
        deferred.add(id);
      }
    }
    // 读取选中项也可能遭遇 Preferences 故障，成功读完后再一起发布新视图。
    const selected = this.storage.getSelectedId();
    this.accounts = loaded;
    this.deferredIds = deferred;
    this.selectedId = selected;
    // 旧身份不能用于启动。保留原始选择和历史索引，避免升级后静默改用另一玩家。
  }

  /** 只反序列化微软身份，旧记录均留在原处。 */
  private deserializeAccount(rec: AccountRecord): Account | null {
    return rec.type === AccountType.MICROSOFT ? MicrosoftAccount.fromRecord(rec) : null;
  }

  // ===== 查询 =====

  list(): Account[] {
    return this.accounts.slice();
  }

  findById(id: string): Account | undefined {
    if (!id || id.length === 0) return undefined;
    for (let acc of this.accounts) {
      if (acc.id === id) return acc;
    }
    return undefined;
  }

  /** 未选择账户时保持未登录。 */
  getSelected(): Account | undefined {
    return this.findById(this.selectedId);
  }

  getSelectedId(): string {
    return this.selectedId;
  }

  /** UI、QA 和启动共同读取用户明确选择的玩家。 */
  getAvailableSelection(): Account | undefined {
    return this._ready ? this.getSelected() : undefined;
  }

  /** 只返回可核验的微软账号，许可由每次启动在线查询。 */
  getSelectedForLaunch(): MicrosoftAccount {
    const account = this.getAvailableSelection();
    if (!account || !(account instanceof MicrosoftAccount) || account.type !== AccountType.MICROSOFT) {
      throw new AccountError('LICENSE_REQUIRED', '请先登录拥有 Minecraft Java 版的微软账户，再启动游戏');
    }
    if (account.requiresSignIn()) throw new AccountError('LOGIN_REQUIRED', '此账户需要重新授权，请重新添加微软账户');
    return account;
  }

  // ===== 修改 =====

  /**
   * 添加新账户到列表末尾。如果已存在同 id 则覆盖（适用于编辑/刷新）。
   *
   * 异步：MicrosoftAccount.serialize() 返回明文负载（iv/tag 为空的占位），
   * 本方法会调 storage.encrypt() 封装为真实 EncryptedBlob 后才落盘。
   */
  async add(account: Account): Promise<void> {
    await this.storeAccount(account, false);
  }

  /** 仅在微软、Xbox 及 Minecraft 档案校验完成后调用，同时保存凭据与选中态。 */
  async acceptMicrosoftLogin(account: MicrosoftAccount): Promise<void> {
    await this.storeAccount(account, true);
  }

  private async storeAccount(account: Account, microsoftLogin: boolean): Promise<void> {
    await this.enqueueMutation(async (): Promise<void> => {
      const storage: AccountStorage = this.requireStorage();
      if (this.deferredIds.has(account.id)) throw new AccountError('KEY_UNAVAILABLE', '此账号暂不可读，请稍后重试');
      if (!(account instanceof MicrosoftAccount) || account.type !== AccountType.MICROSOFT || !(await account.isUsable())) {
        throw new AccountError('LICENSE_REQUIRED', '仅支持已授权的微软账户');
      }
      const next: Account[] = this.accounts.slice();
      const existingIdx: number = next.findIndex((item: Account): boolean => item.id === account.id);
      if (existingIdx >= 0) next[existingIdx] = account;
      else next.push(account);
      const record: AccountRecord = await this.recordForStorage(account, microsoftLogin);
      // 从完整的持久索引增量加入，保留未解密账号的顺序和所有权。
      const ids = storage.getAccountIndexEntries();
      if (existingIdx < 0 && ids.includes(account.id)) throw new AccountError('ACCOUNT_CHANGED', '已存在同一记录，请重试');
      if (!ids.includes(account.id)) ids.push(account.id);
      await storage.saveRecordConfirmed(record, ids, microsoftLogin);
      this.accounts = next;
      if (microsoftLogin) this.selectedId = account.id;
      AppLogger.info(TAG, `add: id=${account.id} type=${account.type} username=${account.username}`, LOG_DOMAIN_ACCOUNT);
    });
  }

  /**
   * 删除账户。如果删的是当前选中，selectedId 清空（后续启动需要明确选择账户）。
   */
  async remove(id: string, expected?: Account, expectedSelection?: string): Promise<void> {
    await this.enqueueMutation(async (): Promise<void> => {
      // 等待队列时账号可能已被替换；旧确认不能删除新记录。
      if (expected !== undefined && (this.findById(id) !== expected || this.selectedId !== expectedSelection)) {
        throw new Error('账户状态已变化，请重新确认');
      }
      const storage: AccountStorage = this.requireStorage();
      if (this.findById(id) === undefined) return;
      const next: Account[] = this.accounts.filter((account: Account): boolean => account.id !== id);
      const selected: string = this.selectedId === id ? '' : this.selectedId;
      await storage.removeRecordConfirmed(id, storage.getAccountIndexEntries().filter((saved: Object): boolean => saved !== id), selected);
      this.accounts = next;
      this.selectedId = selected;
      AppLogger.info(TAG, `remove: id=${id}, ${this.accounts.length} remain`, LOG_DOMAIN_ACCOUNT);
    });
  }

  /**
   * 重新写入指定账户的记录（账户内部状态变化后调用，例如 setActiveCape 之后）。
   *
   * 与 `add()` 区别：
   *   - add() 会在同次确认提交中插入/替换记录与列表索引
   *   - persistOne() 只做 serialize → encrypt → saveRecord 一条记录，**不动 list 顺序**
   *
   * 适用场景：
   *   - 切换披风后保存最新 capeUrl / capeAlias / ownedCapes
   *   - 刷新令牌后保存最新 mcAccessToken / mcExpiresAt
   *   - 任何"账户已在 list 里、只是内部字段变了"的状态变更
   *
   * 失败抛 Error（encrypt 失败 / 存储 IO 失败），调用方决定是否回滚 UI。
   */
  async persistOne(account: Account): Promise<void> {
    await this.enqueueMutation(async (): Promise<void> => {
      const storage: AccountStorage = this.requireStorage();
      // 包含旧客户端令牌的记录只能继续保留或显式移除；禁止把空凭据写回覆盖原密文。
      if (!(account instanceof MicrosoftAccount) || !(await account.isUsable())) {
        throw new AccountError('LICENSE_REQUIRED', '旧版授权需要重新登录');
      }
      if (this.findById(account.id) !== account) {
        throw new AccountError('ACCOUNT_CHANGED', '账号已移除或更新，旧状态不能覆盖当前记录');
      }
      await storage.saveRecordConfirmed(await this.recordForStorage(account));
      AppLogger.info(TAG, `persistOne: id=${account.id} saved`, LOG_DOMAIN_ACCOUNT);
    });
  }

  /**
   * 切换选中账户。id 为空表示"无选中"（需要重新选择）。
   */
  async select(id: string, expected?: Account): Promise<void> {
    await this.enqueueMutation(async (): Promise<void> => {
      const storage: AccountStorage = this.requireStorage();
      const target = this.findById(id);
      // 匿名引用绑定原账号对象。前序编辑可能已提交同 ID 的新对象，需要在实际队列里核查。
      if (id.length > 0 && (!target || (expected !== undefined && target !== expected))) {
        throw new AccountError('ACCOUNT_CHANGED', '账号已移除或替换，请重新选择');
      }
      await storage.setSelectedIdConfirmed(id);
      this.selectedId = id;
      AppLogger.info(TAG, `select: id=${id || '<none>'}`, LOG_DOMAIN_ACCOUNT);
    });
  }

  // ===== 内部 =====

  /** 把失败与后续写入分离；返回给调用方的 Promise 保留本次真实错误。 */
  private enqueueMutation(operation: () => Promise<void>): Promise<void> {
    const pending: Promise<void> = this.mutationTail.then(operation);
    this.mutationTail = pending.catch((): void => {});
    return pending;
  }

  /** 不能在未初始化时假装保存成功；UI 显示错误并保留原配置。 */
  private requireStorage(): AccountStorage {
    if (this.storage === null || !this._ready) throw new AccountError('NOT_READY', '账号数据尚未就绪，请稍后重试');
    return this.storage;
  }

  /** 凭据只在本方法中封装，离线记录没有敏感字段，不改变原有加密提供者选择。 */
  private async recordForStorage(account: Account, microsoftLogin: boolean = false): Promise<AccountRecord> {
    const record: AccountRecord = account.serialize();
    if (record.encrypted && record.encrypted.ciphertext.length > 0 && record.encrypted.iv.length === 0) {
      record.encrypted = await this.requireStorage().encrypt(record.encrypted.ciphertext, record.id, microsoftLogin);
    }
    return record;
  }

}

// ============================================================
//  全局单例
// ============================================================

let _instance: AccountManager | null = null;

export function getAccountManager(): AccountManager {
  if (!_instance) {
    _instance = new AccountManager();
  }
  return _instance;
}
