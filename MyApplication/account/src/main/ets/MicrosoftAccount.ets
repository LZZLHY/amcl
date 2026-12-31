/**
 * 设备授权登录后，Microsoft、Xbox、Java 版游戏许可和官方档案必须指向同一玩家。
 * 账户持久化由 AccountManager 加密提交。已有凭据只能辅助换取令牌，不能代替本次游戏的在线核验。
 */
import {
  Account,
  AccountType,
  AccountRecord,
  AccountCape,
  AccountCapeRecord,
  AccountError,
  ACCOUNT_ERR_NETWORK,
  ACCOUNT_ERR_TOKEN_EXPIRED,
  ACCOUNT_ERR_INVALID_CAPE,
  ACCOUNT_ERR_NOT_PREMIUM,
  ACCOUNT_ERR_UNKNOWN,
  EncryptedBlob,
  ProfileFieldSink,
} from './Account';
import { HttpClient, RealHttpClient } from './microsoft/HttpClient';
import { MicrosoftOAuth, MsaTokenSet, OAuthError } from './microsoft/MicrosoftOAuth';
import { XboxLiveAuth, XblTokenResult } from './microsoft/XboxLiveAuth';
import {
  MinecraftProfileApi,
  McBearerToken,
  McProfile,
  OwnedCape,
  MinecraftAuthError,
} from './microsoft/MinecraftProfileApi';

import { AppLogger } from 'commons';
import { LOG_DOMAIN_ACCOUNT, MSA_CLIENT_ID } from 'commons';

const TAG = 'MicrosoftAccount';

// 提前 60s 过期，避免在边界请求时刚好踩到真过期
const REFRESH_MARGIN_MS = 60 * 1000;

// ============================================================
//  依赖注入
// ============================================================

/** MicrosoftAccount 用到的三个网络层服务。测试时可注入 fake，生产用 default。 */
export interface MicrosoftAccountDeps {
  oauth: MicrosoftOAuth;
  xbl: XboxLiveAuth;
  mc: MinecraftProfileApi;
}

/** 用 RealHttpClient 构造一组默认 deps（生产路径）。 */
export function defaultMicrosoftDeps(): MicrosoftAccountDeps {
  let http: HttpClient = new RealHttpClient();
  return {
    oauth: new MicrosoftOAuth(http),
    xbl: new XboxLiveAuth(http),
    mc: new MinecraftProfileApi(http),
  };
}

// ============================================================
//  序列化 schema（packed into AccountRecord.encrypted.ciphertext）
// ============================================================

/**
 * 解密后存的敏感字段。注意：skin/cape 不在此负载中——他们是
 * Mojang CDN 上的公开 URL，加密仅浪费 CPU，以明文在 AccountRecord 上存。
 */
interface MsaSensitivePayload {
  // 凭据绑定签发应用，旧客户端的授权不能转交新客户端。
  clientId?: string;
  refreshToken: string;
  mcAccessToken: string;
  mcExpiresAt: number;
}

// ============================================================
//  MicrosoftAccount
// ============================================================

export class MicrosoftAccount implements Account {
  readonly id: string;
  readonly type: AccountType = AccountType.MICROSOFT;
  readonly username: string;
  readonly uuid: string;
  readonly createdAt: number;

  private deps: MicrosoftAccountDeps;
  private refreshToken: string;
  private mcAccessToken: string;
  private mcExpiresAt: number;
  // 旧客户端必须本人复登。刷新被微软明确撤销时也提供相同入口，网络波动不作失效处理。
  private authorizationRevoked: boolean = false;
  private launchEpoch: number = 0;
  private verifiedEpoch: number = 0;
  private verifiedUntil: number = 0;

  // M2.5 皮肤 / 披风快照。仅 UI 展示用，不影响 launchProfile 注入。
  // 仅从官方档案同步，不接受导入的披风。
  private skinUrl: string | null = null;
  private skinVariant: string | null = null;
  private capeUrl: string | null = null;
  private capeAlias: string | null = null;
  /**
   * M2.6：玩家拥有的披风快照（含 active）。在 refresh() / setActiveCape() 时同步。
   * 没有披风的玩家永远 [].
   */
  private ownedCapes: AccountCape[] = [];

