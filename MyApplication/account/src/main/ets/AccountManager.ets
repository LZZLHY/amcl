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
import { AccountStorage, MicrosoftRecordSnapshot } from './AccountStorage';
import { MissingStoredKeyError } from './HuksCryptoProvider';

import { AppLogger, ProcessPreferences } from 'commons';
import { LOG_DOMAIN_ACCOUNT } from 'commons';

const TAG = 'AccountManager';

// ============================================================
//  AccountManager
// ============================================================

/** 面板只收到一次展示期有效的匿名编号，不持有持久记录、凭据、UUID 或密钥别名。 */
export interface MissingMicrosoftLogin {
  reference: number;
  username: string;
  signedInAgain: boolean;
  selectFirst: boolean;
}

interface MissingLoginReview {
  source: MicrosoftRecordSnapshot;
  replacement?: MicrosoftRecordSnapshot;
  confirmation: number;
}

// 仅面向本次授权的快照。原始密文由管理器保留，不传到页面、技能或消息系统。
export interface MicrosoftLoginTarget {
  readonly id: string;
  readonly username: string;
  readonly revision: number;
}

export class AccountManager {
  private storage: AccountStorage | null = null;
  private accounts: Account[] = [];
  /** 索引仍拥有暂时不可读的账号；打开面板或下次启动时只重试这些记录。 */
  private deferredIds: Set<string> = new Set<string>();
  get hasUnavailableAccounts(): boolean { return this.deferredIds.size > 0; }
  get unavailableAccountCount(): number { return this.deferredIds.size; }
  private missingKeyIds: Set<string> = new Set<string>();
  private loginReviews: Map<number, MissingLoginReview> = new Map<number, MissingLoginReview>();
  private nextLoginReview: number = 0;
  private selectedId: string = '';
  private identityRevision: number = 0;
  /** 授权开始前的原始密文仅由管理器持有，最多保留当前一次，便于检查浏览器往返中的存储变化。 */
  private loginSnapshot?: MicrosoftRecordSnapshot;
  private retiredIds: Set<string> = new Set<string>();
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
    AppLogger.info(TAG, `init complete: ${this.accounts.length} accounts`,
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
    const missing = new Set<string>();
    const retired = new Set<string>();
    let loaded: Account[] = [];
    for (let id of ids) {
      const current = onlyUnavailable ? this.findById(id) : undefined;
      if (current !== undefined) { loaded.push(current); continue; }
      try {
        const rec = this.storage.loadRecord(id);
        // 旧条目不加载、不解密、不重排，新增账号继续使用完整索引。
        if (!rec || rec.id !== id) continue;
        if (rec.type !== AccountType.MICROSOFT) {
          // 历史离线和第三方身份只用于解释升级，不解密令牌，不搬迁 UUID 或存档。
          if (String(rec.type) === 'legacy' || String(rec.type) === 'mojang') retired.add(id);
          continue;
        }
        if (rec.encrypted) {
          const plaintext = await this.storage.readCredentials(rec, rec.encrypted);
          rec.encrypted = { iv: '', ciphertext: plaintext, tag: '' };
        }
        const account = this.deserializeAccount(rec);
        if (account) loaded.push(account);
      } catch (error) {
        // 客户端不一致、暂态错误和普通损坏仍只重试，不能仅凭未加载状态提供清理入口。
        if (error instanceof MissingStoredKeyError) missing.add(id);
        AppLogger.warn(TAG, '账号暂不可读，保留原记录和索引以便重试', null, LOG_DOMAIN_ACCOUNT);
        deferred.add(id);
      }
    }
    // 读取选中项也可能遭遇 Preferences 故障，成功读完后再一起发布新视图。
    const selected = this.storage.getSelectedId();
    // 重试无关缺钥项时若当前对象和选择都没变，不让浏览器中的复登失效。写入前仍逐字节复核。
    if (!onlyUnavailable || this.selectedId !== selected || loaded.length !== this.accounts.length ||
        loaded.some((item: Account, index: number): boolean => this.accounts[index] !== item)) {
      this.loginSnapshot = undefined;
      this.identityRevision++;
    }
    this.accounts = loaded;
    this.deferredIds = deferred;
    this.missingKeyIds = missing;
    this.retiredIds = retired;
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

  /** 仅在本机计算。已在使用当前客户端的玩家不因其他休眠账号反复收到提醒。 */
  loginMigrationKind(): string {
    if (!this._ready || ProcessPreferences.isGameProcess()) return '';
    const current = this.getSelected();
    if (current instanceof MicrosoftAccount) return current.needsClientMigration() ? 'microsoft' : '';
    if (this.retiredIds.has(this.selectedId) || (!this.selectedId && !this.accounts.length && this.retiredIds.size > 0)) return 'retired';
    if (this.missingKeyIds.has(this.selectedId)) return 'unreadable';
    if (!this.selectedId && this.accounts.length && this.accounts.every((a: Account): boolean =>
      a instanceof MicrosoftAccount && a.needsClientMigration())) return 'choose';
    return '';
  }

  /** 浏览器往返期间可能发生切换或移除。指定复登时绑定当前记录和列表世代。 */
  loginTarget(id: string): MicrosoftLoginTarget {
    const account = this.findById(id);
    if (!this._ready || ProcessPreferences.isGameProcess() || !(account instanceof MicrosoftAccount) ||
      this.selectedId !== id) throw new AccountError('ACCOUNT_CHANGED', '当前玩家已变化，请重新选择账号');
    this.loginSnapshot = this.requireStorage().microsoftSnapshot(id);
    this.identityRevision++;
    return { id: id, username: account.username, revision: this.identityRevision };
  }

  /** 只返回可核验的微软账号，许可由每次启动在线查询。 */
  getSelectedForLaunch(): MicrosoftAccount {
    const account = this.getAvailableSelection();
    if (!account || !(account instanceof MicrosoftAccount) || account.type !== AccountType.MICROSOFT) {
      throw new AccountError('LICENSE_REQUIRED', '请先登录拥有 Minecraft Java 版的微软账户，再启动游戏');
    }
    if (account.requiresSignIn()) throw new AccountError('LOGIN_REQUIRED', '请重新登录微软账号');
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

  /** 只接受已完成 Xbox、游戏所有权和档案核验的新会话。回执给出实际落盘的本机 ID。 */
  async acceptMicrosoftLogin(account: MicrosoftAccount, target?: MicrosoftLoginTarget,
    current?: () => boolean): Promise<string> {
    return this.storeAccount(account, true, target, current);
  }

  /** 用微软返回的玩家 UUID 配对。用户名可变，未绑定目标的重复登录也不能无故新增一行。 */
  private loginMatch(account: MicrosoftAccount, target?: MicrosoftLoginTarget): MicrosoftAccount | undefined {
    const player = account.uuid.replace(/-/g, '').toLowerCase();
    if (target) {
      const requested = this.findById(target.id);
      const original = this.loginSnapshot;
      if (!original || original.id !== target.id || !this.requireStorage().matchesSnapshot(original) ||
          target.revision !== this.identityRevision || this.selectedId !== target.id ||
          !(requested instanceof MicrosoftAccount) || requested.username !== target.username) {
        throw new AccountError('ACCOUNT_CHANGED', '账号已变化，请重新选择后再试');
      }
      if (requested.uuid.replace(/-/g, '').toLowerCase() !== player) {
        throw new AccountError('PLAYER_MISMATCH', '登录的玩家与原账号不同，请使用原微软账号');
      }
      return requested;
    }
    const found = this.accounts.filter((a: Account): boolean => a instanceof MicrosoftAccount &&
      a.uuid.replace(/-/g, '').toLowerCase() === player);
    const selected = found.find((a: Account): boolean => a.id === this.selectedId);
    if (!selected && found.length > 1) throw new AccountError('DUPLICATE_PLAYER', '有多条同玩家记录，请先选择要重新登录的账号');
    const match = selected ?? found[0];
    return match instanceof MicrosoftAccount ? match : undefined;
  }

  private async storeAccount(account: Account, microsoftLogin: boolean, target?: MicrosoftLoginTarget,
    current?: () => boolean): Promise<string> {
    let storedId = '';
    await this.enqueueMutation(async (): Promise<void> => {
      const storage = this.requireStorage();
      if (ProcessPreferences.isGameProcess()) throw new AccountError('READ_ONLY', '请回到启动器登录');
      if (!(account instanceof MicrosoftAccount) || account.type !== AccountType.MICROSOFT || !(await account.isUsable())) {
        throw new AccountError('LICENSE_REQUIRED', '仅支持已授权的微软账户');
      }
      const match = microsoftLogin ? this.loginMatch(account, target) : undefined;
      const pending = match ? account.forExistingPlayer(match) : account;
      if (this.deferredIds.has(pending.id)) throw new AccountError('KEY_UNAVAILABLE', '此账号暂不可读，请稍后重试');
      const snapshot = match ? storage.microsoftSnapshot(match.id) : undefined;
      if (match && (!snapshot || snapshot.player !== pending.uuid.replace(/-/g, '').toLowerCase() ||
        snapshot.selection !== this.selectedId || snapshot.username !== match.username)) {
        throw new AccountError('ACCOUNT_CHANGED', '原记录无法安全更新，已保留，请重新打开账号管理');
      }
      const next = this.accounts.slice();
      const position = next.findIndex((item: Account): boolean => item.id === pending.id);
      if (microsoftLogin && !match && (position >= 0 || storage.hasRecord(pending.id))) {
        throw new AccountError('ACCOUNT_CHANGED', '账号记录已变化，请重试');
      }
      if (position >= 0) next[position] = pending;
      else next.push(pending);
      // 先完成新凭据封装，保持旧 HUKS 密钥和未识别记录不动。保存失败由存储层回滚。
      const record = await this.recordForStorage(pending, microsoftLogin);
      if (current && !current()) throw new AccountError('LOGIN_CANCELLED', '登录已取消');
      if (snapshot) {
        if (!storage.matchesSnapshot(snapshot)) throw new AccountError('ACCOUNT_CHANGED', '登录期间账号已变化，请重试');
        // 复登只更新原位置，不重排或重新序列化完整列表。原选中项也不重写。
        await storage.saveRecordConfirmed(record, undefined, snapshot.selection !== pending.id);
      } else {
        const ids = storage.getAccountIndexEntries();
        if (position < 0 && (ids.includes(pending.id) || (microsoftLogin && storage.hasRecord(pending.id)))) {
          throw new AccountError('ACCOUNT_CHANGED', '已存在同一记录，请重试');
        }
        if (!ids.includes(pending.id)) ids.push(pending.id);
        await storage.saveRecordConfirmed(record, ids, microsoftLogin);
      }
      this.accounts = next;
      if (microsoftLogin) this.selectedId = pending.id;
      this.identityRevision++;
      this.loginSnapshot = undefined;
      storedId = pending.id;
      AppLogger.info(TAG, '账号已安全保存', LOG_DOMAIN_ACCOUNT);
    });
    return storedId;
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
      this.identityRevision++;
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
      this.identityRevision++;
      AppLogger.info(TAG, `select: id=${id || '<none>'}`, LOG_DOMAIN_ACCOUNT);
    });
  }

