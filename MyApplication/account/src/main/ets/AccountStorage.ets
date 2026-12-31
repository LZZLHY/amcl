/**
 * AccountStorage.ets — 账户持久化
 *
 * 职责：
 *   - 把 AccountRecord 序列化到 preferences（每个账户一个 key）
 *   - 维护 accounts_list（id 数组）和 selected_account_id
 *   - encrypt / decrypt 委派给注入的 CryptoProvider
 *
 * 生产凭据始终使用 HUKS。旧版明文只由启动器在确认加密并保存后恢复；游戏进程只读。
 *
 * 详见 docs/guides/genuine-login-and-account-system-plan.md §9
 *
 * 创建日期：2026-05-09（M1）、M2 Phase B 接入 CryptoProvider
 */

import { ProcessPreferences, LaunchPreferenceStore, decodeStandardBase64, encodeStandardBase64 } from 'commons';
import {
  AccountRecord,
  AccountType,
  EncryptedBlob,
  AccountError,
  ACCOUNT_ERR_INVALID_RECORD,
} from './Account';
import { CryptoProvider, PlaintextCryptoProvider } from './CryptoProvider';
import { HuksAesGcm256Provider, MissingStoredKeyError } from './HuksCryptoProvider';

import { AppLogger } from 'commons';
import { LOG_DOMAIN_ACCOUNT } from 'commons';

const TAG = 'AccountStorage';
const PREF_NAME = 'amcl_accounts';

const KEY_LIST = 'accounts_list';
const KEY_SELECTED = 'selected_account_id';
const KEY_RECORD_PREFIX = 'account_';
const RECORD_KEY_SCOPE = 'record-v1';

// 仅交给账号管理器绑定本轮原件。面板只持有临时编号和本机可见的玩家名。
export interface MicrosoftRecordSnapshot {
  id: string;
  player: string;
  username: string;
  body: string;
  index: string;
  selection: string;
  selectionStored: boolean;
}

const LOGIN_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;

/** 一次账号事务中的键更新；缺失value表示删除，所有键共用一次确认提交。 */
interface ConfirmedAccountPreferenceChange { key: string; value?: string; }
/** 只用于读取缺失状态，不写入Preferences，区分原来为空与原来不存在。 */
const ABSENT_VALUE: string = '\u0000amcl-account-missing\u0000';

// ============================================================
//  AccountStorage（实例化方式）
// ============================================================

export class AccountStorage {
  private pref: LaunchPreferenceStore;
  private crypto: CryptoProvider;

  constructor(context: Context, crypto?: CryptoProvider) {
    this.pref = ProcessPreferences.open(context, PREF_NAME);
    // 密钥服务暂时不可用时，保留记录并中止敏感操作。
    this.crypto = crypto !== undefined ? crypto : new HuksAesGcm256Provider();
  }

  /** 显式注入提供者供宿主测试使用，生产初始化保留同一个 HUKS 实例。 */
  setCryptoProvider(provider: CryptoProvider): void {
    this.crypto = provider;
    AppLogger.info(TAG, `cryptoProvider switched to ${provider.constructor.name}`, LOG_DOMAIN_ACCOUNT);
  }

  /** 测试专用：查看当前 provider 。 */
  getCryptoProvider(): CryptoProvider {
    return this.crypto;
  }

  // ===== 列表 / 选中 =====

  getAccountIds(): string[] {
    // 旧索引中的空项或其他无效项不影响使用可辨认的账号。
    const ids: string[] = [];
    for (const item of this.getAccountIndexEntries()) {
      if (typeof item === 'string' && item.length > 0) ids.push(item);
    }
    return ids;
  }

  /** 增删只改指定 ID，原样带回未识别项，无法读取整份索引时停止写入。 */
  getAccountIndexEntries(): Object[] {
    let raw = '';
    try {
      raw = this.pref.getSync(KEY_LIST, '') as string;
    } catch (e) {
      AppLogger.warn(TAG, 'getAccountIds: pref.getSync failed', e as Object, LOG_DOMAIN_ACCOUNT);
      throw new AccountError('STORAGE', '账号索引暂不可读，请重试');
    }
    if (!raw || raw.length === 0) {
      return [];
    }
    try {
      const arr = JSON.parse(raw) as Object[];
      if (!Array.isArray(arr)) throw new Error('无效的账号索引');
      return arr;
    } catch (e) {
      AppLogger.warn(TAG, '账号索引格式无效，保留原值', null, LOG_DOMAIN_ACCOUNT);
      throw new AccountError('STORAGE', '账号索引暂不可读，请重试');
    }
  }