  private constructor(
    id: string,
    username: string,
    uuid: string,
    createdAt: number,
    refreshToken: string,
    mcAccessToken: string,
    mcExpiresAt: number,
    deps: MicrosoftAccountDeps,
    skinUrl: string | null,
    skinVariant: string | null,
    capeUrl: string | null,
    capeAlias: string | null,
    ownedCapes: AccountCape[],
  ) {
    this.id = id;
    this.username = username;
    this.uuid = uuid;
    this.createdAt = createdAt;
    this.refreshToken = refreshToken;
    this.mcAccessToken = mcAccessToken;
    this.mcExpiresAt = mcExpiresAt;
    this.deps = deps;
    this.skinUrl = skinUrl;
    this.skinVariant = skinVariant;
    this.capeUrl = capeUrl;
    this.capeAlias = capeAlias;
    this.ownedCapes = ownedCapes;
  }

  /**
   * 互动登录完成时调用（OAuth → XBL → XSTS → MC bearer → profile 全部跑完）。
   * UI 在完成 5 步链路后用本方法构造 MicrosoftAccount 并交给 AccountManager.add。
   */
  static fromInteractiveLogin(args: InteractiveLoginArgs, deps?: MicrosoftAccountDeps): MicrosoftAccount {
    let d: MicrosoftAccountDeps = deps !== undefined ? deps : defaultMicrosoftDeps();
    return new MicrosoftAccount(
      args.id,
      args.username,
      args.uuid,
      args.createdAt,
      args.refreshToken,
      args.mcAccessToken,
      args.mcExpiresAt,
      d,
      args.skinUrl !== undefined ? args.skinUrl : null,
      args.skinVariant !== undefined ? args.skinVariant : null,
      args.capeUrl !== undefined ? args.capeUrl : null,
      args.capeAlias !== undefined ? args.capeAlias : null,
      args.ownedCapes !== undefined ? args.ownedCapes.slice() : [],
    );
  }

  /**
   * 从持久化记录恢复。AccountManager.deserialize 调用。
   * 解析 `record.encrypted.ciphertext` 为 MsaSensitivePayload JSON。
   *
   * Phase A（明文 JSON）：直接 JSON.parse。
   * Phase B：会先 await AccountStorage.decrypt(record.encrypted)，再 JSON.parse。
   */
  static fromRecord(record: AccountRecord, deps?: MicrosoftAccountDeps): MicrosoftAccount | null {
    if (record.type !== AccountType.MICROSOFT) {
      AppLogger.warn(TAG, `fromRecord: type mismatch (got ${record.type})`, null, LOG_DOMAIN_ACCOUNT);
      return null;
    }
    if (!record.id || !record.username || !record.uuid || !record.encrypted || !record.encrypted.ciphertext) {
      AppLogger.warn(TAG, `fromRecord: id=${record.id} missing encrypted payload`, null, LOG_DOMAIN_ACCOUNT);
      return null;
    }
    let payload: MsaSensitivePayload | null = null;
    try {
      payload = JSON.parse(record.encrypted.ciphertext) as MsaSensitivePayload;
    } catch (_) {
      // JSON 解析异常可能包含部分明文，不能连同异常对象写入日志。
      AppLogger.warn(TAG, '微软凭据格式无效，已保留原记录', null, LOG_DOMAIN_ACCOUNT);
      return null;
    }
    if (!payload || typeof payload.refreshToken !== 'string' || payload.refreshToken.length === 0) {
      AppLogger.warn(TAG, `fromRecord: id=${record.id} payload missing refreshToken`, null, LOG_DOMAIN_ACCOUNT);
      return null;
    }
    const sameClient: boolean = payload.clientId === MSA_CLIENT_ID;
    let d: MicrosoftAccountDeps = deps !== undefined ? deps : defaultMicrosoftDeps();
    return new MicrosoftAccount(
      record.id,
      record.username,
      record.uuid,
      record.createdAt,
      payload.clientId === MSA_CLIENT_ID ? payload.refreshToken : '',
      payload.clientId === MSA_CLIENT_ID && typeof payload.mcAccessToken === 'string' ? payload.mcAccessToken : '',
      typeof payload.mcExpiresAt === 'number' ? payload.mcExpiresAt : 0,
      d,
      sameClient && typeof record.skinUrl === 'string' ? record.skinUrl : null,
      sameClient && typeof record.skinVariant === 'string' ? record.skinVariant : null,
      sameClient && typeof record.capeUrl === 'string' ? record.capeUrl : null,
      sameClient && typeof record.capeAlias === 'string' ? record.capeAlias : null,
      // 老记录（< M2.6）没 ownedCapes 字段 → 默认 []，下次 refresh() 会重新拉
      sameClient && Array.isArray(record.ownedCapes) ? record.ownedCapes.slice() : [],
    );
  }