  // ===== 内部 =====

  /** 把失败与后续写入分离；返回给调用方的 Promise 保留本次真实错误。 */
  private enqueueMutation(operation: () => Promise<void>, reviewing: boolean = false): Promise<void> {
    const pending: Promise<void> = this.mutationTail.then((): Promise<void> => {
      // 包括切换后又切回原账号的情况，之前的确认一律作废。
      if (!reviewing) this.loginReviews.clear();
      return operation();
    });
    this.mutationTail = pending.catch((): void => {});
    return pending;
  }

  /** 不能在未初始化时假装保存成功；UI 显示错误并保留原配置。 */
  private requireStorage(): AccountStorage {
    if (this.storage === null || !this._ready) throw new AccountError('NOT_READY', '账号数据尚未就绪，请稍后重试');
    return this.storage;
  }

  /**
   * 仅在启动器进程核对同一玩家的本地可恢复性，不发起网络刷新。相同显示名或旧内存对象不能证明复登。
   * 凭据仅在已有反序列化边界内使用，校验完成后只保留持久密文的原件快照。
   */
  private async missingLoginReview(id: string): Promise<MissingLoginReview | undefined> {
    if (!this._ready || ProcessPreferences.isGameProcess() || !this.deferredIds.has(id) ||
      !this.missingKeyIds.has(id) || this.findById(id)) return undefined;
    const storage = this.requireStorage();
    const source = storage.microsoftSnapshot(id);
    if (!source || source.selection !== this.selectedId || !(await storage.missingMicrosoftKey(source))) return undefined;
    const same = this.accounts.filter((a: Account): boolean => a.type === AccountType.MICROSOFT &&
      a.id !== id && a.uuid.replace(/-/g, '').toLowerCase() === source.player);
    const peer = same.find((a: Account): boolean => a.id === this.selectedId) ?? same[0];
    let replacement: MicrosoftRecordSnapshot | undefined = undefined;
    if (peer) {
      replacement = storage.microsoftSnapshot(peer.id);
      if (!replacement || replacement.player !== source.player || !(await peer.isUsable())) return undefined;
      const current = storage.loadRecord(peer.id);
      if (!current || !current.encrypted || !storage.matchesSnapshot(replacement)) return undefined;
      const payload = await storage.readCredentials(current, current.encrypted);
      current.encrypted = { iv: '', tag: '', ciphertext: payload };
      const restored = MicrosoftAccount.fromRecord(current);
      if (!restored || !(await restored.isUsable()) || !storage.matchesSnapshot(replacement)) return undefined;
    }
    if (!storage.matchesSnapshot(source)) return undefined;
    return { source: source, replacement: replacement, confirmation: 0 };
  }