  setAccountIds(ids: string[]): void {
    try {
      this.pref.putSync(KEY_LIST, JSON.stringify(ids));
      this.pref.flush();
    } catch (e) {
      AppLogger.warn(TAG, 'setAccountIds failed', e as Object, LOG_DOMAIN_ACCOUNT);
    }
  }

  getSelectedId(): string {
    try {
      return this.pref.getSync(KEY_SELECTED, '') as string;
    } catch (e) {
      AppLogger.warn(TAG, 'getSelectedId failed', e as Object, LOG_DOMAIN_ACCOUNT);
      throw new AccountError('STORAGE', '当前账号选择暂不可读，请重试');
    }
  }

  setSelectedId(id: string): void {
    try {
      this.pref.putSync(KEY_SELECTED, id);
      this.pref.flush();
    } catch (e) {
      AppLogger.warn(TAG, 'setSelectedId failed', e as Object, LOG_DOMAIN_ACCOUNT);
    }
  }

  // ===== 单个账户记录 =====

  /** 防止新授权在索引尚未恢复时覆盖孤立记录，包含暂时无法解析的旧字节。 */
  hasRecord(id: string): boolean {
    return this.pref.getSync(KEY_RECORD_PREFIX + id, ABSENT_VALUE) !== ABSENT_VALUE;
  }

  loadRecord(id: string): AccountRecord | null {
    if (!id || id.length === 0) {
      return null;
    }
    let raw = '';
    try {
      raw = this.pref.getSync(KEY_RECORD_PREFIX + id, '') as string;
    } catch (e) {
      AppLogger.warn(TAG, `loadRecord ${id}: pref.getSync failed`, e as Object, LOG_DOMAIN_ACCOUNT);
      throw new AccountError('STORAGE', '账号记录暂不可读，请重试');
    }
    if (!raw || raw.length === 0) {
      return null;
    }
    try {
      let rec = JSON.parse(raw) as AccountRecord;
      if (!rec || typeof rec.id !== 'string' || rec.id !== id) {
        AppLogger.warn(TAG, `loadRecord ${id}: id mismatch or invalid`, null, LOG_DOMAIN_ACCOUNT);
        return null;
      }
      return rec;
    } catch (e) {
      AppLogger.warn(TAG, `loadRecord ${id}: parse failed`, e as Object, LOG_DOMAIN_ACCOUNT);
      return null;
    }
  }

  saveRecord(rec: AccountRecord): void {
    if (!rec || !rec.id || rec.id.length === 0) {
      throw new AccountError(ACCOUNT_ERR_INVALID_RECORD, 'AccountRecord 缺少 id');
    }
    try {
      this.pref.putSync(KEY_RECORD_PREFIX + rec.id, JSON.stringify(rec));
      this.pref.flush();
    } catch (e) {
      AppLogger.warn(TAG, `saveRecord ${rec.id} failed`, e as Object, LOG_DOMAIN_ACCOUNT);
    }
  }

  /**
   * 确认单个账号及可选列表索引已持久提交。
   *
   * 名称/外观编辑必须等 flush 成功后才能发布新内存实例；添加账号将记录和索引放
   * 在同一份 Preferences 提交，避免文件已导入却显示保存成功的假象。失败时恢复
   * 旧缓存，并尽力持久恢复；恢复失败单独记警告，原始失败始终上抛供界面保留草稿。
   * 游戏进程的只读快照会拒绝 put，调用方不得在 child 路径调用此方法。
   */
  async saveRecordConfirmed(rec: AccountRecord, accountIds?: Object[], selectRecord: boolean = false): Promise<void> {
    if (!rec || !rec.id || rec.id.length === 0) {
      throw new AccountError(ACCOUNT_ERR_INVALID_RECORD, 'AccountRecord 缺少 id');
    }
    const changes: ConfirmedAccountPreferenceChange[] = [{ key: KEY_RECORD_PREFIX + rec.id, value: JSON.stringify(rec) }];
    if (accountIds !== undefined) changes.push({ key: KEY_LIST, value: JSON.stringify(accountIds) });
    // 正版登录只在新凭据及索引一并落盘时选中它；写入失败沿用同一事务的回滚。
    if (selectRecord) changes.push({ key: KEY_SELECTED, value: rec.id });
    await this.commitConfirmed(changes);
  }