  /** 只继承原列表位置和创建时间，身份、令牌、外观始终取自这次已验证的微软档案。 */
  forExistingPlayer(original: MicrosoftAccount): MicrosoftAccount {
    if (this.requiresSignIn() || original.uuid.replace(/-/g, '').toLowerCase() !== this.uuid.replace(/-/g, '').toLowerCase()) {
      throw new AccountError('PLAYER_MISMATCH', '登录的玩家与原账号不同，请使用原微软账号');
    }
    return new MicrosoftAccount(original.id, this.username, this.uuid, original.createdAt, this.refreshToken,
      this.mcAccessToken, this.mcExpiresAt, this.deps, this.skinUrl, this.skinVariant, this.capeUrl,
      this.capeAlias, this.ownedCapes.slice());
  }

  // ===== Account 接口实现 =====

  async getAccessToken(): Promise<string> {
    if (this.isMcTokenFresh()) {
      return this.mcAccessToken;
    }
    await this.refresh();
    return this.mcAccessToken;
  }

  /**
   * 完整刷新链路：refresh MS → XBL → XSTS → MC bearer。
   * 使用新令牌核验许可和同一玩家的官方档案，再一次性发布新的会话。
   * 失败抛错（OAuthError / XboxAuthError / MinecraftAuthError），调用方按 code 翻译 UI。
   */
  async refresh(): Promise<void> {
    if (this.isMcTokenFresh()) {
      // 每次启动由 verifyForLaunch 对仍然有效的令牌另做在线许可核验。
      return;
    }
    this.verifiedEpoch = 0;
    if (this.requiresSignIn()) {
      throw new AccountError(ACCOUNT_ERR_TOKEN_EXPIRED, '请重新登录微软账户');
    }
    AppLogger.info(TAG, `refresh start: id=${this.id}`, LOG_DOMAIN_ACCOUNT);

    // 1. refresh MS access_token
    let msa: MsaTokenSet;
    try {
      msa = await this.deps.oauth.refreshAccessToken(this.refreshToken);
    } catch (error) {
      if (error instanceof OAuthError && error.code === 'invalid_grant') {
        this.authorizationRevoked = true;
        throw new AccountError(ACCOUNT_ERR_TOKEN_EXPIRED, '授权已失效，请重新登录微软账户');
      }
      throw error as Error;
    }
    // MSA 通常下发新 refresh_token，无条件写回（旧的可能立即失效）
    if (msa.refreshToken && msa.refreshToken.length > 0) {
      this.refreshToken = msa.refreshToken;
    }

    // 2. XBL
    let xbl: XblTokenResult = await this.deps.xbl.authenticateXbl(msa.accessToken);

    // 3. XSTS
    let xsts: XblTokenResult = await this.deps.xbl.authorizeXsts(xbl.token);

    // 4. MC bearer
    let mc: McBearerToken = await this.deps.mc.loginWithXbox(xsts.uhs, xsts.token);

    const profile = await this.deps.mc.verifiedPlayer(mc.accessToken);
    this.requireSamePlayer(profile);
    this.verifiedEpoch = 0;
    this.mcAccessToken = mc.accessToken;
    this.mcExpiresAt = mc.expiresAt;
    this.applyProfile(profile);
  }

  /** 禁止令牌、玩家和本地档案交叉使用。改名后须重新授权以更新本地身份。 */
  private requireSamePlayer(profile: McProfile): void {
    if (profile.uuid.replace(/-/g, '').toLowerCase() !== this.uuid.replace(/-/g, '').toLowerCase() ||
      profile.username !== this.username) {
      this.authorizationRevoked = true;
      throw new AccountError('ACCOUNT_CHANGED', '玩家信息已变化，请重新登录微软账户');
    }
  }

  /** 缓存令牌仍要在线核对游戏资格；换取新令牌时由 refresh 完成同一检查。 */
  async verifyForLaunch(): Promise<number> {
    const epoch = ++this.launchEpoch;
    this.verifiedEpoch = 0;
    if (this.isMcTokenFresh()) {
      const previous = this.mcAccessToken;
      const current = await this.deps.mc.verifiedPlayer(previous);
      if (previous !== this.mcAccessToken) throw new AccountError('ACCOUNT_CHANGED', '登录状态已变化，请重试');
      this.requireSamePlayer(current);
      this.applyProfile(current);
    } else {
      await this.refresh();
    }
    if (epoch !== this.launchEpoch || !this.isMcTokenFresh()) {
      throw new AccountError(ACCOUNT_ERR_TOKEN_EXPIRED, '登录已过期，请重新验证');
    }
    this.verifiedEpoch = epoch;
    this.verifiedUntil = Date.now() + 120000;
    return epoch;
  }