  /** 打开面板已先尝试正常恢复。只列出本轮确认缺钥的微软记录；当前旧身份有其他账号时须先手动切换。 */
  async reviewMissingMicrosoftLogins(): Promise<MissingMicrosoftLogin[]> {
    const result: MissingMicrosoftLogin[] = [];
    await this.enqueueMutation(async (): Promise<void> => {
      for (const id of this.missingKeyIds) {
        try {
          const review = await this.missingLoginReview(id);
          if (!review) continue;
          const ids = JSON.parse(review.source.index) as string[];
          const reference = ++this.nextLoginReview;
          this.loginReviews.set(reference, review);
          result.push({ reference: reference, username: review.source.username, signedInAgain: review.replacement !== undefined,
            selectFirst: (review.source.selection || ids[0]) === id && ids.length > 1 });
        } catch (_) { /* 异常记录保留原状，其他账号仍可自行恢复。 */ }
      }
    });
    return result.sort((a: MissingMicrosoftLogin, b: MissingMicrosoftLogin): number =>
      Number(a.selectFirst) - Number(b.selectFirst));
  }

  /** 每次确认前后都以原始字节和原选择重新判断，拒绝迟到回调和同名替换。 */
  private async checkLoginReview(reference: number, current: () => boolean): Promise<MissingLoginReview> {
    const review = this.loginReviews.get(reference);
    if (review && current() && this.selectedId === review.source.selection) {
      const check = await this.missingLoginReview(review.source.id);
      if (check && current() && this.loginReviews.get(reference) === review &&
        check.source.body === review.source.body && check.source.index === review.source.index &&
        check.source.selection === review.source.selection && check.source.selectionStored === review.source.selectionStored &&
        check.replacement?.body === review.replacement?.body) {
        const ids = JSON.parse(check.source.index) as string[];
        if (ids.length === 1 || (check.source.selection || ids[0]) !== check.source.id) return review;
      }
    }
    throw new AccountError('ACCOUNT_CHANGED', '账号状态已变化，请重新核实');
  }