  /** 删除记录、列表及选中态一次确认，防止新增/删除交错使旧账号复活。 */
  async removeRecordConfirmed(id: string, accountIds: Object[], selectedId: string): Promise<void> {
    const record = this.loadRecord(id);
    const ownedKey = record?.encrypted?.keyScope === RECORD_KEY_SCOPE ? this.recordCipher(id) : undefined;
    await this.commitConfirmed([{ key: KEY_RECORD_PREFIX + id },
      { key: KEY_LIST, value: JSON.stringify(accountIds) }, { key: KEY_SELECTED, value: selectedId }]);
    if (ownedKey !== undefined) await ownedKey.retireLoginRecordKey();
  }

  /** 旧记录只允许本项目已知的两种密钥范围与规范的加密封装，损坏数据不能转成清理许可。 */
  private validSealedField(text: string, min: number, max: number): boolean {
    if (typeof text !== 'string' || text.length > 90 * 1024) return false;
    const bytes = decodeStandardBase64(text);
    return bytes.length >= min && bytes.length <= max && encodeStandardBase64(bytes) === text;
  }

  /** 读取不会触发明文迁移。只接受唯一索引、标准记录 ID 和可辨认的微软玩家身份。 */
  microsoftSnapshot(id: string): MicrosoftRecordSnapshot | undefined {
    if (ProcessPreferences.isGameProcess() || !(this.crypto instanceof HuksAesGcm256Provider) || !LOGIN_ID.test(id)) return undefined;
    const index = this.pref.getSync(KEY_LIST, '') as string;
    const selected = this.pref.getSync(KEY_SELECTED, ABSENT_VALUE) as string;
    const selection = selected === ABSENT_VALUE ? '' : selected;
    const body = this.pref.getSync(KEY_RECORD_PREFIX + id, '') as string;
    if (typeof body !== 'string' || !body || typeof index !== 'string' || !index || typeof selection !== 'string') return undefined;
    const ids = JSON.parse(index) as string[];
    if (!Array.isArray(ids) || !ids.includes(id) || ids.some((key: string): boolean => typeof key !== 'string' || !key) ||
      new Set<string>(ids).size !== ids.length || (selection.length > 0 && !ids.includes(selection))) return undefined;
    const record = JSON.parse(body) as AccountRecord;
    // 公开版只认识下列微软记录字段。带有历史扩展或未知字段时保留原件，不签发移除确认。
    const fields: string[] = ['version','id','type','username','uuid','createdAt','encrypted',
      'skinUrl','skinVariant','capeUrl','capeAlias','ownedCapes'];
    if (!record || Object.keys(record).some((name: string): boolean => !fields.includes(name)) || record.version !== 1 || record.id !== id || record.type !== AccountType.MICROSOFT ||
      typeof record.username !== 'string' || !/^[A-Za-z0-9_]{1,16}$/.test(record.username) ||
      typeof record.uuid !== 'string' || !/^([0-9a-f]{32}|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$/i.test(record.uuid) ||
      /^0+$/.test(record.uuid.replace(/-/g, '')) || !Number.isSafeInteger(record.createdAt) || record.createdAt <= 0) return undefined;
    const sealed = record.encrypted;
    if (!sealed || (sealed.keyScope !== undefined && sealed.keyScope !== RECORD_KEY_SCOPE) ||
      !this.validSealedField(sealed.iv, 12, 12) || !this.validSealedField(sealed.tag, 16, 16) ||
      !this.validSealedField(sealed.ciphertext, 1, 64 * 1024)) return undefined;
    return { id: id, player: record.uuid.replace(/-/g, '').toLowerCase(), username: record.username,
      body: body, index: index, selection: selection, selectionStored: selected !== ABSENT_VALUE };
  }

  /** 只读复核原始字节、索引和选择，不把重新序列化后看似相同的另一份记录当作原件。 */
  matchesSnapshot(saved: MicrosoftRecordSnapshot): boolean {
    return !ProcessPreferences.isGameProcess() && this.pref.getSync(KEY_LIST, '') === saved.index &&
      this.pref.getSync(KEY_SELECTED, ABSENT_VALUE) === (saved.selectionStored ? saved.selection : ABSENT_VALUE) &&
      this.pref.getSync(KEY_RECORD_PREFIX + saved.id, '') === saved.body;
  }

  /**
   * 第一次明确查不到密钥后再走真实解密入口。该入口会独立重查，只有专门的缺钥错误才允许继续。
   * 既不调用允许生成密钥的 isAvailable，也不把权限、服务、格式、认证错误解释为密钥缺失。
   */
  async missingMicrosoftKey(saved: MicrosoftRecordSnapshot): Promise<boolean> {
    if (!this.matchesSnapshot(saved) || !(this.crypto instanceof HuksAesGcm256Provider)) return false;
    const record = JSON.parse(saved.body) as AccountRecord;
    const sealed = record.encrypted;
    if (!sealed || (sealed.keyScope !== undefined && sealed.keyScope !== RECORD_KEY_SCOPE)) return false;
    // 固定使用原账号域；禁止由存储内容或测试注入的其他域决定查询的主密钥。
    const cipher = sealed.keyScope === RECORD_KEY_SCOPE ? this.recordCipher(saved.id) : new HuksAesGcm256Provider();
    if (await cipher.hasExistingKey() !== false) return false;
    try {
      await cipher.decrypt(sealed);
      return false;
    } catch (error) {
      return error instanceof MissingStoredKeyError && this.matchesSnapshot(saved);
    }
  }

  /** 仅在管理器的串行队列中使用。保留其他键和值，不注销任何系统密钥。 */
  async removeMissingMicrosoftConfirmed(saved: MicrosoftRecordSnapshot, current: () => boolean): Promise<void> {
    const actual = this.microsoftSnapshot(saved.id);
    if (!actual || !this.matchesSnapshot(saved) ||
      !current() || !(await this.missingMicrosoftKey(actual)) || !current() || !this.matchesSnapshot(actual)) {
      throw new AccountError('ACCOUNT_CHANGED', '账号状态已变化，请重新打开账号管理');
    }
    const ids = JSON.parse(actual.index) as string[];
    if ((actual.selection || ids[0]) === saved.id && ids.length > 1) {
      throw new AccountError('ACCOUNT_CHANGED', '请先选择可用账号');
    }
    const changes: ConfirmedAccountPreferenceChange[] = [
      { key: KEY_RECORD_PREFIX + saved.id },
      { key: KEY_LIST, value: JSON.stringify(ids.filter((item: string): boolean => item !== saved.id)) }
    ];
    if (actual.selection === saved.id) changes.push({ key: KEY_SELECTED, value: '' });
    await this.commitConfirmed(changes);
  }

  /** 切换账号同样进入Manager写队列，避免失败回滚或删除覆盖用户的新选中态。 */
  async setSelectedIdConfirmed(id: string): Promise<void> {
    await this.commitConfirmed([{ key: KEY_SELECTED, value: id }]);
  }

  /** 确认事务共用的提交/精确缓存回滚；调用者保证同一个Manager内写操作串行。 */
  private async commitConfirmed(changes: ConfirmedAccountPreferenceChange[]): Promise<void> {
    const previous: ConfirmedAccountPreferenceChange[] = changes.map((change: ConfirmedAccountPreferenceChange): ConfirmedAccountPreferenceChange => {
      const value: string = this.pref.getSync(change.key, ABSENT_VALUE) as string;
      return value === ABSENT_VALUE ? { key: change.key } : { key: change.key, value: value };
    });
    try {
      for (const change of changes) {
        if (change.value === undefined) this.pref.deleteSync(change.key);
        else this.pref.putSync(change.key, change.value);
      }
      await this.pref.flush();
    } catch (error) {
      try {
        for (const change of previous) {
          if (change.value === undefined) this.pref.deleteSync(change.key);
          else this.pref.putSync(change.key, change.value);
        }
        await this.pref.flush();
      } catch (rollbackError) {
        AppLogger.warn(TAG, '账号保存失败后恢复原记录失败', rollbackError as Object, LOG_DOMAIN_ACCOUNT);
      }
      AppLogger.warn(TAG, '账号持久提交失败，保留原内存状态', error as Object, LOG_DOMAIN_ACCOUNT);
      throw new AccountError('STORAGE', '账号保存失败，请重试；原账号设置未在界面中替换');
    }
  }

  removeRecord(id: string): void {
    if (!id || id.length === 0) return;
    try {
      this.pref.deleteSync(KEY_RECORD_PREFIX + id);
      this.pref.flush();
    } catch (e) {
      AppLogger.warn(TAG, `removeRecord ${id} failed`, e as Object, LOG_DOMAIN_ACCOUNT);
    }
  }

  // ===== 加解密接口（委派 CryptoProvider） =====

  /** 新授权用的密钥与旧主密钥隔离；别名只由启动器生成的账号 UUID 推导，磁盘不能指定任意别名。 */
  private recordCipher(id: string): HuksAesGcm256Provider {
    if (!(this.crypto instanceof HuksAesGcm256Provider) ||
      !LOGIN_ID.test(id)) {
      throw new AccountError(ACCOUNT_ERR_INVALID_RECORD, '独立凭据记录的身份无效');
    }
    return new HuksAesGcm256Provider('amcl_account_login_' + id.replace(/-/g, ''));
  }

  /** 覆写或刷新既有记录只能用它已经绑定的密钥。创建独立密钥只发生在新的微软交互授权完成后。 */
  private async sealForRecord(id: string, plaintext: string, allowCreate: boolean): Promise<EncryptedBlob> {
    const sealed = await this.recordCipher(id).encrypt(plaintext, allowCreate);
    sealed.keyScope = RECORD_KEY_SCOPE;
    return sealed;
  }

  /** 有历史密文时禁止重新生成原主密钥；查询失败和明确缺失分开处理。 */
  async encrypt(plaintext: string, recordId: string = '', newMicrosoftLogin: boolean = false): Promise<EncryptedBlob> {
    try {
      const previous = recordId ? this.loadRecord(recordId) : null;
      if (previous?.encrypted?.keyScope !== undefined) {
        if (previous.encrypted.keyScope !== RECORD_KEY_SCOPE) throw new AccountError(ACCOUNT_ERR_INVALID_RECORD, '未知凭据密钥范围');
        return await this.sealForRecord(recordId, plaintext, false);
      }
      // 已有密钥时直接使用。仅在可能生成新密钥时核对旧记录，避免每次刷新都遍历所有账号。
      if (this.crypto instanceof HuksAesGcm256Provider && await this.crypto.hasExistingKey()) {
        return await this.crypto.encrypt(plaintext, false);
      }
      const canCreate = this.getAccountIds().every((id: string): boolean => {
        const record = this.loadRecord(id);
        // 旧索引可留有已不存在的记录。缺键没有密文可丢，已有但读不清的字节仍保护旧密钥。
        if (record === null) return this.pref.getSync(KEY_RECORD_PREFIX + id, ABSENT_VALUE) === ABSENT_VALUE;
        return !record.encrypted || this.isLegacyPlaintext(record.encrypted);
      });
      if (!canCreate && newMicrosoftLogin && this.crypto instanceof HuksAesGcm256Provider &&
        this.pref.getSync(KEY_RECORD_PREFIX + recordId, ABSENT_VALUE) === ABSENT_VALUE &&
        !this.getAccountIndexEntries().includes(recordId)) {
        // 此时 hasExistingKey 已明确返回 false。旧主密钥及旧密文保持可独立恢复；
        // 新的微软/Xbox/Minecraft 授权结果不应因另一个不可读记录而无法保存。
        return await this.sealForRecord(recordId, plaintext, true);
      }
      return await this.crypto.encrypt(plaintext, canCreate);
    }
    catch (error) {
      if (error instanceof AccountError) throw error;
      throw new AccountError('KEY_UNAVAILABLE', '系统密钥暂不可用，账号凭据未保存，请重试');
    }
  }

  /** 只识别原明文提供者明确写出的格式；坏密文不能降级为明文解析。 */
  private isLegacyPlaintext(blob: EncryptedBlob): boolean {
    return blob.iv === PlaintextCryptoProvider.MARKER_IV && blob.tag === '';
  }

  /** 旧记录只在启动器确认迁移成功后交付给账号对象。失败由索引持有者保留并重试。 */
  async readCredentials(record: AccountRecord, blob: EncryptedBlob): Promise<string> {
    if (blob.keyScope !== undefined) {
      if (blob.keyScope !== RECORD_KEY_SCOPE) throw new AccountError(ACCOUNT_ERR_INVALID_RECORD, '未知凭据密钥范围');
      return await this.recordCipher(record.id).decrypt(blob);
    }
    if (!this.isLegacyPlaintext(blob)) return await this.decrypt(blob);
    if (ProcessPreferences.isGameProcess()) throw new AccountError('READ_ONLY', '请先回启动器恢复旧账号');
    record.encrypted = await this.encrypt(blob.ciphertext);
    await this.saveRecordConfirmed(record);
    return blob.ciphertext;
  }

  /** EncryptedBlob → 明文。失败（tag 校验不过 / 密钥丢失）招错。 */
  async decrypt(blob: EncryptedBlob): Promise<string> {
    return this.crypto.decrypt(blob);
  }
}