  /** JVM 派发前一次性消费，不把临时准入结果写入本地。 */
  consumeLaunch(epoch: number): void {
    if (epoch <= 0 || epoch !== this.verifiedEpoch || epoch !== this.launchEpoch ||
      Date.now() >= this.verifiedUntil || !this.isMcTokenFresh()) {
      throw new AccountError('LICENSE_REQUIRED', '本次启动验证已失效，请重新启动游戏');
    }
    this.verifiedEpoch = 0;
  }

  /**
   * 用一份新的 McProfile 覆盖本地皮肤/披风快照。refresh / setActiveCape /
   * removeActiveCape 都共用这个 helper，避免散落的 5 行 setter 重复。
   *
   * 不持久化 —— 持久化由 AccountManager 在调用方 setActiveCape 完成时统一触发。
   */
  private applyProfile(profile: McProfile): void {
    this.skinUrl = profile.skin ? profile.skin.url : null;
    this.skinVariant = profile.skin ? profile.skin.variant : null;
    this.capeUrl = profile.cape ? profile.cape.url : null;
    this.capeAlias = profile.cape ? profile.cape.alias : null;
    // OwnedCape 与 AccountCape 字段同构 —— 直接 cast，避免无意义的 map 拷贝
    this.ownedCapes = profile.ownedCapes.slice() as AccountCape[];
  }

  fillProfile(sink: ProfileFieldSink): void {
    sink.setUsername(this.username);
    sink.setUuid(this.uuid);
    sink.setAccessToken(this.mcAccessToken);
    sink.setUserType('msa');
  }

  serialize(): AccountRecord {
    let payload: MsaSensitivePayload = {
      clientId: MSA_CLIENT_ID,
      refreshToken: this.refreshToken,
      mcAccessToken: this.mcAccessToken,
      mcExpiresAt: this.mcExpiresAt,
    };
    let payloadJson = JSON.stringify(payload);
    // 中间对象必须交由 AccountManager 加密后提交，不能直接写入偏好。
    let encrypted: EncryptedBlob = {
      iv: '',
      ciphertext: payloadJson,
      tag: '',
    };
    let rec: AccountRecord = {
      version: 1,
      id: this.id,
      type: this.type,
      username: this.username,
      uuid: this.uuid,
      createdAt: this.createdAt,
      encrypted: encrypted,
    };
    // 皮肤 / 披风：明文存（公开 URL）。不设空字段避免 JSON 隐式序列化为 null。
    if (this.skinUrl) rec.skinUrl = this.skinUrl;
    if (this.skinVariant) rec.skinVariant = this.skinVariant;
    if (this.capeUrl) rec.capeUrl = this.capeUrl;
    if (this.capeAlias) rec.capeAlias = this.capeAlias;
    // ownedCapes 同构于 AccountCapeRecord，slice 一次防止外部拿到内部数组改坏
    if (this.ownedCapes.length > 0) {
      rec.ownedCapes = this.ownedCapes.slice() as AccountCapeRecord[];
    }
    return rec;
  }

  /** 用于本地显示旧版需要重新登录的状态，仍不能代替实际许可验证。 */
  requiresSignIn(): boolean { return this.authorizationRevoked || this.refreshToken.trim().length === 0; }

  /** 升级提醒只针对旧注册。凭据在当前客户端撤销时通过账号管理就地修复。 */
  needsClientMigration(): boolean { return this.refreshToken.length === 0; }

  async isUsable(): Promise<boolean> {
    // refresh_token 非空就视为可用：即使 mcAccessToken 过期，refresh() 能恢复
    return !this.requiresSignIn();
  }

  getDisplayName(): string {
    return this.username;
  }

  getSkinUrl(): string | null { return this.skinUrl; }
  getSkinVariant(): string | null { return this.skinVariant; }
  getCapeUrl(): string | null { return this.capeUrl; }
  getCapeAlias(): string | null { return this.capeAlias; }

  getOwnedCapes(): AccountCape[] {
    // slice 防止 UI 直接改这份内部状态（@State 持有时尤其要紧）
    return this.ownedCapes.slice();
  }