  async prepareMissingMicrosoftRemoval(reference: number, current: () => boolean): Promise<number> {
    let confirmation = 0;
    await this.enqueueMutation(async (): Promise<void> => {
      const review = await this.checkLoginReview(reference, current);
      confirmation = ++this.nextLoginReview;
      review.confirmation = confirmation;
    }, true);
    return confirmation;
  }

  /** 仅消费本机确认区发出的这一次确认。等待密钥查询期间失去页面许可时不触碰任何记录。 */
  async removeMissingMicrosoftLogin(reference: number, confirmation: number, current: () => boolean): Promise<void> {
    await this.enqueueMutation(async (): Promise<void> => {
      const offered = this.loginReviews.get(reference);
      if (!offered || confirmation <= 0 || offered.confirmation !== confirmation) {
        throw new AccountError('ACCOUNT_CHANGED', '请重新确认');
      }
      // 一旦开始消费就撤销旧确认。即使本次查询失败，也不能凭原回调再次移除。
      offered.confirmation = 0;
      const review = await this.checkLoginReview(reference, current);
      const storage = this.requireStorage();
      const id = review.source.id;
      await storage.removeMissingMicrosoftConfirmed(review.source, (): boolean => current() &&
        this.loginReviews.get(reference) === review && this.selectedId === review.source.selection &&
        (!review.replacement || storage.matchesSnapshot(review.replacement)));
      this.deferredIds.delete(id);
      this.identityRevision++;
      this.missingKeyIds.delete(id);
      if (this.selectedId === id) this.selectedId = '';
      this.loginReviews.clear();
    }, true);
  }

  /** 关闭面板或取消时销毁本页的引用，不影响之后打开的面板。 */
  dismissMissingMicrosoftLogin(reference: number): void { this.loginReviews.delete(reference); }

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