  /**
   * 切换 active cape。capeId === null → 取消佩戴。
   *
   * 流程：
   *   1. 确保 token 新鲜（自动 refresh，避免 401 单步重试）
   *   2. 调 PUT /capes/active 或 DELETE /capes/active
   *   3. Mojang 返回新 profile → applyProfile 把 active cape + ownedCapes 同步本地
   *
   * 错误转义：
   *   - 401 token_expired → AccountError(TOKEN_EXPIRED)
   *   - 400 invalid_response → AccountError(INVALID_CAPE)
   *   - 网络 → AccountError(NETWORK)
   *   - 其他 → AccountError(UNKNOWN)
   *
   * 持久化由调用方（AccountManager.persistOne）在成功后统一触发，本方法只刷内存。
   */
  async setActiveCape(capeId: string | null): Promise<void> {
    // 触发自动 refresh（getAccessToken 内部判断 expired），保证 PUT 用的是新鲜 token
    let token = await this.getAccessToken();
    // 只接受同一账户官方实时档案中已拥有的披风，禁止自行传入第三方 ID。
    if (capeId !== null) {
      const current = await this.deps.mc.verifiedPlayer(token);
      this.requireSamePlayer(current);
      if (!capeId || !current.ownedCapes.some((cape: OwnedCape): boolean => cape.id === capeId)) {
        throw new AccountError(ACCOUNT_ERR_INVALID_CAPE, '此披风不属于当前微软账户');
      }
    }
    try {
      let newProfile: McProfile;
      if (capeId === null) {
        newProfile = await this.deps.mc.removeActiveCape(token);
      } else {
        newProfile = await this.deps.mc.setActiveCape(token, capeId);
      }
      this.requireSamePlayer(newProfile);
      this.applyProfile(newProfile);
      AppLogger.info(TAG,
        `setActiveCape ok: active=${this.capeAlias === null ? '<none>' : this.capeAlias}`,
        LOG_DOMAIN_ACCOUNT);
    } catch (e) {
      throw this.translateProfileError(e as Error, 'cape');
    }
  }

  /**
   * 主动重新拉 Mojang profile（皮肤 / 披风 / ownedCapes），用于"用户在 minecraft.net
   * 新获得披风后 AMCL 本地缓存没更新"的场景。
   *
   * 与 refresh() 的本质区别：
   *   - refresh() token 未过期就 short-circuit，**不会**重新拉 profile
   *   - syncProfile() 永远会发一次 GET /minecraft/profile（先 getAccessToken 自动
   *     做必要的 token 刷新，再发请求）
   *
   * 持久化由调用方触发（一般在 UI 层 await syncProfile() 后调
   * `accountManager.persistOne(acc)`）。本方法只刷内存。
   */
  async syncProfile(): Promise<void> {
    // 自动 refresh，确保 token 新鲜后再发 profile GET
    let token = await this.getAccessToken();
    AppLogger.info(TAG, `syncProfile: id=${this.id}`, LOG_DOMAIN_ACCOUNT);
    try {
      const profile = await this.deps.mc.verifiedPlayer(token);
      this.requireSamePlayer(profile);
      this.applyProfile(profile);
      AppLogger.info(TAG,
        `syncProfile ok: skin=${this.skinUrl !== null ? 'yes' : 'no'} `
          + `cape=${this.capeAlias === null ? '<none>' : this.capeAlias} `
          + `owned=${this.ownedCapes.length}`,
        LOG_DOMAIN_ACCOUNT);
    } catch (e) {
      throw this.translateProfileError(e as Error, 'sync');
    }
  }

  /**
   * 把 MinecraftAuthError / 网络异常翻译成 AccountError，方便 UI 弹同语义错误。
   *
   * @param e 底层异常
   * @param origin 区分调用语境（'cape' / 'sync'）。invalid_response 在 cape 操作
   *   下应翻译为 INVALID_CAPE（"该披风不属于本账户"），而在 sync 操作下没有 cape
   *   语义，应保持 UNKNOWN。
   */
  private translateProfileError(e: Error, origin: string): AccountError {
    if (e instanceof MinecraftAuthError) {
      let mae = e as MinecraftAuthError;
      if (mae.code === 'token_expired') {
        return new AccountError(ACCOUNT_ERR_TOKEN_EXPIRED, '登录令牌已过期，请刷新后重试');
      }
      if (mae.code === 'not_premium') {
        return new AccountError(ACCOUNT_ERR_NOT_PREMIUM,
          '该账户尚未购买 Minecraft Java 版，无法获取披风信息');
      }
      if (mae.code === 'invalid_response' && origin === 'cape') {
        return new AccountError(ACCOUNT_ERR_INVALID_CAPE, '该披风不属于本账户或参数错误');
      }
      // http_error / sync 下的 invalid_response / 其他 → 透传 message
      return new AccountError(ACCOUNT_ERR_UNKNOWN, mae.message);
    }
    // 网络层异常（Networkkit 抛的 BusinessError 等）一律视为网络错
    let msg = (e && e.message) ? e.message : '未知错误';
    if (msg.indexOf('TIMEOUT') >= 0 || msg.indexOf('NETWORK') >= 0
      || msg.indexOf('timed out') >= 0 || msg.indexOf('connect') >= 0) {
      return new AccountError(ACCOUNT_ERR_NETWORK, '网络异常，请检查连接后重试');
    }
    return new AccountError(ACCOUNT_ERR_UNKNOWN, msg);
  }

  // ===== 私有 helpers =====

  /** mcAccessToken 是否仍在有效期（含 60s 安全边际）。 */
  private isMcTokenFresh(): boolean {
    if (this.requiresSignIn() || !this.mcAccessToken || !Number.isFinite(this.mcExpiresAt)) return false;
    return Date.now() < this.mcExpiresAt - REFRESH_MARGIN_MS;
  }
}

// ============================================================
//  互动登录入参
// ============================================================

/** UI 调用 fromInteractiveLogin 时的入参（5 步链路结果集中入口）。 */
export interface InteractiveLoginArgs {
  id: string;
  username: string;       // MC profile.name
  uuid: string;           // MC profile.uuid（canonical 格式）
  createdAt: number;
  refreshToken: string;   // MSA refresh_token（offline_access scope）
  mcAccessToken: string;  // MC bearer
  mcExpiresAt: number;
  // 皮肤 / 披风快照（从 profile 透传）。未获取时 undefined。
  skinUrl?: string;
  skinVariant?: string;
  capeUrl?: string;
  capeAlias?: string;
  /** M2.6：玩家拥有的全部披风（含 active）。空数组 / undefined 都视为无披风。 */
  ownedCapes?: AccountCape[];
}

// ============================================================
//  Helper：跑完整 5 步链路，返回 InteractiveLoginArgs
// ============================================================

/**
 * 给 UI 用的"一气呵成"工具：拿到 MS code/verifier 后跑完整链路，
 * 直接得到 InteractiveLoginArgs，UI 不用关心中间 4 个 token。
 *
 * Auth Code 流和 Device Code 流共用此工具（前置取 token 不同，
 * 但 UI 拿到 MsaTokenSet 后一律调它）。
 */
export async function completeMicrosoftLogin(
  msTokens: MsaTokenSet,
  newAccountId: string,
  deps?: MicrosoftAccountDeps,
): Promise<InteractiveLoginArgs> {
  if (!msTokens.accessToken.trim() || !msTokens.refreshToken.trim() || !Number.isFinite(msTokens.expiresAt) ||
    msTokens.expiresAt <= Date.now()) throw new AccountError(ACCOUNT_ERR_TOKEN_EXPIRED, '请重新完成微软登录');
  let d: MicrosoftAccountDeps = deps !== undefined ? deps : defaultMicrosoftDeps();
  let xbl = await d.xbl.authenticateXbl(msTokens.accessToken);
  let xsts = await d.xbl.authorizeXsts(xbl.token);
  let mc = await d.mc.loginWithXbox(xsts.uhs, xsts.token);
  if (!Number.isFinite(mc.expiresAt) || mc.expiresAt <= Date.now()) {
    throw new AccountError(ACCOUNT_ERR_TOKEN_EXPIRED, 'Minecraft 登录已过期，请重新授权');
  }
  let profile: McProfile = await d.mc.verifiedPlayer(mc.accessToken);
  let args: InteractiveLoginArgs = {
    id: newAccountId,
    username: profile.username,
    uuid: profile.uuid,
    createdAt: Date.now(),
    refreshToken: msTokens.refreshToken,
    mcAccessToken: mc.accessToken,
    mcExpiresAt: mc.expiresAt,
  };
  if (profile.skin) {
    args.skinUrl = profile.skin.url;
    args.skinVariant = profile.skin.variant;
  }
  if (profile.cape) {
    args.capeUrl = profile.cape.url;
    args.capeAlias = profile.cape.alias;
  }
  // OwnedCape 与 AccountCape 字段同构，slice() 出来的拷贝塞进去就行
  args.ownedCapes = profile.ownedCapes.slice() as AccountCape[];
  return args;
}
