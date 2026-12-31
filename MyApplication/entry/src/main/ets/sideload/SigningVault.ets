/**
 * 用户签名材料的独立HUKS保险库。导入文件只提供材料，不能自称云端可信来源。
 * 本域统一完整写入、加密来源绑定和不可覆盖的旧密文备份；秘密仅在私有签名窗口提取。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { HuksAesGcm256Provider, EncryptedBlob } from 'account';
import { decodeStandardBase64, encodeStandardBase64, stringToUtf8 } from 'commons';
import { SideloadFiles } from './SideloadFiles';
import { SigningPreparationError, SigningPreparationIssue } from './SigningPreparationError';

/** 用户可导入的旧格式材料，兼容既有安装工具；未知来源字段一律不带入可信记录。 */
export interface SigningMaterialBundle {
  schema: number; keyAlias: string; keyPassword: string; storePassword: string; signAlg: string;
  p12Base64: string; certificateBase64: string; profileBase64: string;
}

/** 已由官方在线应用/团队查询与材料下载建立的绑定，只能由内部签名服务创建。 */
export interface SigningCloudBinding {
  teamId: string; appIdentifier: string; bundleName: string; verifiedAt: number;
}

/** 可公开给协调器的材料证据，不包含私钥、口令、CSR或开发者令牌。 */
export interface SigningMaterialProof {
  schema: number; origin: string; teamId: string; appIdentifier: string; bundleName: string;
  certificateSha256: string; profileSha256: string; verifiedAt: number; revision: string;
  /** 每次可信存储生成的公开随机修订；不公布可猜口令摘要，同证书的换材也必须重签。 */
  recordId?: string;
}

/** 新保险库把材料与来源一起GCM认证，旧schema1解密后按Imported保守迁移。 */
interface StoredSigningMaterial {
  schema: number; material: SigningMaterialBundle; proof: SigningMaterialProof;
  /** 仅本次缺钥交接的清理单摘要，随新材料一起认证。旧读取器仍按 schema 2 读取原有字段。 */
  lostKeyReceipt?: string;
  /** 中断后借现有密钥保存时，只用于关闭交接标志，不授予清除原件的权限。 */
  retainedKeyReceipt?: string;
}

/** 两条路径由程序固定，磁盘只记录随机批次和原密文摘要，不能指定删除目标。 */
interface KeyLossHandoff {
  schema: number; batch: string; materialHash: string; draftHash: string; keyCreated: boolean;
}

// 只在签名恢复交接期间保存旧密文的精确快照，不解析旧凭据，不跨域取钥。
interface SigningHistory {
  material: string;
  draft: string;
}

// 生成密钥与落盘分属两个系统。中断后只在本次调用内证明同一个现存别名持续可用，不推断归属。
interface RecheckedHandoff {
  plan: KeyLossHandoff;
  held: SigningHistory;
  probe: EncryptedBlob;
}

/** 首次申请被中断时复用同一密钥和云端名称，不因重试重复申请证书。 */
export interface SigningDraft {
  schema: number; id: string; teamId: string; appIdentifier: string; keyAlias: string;
  keyPassword: string; storePassword: string; signAlg: string; p12Base64: string; csr: string;
  /** 只由官方原证书归属核实和公私钥配对建立；恢复原公钥不冒充注册应用 identifier 换钥。 */
  originalAppId?: string;
  originalCertificateId?: string;
  originalCertificateObjectId?: string;
  originalCertificateValidFrom?: number;
  originalCertificateValidUntil?: number;
  /** 在远端新增之前持久化，进程退出后仍能按同一团队和草稿名复查。 */
  renewalRevision?: string;
  certificateRequestAt?: number;
  certificateRequestTeam?: string;
  certificateFirstMissingAt?: number;
  certificateAccepted?: boolean;
  /** 首次在正式列表中见到本次证书后，后续名称变化也继续按同一 ID 复核。 */
  certificateObservedId?: string;
  /** Test Profile的官方对象绑定随草稿加密，下载失败重试不反复创建相同授权。 */
  profileObjectId?: string;
  profileCertificateId?: string;
  profileDeviceId?: string;
  profileMode?: string;
}

/** 只在当前签名调用中使用。由同一次 HUKS 解密获得并核对来源，不能混合两份修订。 */
export interface NativeSigningMaterial { material: SigningMaterialBundle; proof: SigningMaterialProof; }

export class SigningVault {
  /** 以签名域目录为界。窗口重绑产生的新实例也不能与未退出的旧交接互相覆盖。 */
  private static recovering: Set<string> = new Set<string>();
  private cipher: HuksAesGcm256Provider = new HuksAesGcm256Provider('amcl_sideload_signing_v1');
  private root: string;

  /** Context只提取私有filesDir，不持有窗口或失效UI对象。 */
  constructor(context: common.UIAbilityContext) {
    this.root = context.filesDir + '/sideload-update';
    SideloadFiles.ensureDirectory(this.root);
  }

  private assertWritable(): void {
    if (SigningVault.recovering.has(this.root)) throw new Error('签名材料正在恢复，请稍后重试');
  }

  /** 在缺钥分支也拒绝截断、错误类型及不符合历史加密格式的输入，不能把文件损坏当作授权。 */
  private sealedText(path: string, validate: boolean): string {
    if (!fs.accessSync(path)) return '';
    const info = fs.lstatSync(path);
    if (info.isSymbolicLink() || !info.isFile() || info.size < 1 || info.size > 160 * 1024) throw new Error('原签名记录无法安全核对');
    const text = fs.readTextSync(path);
    // 有效密钥继续交给历史读取器。只有缺钥交接需要额外验证密文封装。
    if (!validate) return text;
    try {
      const record = JSON.parse(text) as EncryptedBlob;
      if (stringToUtf8(text).length === info.size && typeof record.iv === 'string' &&
        typeof record.ciphertext === 'string' && typeof record.tag === 'string' &&
        this.validField(record.iv, 12, 12) && this.validField(record.tag, 16, 16) &&
        this.validField(record.ciphertext, 1, 64 * 1024)) return text;
    } catch (_) { /* 不将原件内容或解析错误写入更新日志。 */ }
    throw new Error('原签名记录格式异常，已保留原文件');
  }

  /** 通用解码器兼容空白和 URL 字符。签名记录只接受本应用写出的完整标准编码。 */
  private validField(text: string, min: number, max: number): boolean {
    const bytes = decodeStandardBase64(text);
    return bytes.length >= min && bytes.length <= max && encodeStandardBase64(bytes) === text;
  }

  private history(validate: boolean = true): SigningHistory {
    return { material: this.sealedText(this.root + '/signing-vault.json', validate),
      draft: this.sealedText(this.root + '/signing-draft.json', validate) };
  }

  private assertUnchanged(expected: SigningHistory): void {
    const current = this.history();
    if (current.material !== expected.material || current.draft !== expected.draft) {
      throw new Error('签名材料已变化，请重新核实');
    }
  }

  /**
   * 在独立的加密暂存区重新走现有官方流程。授权、团队、同一安装身份校验任何一项失败，
   * 都不能退役活动记录。正常解密失败、HUKS 查询抛错不走本路径。
   */
  async recoverMissingKey(context: common.UIAbilityContext, assertCurrent: () => void,
    prepare: (stage: SigningVault) => Promise<void>, retryKey: string = ''): Promise<boolean> {
    this.assertWritable();
    const previous = this.history(false);
    const history = previous.material.length > 0 || previous.draft.length > 0;
    const folder = this.root + '/signing-recovery';
    // 已创建正式密钥但原子提交前中断时，活动文件为空，仅从加密暂存重新核实官方身份。
    const staged = fs.accessSync(folder + '/signing-vault.json') || fs.accessSync(folder + '/signing-draft.json');
    const plan = !history || staged ? this.loadHandoff() : undefined;
    if (!history && !staged && plan === undefined) return false;
    const partial = plan !== undefined && !plan.keyCreated;
    if (history && !partial && await this.cipher.hasExistingKey()) return false;
    assertCurrent();
    this.assertWritable();
    this.assertUnchanged(previous);
    SigningVault.recovering.add(this.root);
    try {
      let resumed: RecheckedHandoff | undefined = undefined;
      if (partial && plan !== undefined && await this.cipher.hasExistingKey()) {
        if (previous.material && !previous.draft && await this.closeRetainedReceipt(plan, previous, assertCurrent)) {
          return false;
        }
        resumed = await this.recheckInterrupted(plan, previous, retryKey, assertCurrent);
        if (resumed === undefined) return false; // 已经用原密钥认证并放回原件。
      } else if (history && await this.cipher.hasExistingKey()) {
        throw new Error('原签名密钥已恢复，请重新核实');
      }
      if (!history && plan !== undefined && !staged) throw new Error('签名暂存缺失，已保留原件，请核实签名后重试');
      assertCurrent();
      this.assertUnchanged(previous);
      const stage = new SigningVault(context);
      if (stage.root !== this.root) throw new Error('签名存储范围已改变');
      stage.root = folder;
      stage.cipher = new HuksAesGcm256Provider('amcl_sideload_signing_prepare_v1');
      SideloadFiles.ensureDirectory(folder);
      // 旧设备只恢复了临时目录时，不能用新建的暂存密钥解旧草稿。仅保留已核实缺钥的暂存件。
      const pending = stage.history();
      if (resumed !== undefined) {
        // 申请已到达提交阶段。临时密钥或材料不可读时只保留现场，不能悄悄再申请一张。
        if (!pending.material) throw new Error('签名暂存缺失，已保留原件');
        await stage.readProof();
        if (pending.draft) await stage.readDraft();
        stage.assertUnchanged(pending);
        await this.verifyResumedKey(resumed, assertCurrent);
      } else if ((pending.material.length > 0 || pending.draft.length > 0) && !(await stage.cipher.hasExistingKey())) {
        if (await stage.cipher.hasExistingKey()) throw new Error('签名暂存已变化，请重新核实');
        assertCurrent();
        stage.assertUnchanged(pending);
        stage.invalidate();
      }
      assertCurrent();
      await prepare(stage);
      assertCurrent();
      // 恢复上次中断的暂存也必须重新通过官方流程，不能直接采用上次回包。
      const ready = stage.history();
      if (!ready.material || ready.material === pending.material || ready.draft) throw new Error('签名准备尚未完成');
      const fresh = await stage.readMaterial();
      assertCurrent();
      stage.assertUnchanged(ready);
      this.assertUnchanged(previous);
      await this.publishRecovery(previous, fresh, assertCurrent, resumed);
      // 先提交旧版可读的正式材料。清理失败只保留加密暂存，不影响后续正常读取。
      try {
        fs.unlinkSync(folder + '/signing-vault.json');
        if (fs.listFileSync(folder).length === 0) fs.rmdirSync(folder);
        this.syncRoot();
      } catch (_) { /* 只清理本次独立暂存，不能影响新材料或其他内容。 */ }
      return true;
    } finally {
      SigningVault.recovering.delete(this.root);
    }
  }

  /** 允许重启续作。元数据损坏、批次冲突或找不到应保留的原件时，不更换密钥也不删任何文件。 */
  private loadHandoff(): KeyLossHandoff | undefined {
    const path = this.root + '/signing-key-loss.json';
    if (!fs.accessSync(path)) return undefined;
    const st = fs.lstatSync(path);
    if (st.isSymbolicLink() || !st.isFile() || st.size < 1 || st.size > 1024) throw new Error('签名交接记录异常');
    const value = JSON.parse(fs.readTextSync(path)) as KeyLossHandoff;
    const hash = /^(?:[0-9a-f]{64})?$/;
    if (!value || value.schema !== 1 || typeof value.batch !== 'string' || !/^[a-f0-9]{32}$/.test(value.batch) ||
      typeof value.keyCreated !== 'boolean' || typeof value.materialHash !== 'string' || typeof value.draftHash !== 'string' ||
      !hash.test(value.materialHash) || !hash.test(value.draftHash) || (!value.materialHash && !value.draftHash)) {
      throw new Error('签名交接记录不完整');
    }
    return value;
  }

  private async sealedHash(text: string): Promise<string> {
    return text.length > 0 ? this.hashBytes(stringToUtf8(text)) : '';
  }

  /** 同一批次内每种原件恰在一处。中断于两次改名之间时，继续原批次，不能再创建第二批。 */
  private async checkHandoff(plan: KeyLossHandoff, current: SigningHistory, resumeCleanup: boolean): Promise<SigningHistory> {
    const suffix = '.lost-key-' + plan.batch + '.json';
    const kept: SigningHistory = { material: this.sealedText(this.root + '/signing-vault.json' + suffix, true),
      draft: this.sealedText(this.root + '/signing-draft.json' + suffix, true) };
    if ((current.material && kept.material) || (current.draft && kept.draft) ||
      ((!resumeCleanup || kept.material) && await this.sealedHash(current.material || kept.material) !== plan.materialHash) ||
      ((!resumeCleanup || kept.draft) && await this.sealedHash(current.draft || kept.draft) !== plan.draftHash)) {
      throw new Error('原签名记录与交接不一致');
    }
    return kept;
  }

  /** 只核实交接时实际保留的两份密文。每次异步调用后都重新比较，避免误用另一批次。 */
  private assertHeld(plan: KeyLossHandoff, held: SigningHistory): void {
    const suffix = '.lost-key-' + plan.batch + '.json';
    if (JSON.stringify(this.loadHandoff()) !== JSON.stringify(plan) ||
      this.sealedText(this.root + '/signing-vault.json' + suffix, true) !== held.material ||
      this.sealedText(this.root + '/signing-draft.json' + suffix, true) !== held.draft) {
      throw new Error('签名交接状态已变化');
    }
  }

  /** 重新核实的材料已经原子发布，随后进程退出时，仅补清交接标志，不恢复或移除旧密文。 */
  private async closeRetainedReceipt(plan: KeyLossHandoff, active: SigningHistory,
    assertCurrent: () => void): Promise<boolean> {
    if (await this.sealedHash(active.material) === plan.materialHash) return false;
    const saved = await this.readMaterial();
    if (saved.retainedKeyReceipt !== await this.sealedHash(JSON.stringify(plan))) return false;
    const held = await this.checkHandoff(plan, { material: '', draft: '' }, false);
    assertCurrent();
    this.assertUnchanged(active);
    this.assertHeld(plan, held);
    fs.unlinkSync(this.root + '/signing-key-loss.json');
    this.syncRoot();
    return true;
  }

  /** 只用原别名重读既有密文。失败既不能解释为旧私钥已丢失，也不能授予删除权限。 */
  private async canOpenHeld(text: string): Promise<boolean> {
    if (!text) return true;
    try {
      await this.cipher.decrypt(JSON.parse(text) as EncryptedBlob);
      return true;
    } catch (_) { return false; }
  }

  /**
   * 密钥已出现但生成确认未落盘时，优先恢复可以认证的原件。无法确认的原件只保留。
   * 用户重试前不再次访问云端。重试仍需通过暂存解密、官方复查、同一别名回读三道检查。
   */
  private async recheckInterrupted(plan: KeyLossHandoff, previous: SigningHistory, retryKey: string,
    assertCurrent: () => void): Promise<RecheckedHandoff | undefined> {
    const held = await this.checkHandoff(plan, previous, false);
    const material = await this.canOpenHeld(previous.material || held.material);
    const draft = await this.canOpenHeld(previous.draft || held.draft);
    assertCurrent();
    this.assertUnchanged(previous);
    this.assertHeld(plan, held);
    if (material && draft) {
      // 部分改名后再次退出也能从原批次继续。永不覆盖活动路径上的文件。
      const suffix = '.lost-key-' + plan.batch + '.json';
      const active = this.root + '/signing-vault.json';
      const pending = this.root + '/signing-draft.json';
      if (held.material) fs.renameSync(active + suffix, active);
      if (held.draft) fs.renameSync(pending + suffix, pending);
      this.syncRoot();
      fs.unlinkSync(this.root + '/signing-key-loss.json');
      this.syncRoot();
      return undefined;
    }
    if (previous.material || previous.draft || (material && held.material) || (draft && held.draft)) {
      throw new Error('部分签名记录仍可用，已保留原件，请稍后重新核实');
    }
    const expected = 'handoff-' + plan.batch;
    if (retryKey !== expected) throw new SigningPreparationError(SigningPreparationIssue.Preparation,
      '上次保存签名时发生中断，原记录已保留。请点“重试更新”重新核实本次签名。', expected);
    const probe = await this.cipher.encrypt(JSON.stringify(plan), false);
    assertCurrent();
    return { plan: plan, held: held, probe: probe };
  }

  /** 回读本轮随机批次的密文，防止核实期间密钥被换掉。探针不落盘、不作为首创凭证。 */
  private async verifyResumedKey(resumed: RecheckedHandoff, assertCurrent: () => void): Promise<void> {
    if (await this.cipher.decrypt(resumed.probe) !== JSON.stringify(resumed.plan)) throw new Error('签名密钥已变化');
    assertCurrent();
    this.assertUnchanged({ material: '', draft: '' });
    this.assertHeld(resumed.plan, resumed.held);
  }

  /**
   * 只由本轮完成实际签名、验签及计划持久化的调用者触发。新库必须还能用同一把密钥打开，
   * 且回读的记录、修订及加密绑定都匹配。只清本次因丢钥退役的两项，不扫描普通备份。
   */
  async finishKeyLoss(proof: SigningMaterialProof, assertCurrent: () => void): Promise<boolean> {
    const plan = this.loadHandoff();
    if (plan === undefined || !plan.keyCreated || !proof.recordId) return false;
    this.assertWritable();
    assertCurrent();
    const ticket = JSON.stringify(plan);
    const active = this.history(false);
    if (!active.material || active.draft) return false;
    const saved = await this.readMaterial();
    if (saved.proof.recordId !== proof.recordId || saved.proof.revision !== proof.revision ||
      saved.lostKeyReceipt !== await this.sealedHash(ticket)) return false;
    const empty: SigningHistory = { material: '', draft: '' };
    const kept = await this.checkHandoff(plan, empty, true);
    assertCurrent();
    this.assertWritable();
    this.assertUnchanged(active);
    const suffix = '.lost-key-' + plan.batch + '.json';
    const material = this.root + '/signing-vault.json' + suffix;
    const draft = this.root + '/signing-draft.json' + suffix;
    this.assertHeld(plan, kept);
    // 原件先于清理单删除；中途退出可凭同一批次继续，不重发云端请求或系统安装。
    if (kept.draft) fs.unlinkSync(draft);
    if (kept.material) fs.unlinkSync(material);
    this.syncRoot();
    fs.unlinkSync(this.root + '/signing-key-loss.json');
    this.syncRoot();
    return true;
  }

  /**
   * 先逐件保留原始密文，再请求系统独占创建原别名。创建前的任何失败都撤回已移动的文件。
   * 新密钥独占创建后，旧密文只在新签名得到确认之前暂留。异常退出可按清理单继续。
   */
  private async publishRecovery(previous: SigningHistory, fresh: StoredSigningMaterial,
    assertCurrent: () => void, resumed?: RecheckedHandoff): Promise<void> {
    const active = this.root + '/signing-vault.json';
    const receipt = this.root + '/signing-key-loss.json';
    const original = this.loadHandoff();
    const hasHistory = previous.material.length > 0 || previous.draft.length > 0;
    let plan: KeyLossHandoff | undefined = original;
    if (plan === undefined && hasHistory) {
      plan = { schema: 1, batch: util.generateRandomUUID().replace(/-/g, ''), keyCreated: false,
        materialHash: await this.sealedHash(previous.material), draftHash: await this.sealedHash(previous.draft) };
    }
    const moved: string[] = [];
    if (resumed !== undefined) {
      await this.verifyResumedKey(resumed, assertCurrent);
      // 不能证明此密钥由本批次创建。即使后续签名成功，也不给新材料附带旧件清理权限。
      fresh.lostKeyReceipt = undefined;
      fresh.retainedKeyReceipt = await this.sealedHash(JSON.stringify(resumed.plan));
    } else if (plan !== undefined) {
      const target: KeyLossHandoff = plan;
      if (!/^[0-9a-f]{32}$/.test(target.batch)) throw new Error('签名交接标识无效');
      const held = await this.checkHandoff(target, previous, false);
      const suffix = '.lost-key-' + target.batch + '.json';
      assertCurrent();
      this.assertUnchanged(previous);
      if (target.keyCreated && hasHistory) throw new Error('签名交接冲突，已保留现场');
      if (!target.keyCreated && (hasHistory || !(await this.cipher.hasExistingKey()))) {
        let enteredGeneration = false;
        try {
          await this.cipher.createMissingSigningKey((): void => {
            assertCurrent();
            this.assertUnchanged(previous);
            if (original === undefined && fs.accessSync(receipt)) throw new Error('签名交接已变化');
            if (original === undefined) SideloadFiles.write(receipt, JSON.stringify(target));
            for (const path of [this.root + '/signing-draft.json', active]) {
              if (!fs.accessSync(path)) continue;
              if (fs.accessSync(path + suffix)) throw new Error('签名备份身份冲突');
              fs.renameSync(path, path + suffix);
              moved.push(path);
            }
            this.syncRoot();
            enteredGeneration = true;
          });
        } catch (error) {
          // 系统已经创建密钥、但调用结果丢失时，不能把旧密文放到无法打开它的新别名下。
          // 原密钥确实恢复则放回原件，无法确认时保留同一批次，下一轮按正式流程继续。
          if (enteredGeneration && await this.cipher.hasExistingKey()) {
            await this.recheckInterrupted(target, { material: '', draft: '' }, '', assertCurrent);
            throw error as Error;
          }
          for (const path of moved) {
            if (!fs.accessSync(path)) fs.renameSync(path + suffix, path);
          }
          if (!held.material && !held.draft && fs.accessSync(receipt) &&
            fs.readTextSync(receipt) === JSON.stringify(target)) {
            this.assertUnchanged(previous);
            fs.unlinkSync(receipt);
          }
          this.syncRoot();
          throw error as Error;
        }
        target.keyCreated = true;
        SideloadFiles.write(receipt, JSON.stringify(target));
      }
      // 中断恰好发生于生成与记录之间时，不能推定新出现的别名属于本次申请。
      if (!target.keyCreated) throw new Error('签名密钥交接尚未核实，已保留原件');
      fresh.lostKeyReceipt = await this.sealedHash(JSON.stringify(target));
    }
    const body = JSON.stringify(fresh);
    if (stringToUtf8(body).length > 64 * 1024) throw new Error('签名材料超过安全加密边界');
    assertCurrent();
    const empty: SigningHistory = { material: '', draft: '' };
    this.assertUnchanged(empty);
    const encrypted = await this.cipher.encrypt(body, plan === undefined);
    assertCurrent();
    if (await this.cipher.decrypt(encrypted) !== body) throw new Error('新签名材料未能通过存储核实');
    assertCurrent();
    this.assertUnchanged(empty);
    if (resumed !== undefined) await this.verifyResumedKey(resumed, assertCurrent);
    SideloadFiles.write(active, JSON.stringify(encrypted));
    if (resumed !== undefined) {
      this.assertHeld(resumed.plan, resumed.held);
      fs.unlinkSync(receipt);
      this.syncRoot();
    }
  }

  private syncRoot(): void {
    const directory = fs.openSync(this.root, fs.OpenMode.READ_ONLY);
    try { fs.fsyncSync(directory.fd); } finally { fs.closeSync(directory); }
  }

  /** 有界解析用户材料；只接受旧schema1和白名单字段，未知来源/证明不能提升权限。 */
  private parse(body: string): SigningMaterialBundle {
    if (stringToUtf8(body).byteLength > 64 * 1024) throw new Error('签名材料文件过大');
    const value = JSON.parse(body) as Record<string, Object>;
    if (value === null || Array.isArray(value) || value['schema'] !== 1) throw new Error('不支持的签名材料格式');
    const required: string[] = ['keyAlias', 'keyPassword', 'storePassword', 'signAlg', 'p12Base64', 'certificateBase64', 'profileBase64'];
    for (const name of required) if (typeof value[name] !== 'string') throw new Error('签名材料不完整');
    if (!(value['keyAlias'] as string).length || (value['keyAlias'] as string).length > 256) throw new Error('签名别名无效');
    if (value['signAlg'] !== 'SHA256withECDSA' && value['signAlg'] !== 'SHA256withRSA') throw new Error('不支持的签名算法');
    for (const name of ['p12Base64', 'certificateBase64', 'profileBase64']) {
      const size = decodeStandardBase64(value[name] as string).length;
      if (size === 0 || size > 64 * 1024) throw new Error('签名材料大小无效');
    }
    return { schema: 1, keyAlias: value['keyAlias'] as string, keyPassword: value['keyPassword'] as string,
      storePassword: value['storePassword'] as string, signAlg: value['signAlg'] as string,
      p12Base64: value['p12Base64'] as string, certificateBase64: value['certificateBase64'] as string,
      profileBase64: value['profileBase64'] as string };
  }

  /** 用户明确导入的新材料只记Imported；取消后不提交迟到的加密结果。 */
  async importBundle(body: string, beforeCommit?: () => void, renewalRevision?: string): Promise<void> {
    const material = this.parse(body);
    const proof = await this.createProof(material, undefined, util.generateRandomUUID().replace(new RegExp('-', 'g'), ''));
    await this.store(material, proof, true, beforeCommit, renewalRevision);
  }

  /** 内部云端入口：必须在当前已验证官方会话下调用，API绑定随材料一起加密。 */
  async storeVerifiedCloudMaterial(material: SigningMaterialBundle, binding: SigningCloudBinding,
    beforeCommit?: () => void, renewalRevision?: string): Promise<void> {
    if (!binding.teamId || !binding.appIdentifier || !binding.bundleName ||
      !Number.isFinite(binding.verifiedAt) || binding.verifiedAt <= 0 || binding.verifiedAt > Date.now()) {
      throw new Error('云端签名绑定未核实');
    }
    const normalized = this.parse(JSON.stringify(material));
    const proof = await this.createProof(normalized, binding, util.generateRandomUUID().replace(new RegExp('-', 'g'), ''));
    await this.store(normalized, proof, false, beforeCommit, renewalRevision);
  }

  /**
   * 摘要绑定实际证书/Profile、来源与本次存储修订；同cer/Profile而不同p12/别名/算法/口令
   * 的显式导入也更换recordId。旧只读格式采用空recordId稳定兼容，不每次读取随机化。
   */
  private async createProof(material: SigningMaterialBundle, binding?: SigningCloudBinding, recordId: string = ''): Promise<SigningMaterialProof> {
    const certificateSha = await this.hashBytes(decodeStandardBase64(material.certificateBase64));
    const profileSha = await this.hashBytes(decodeStandardBase64(material.profileBase64));
    const origin = binding === undefined ? 'imported' : 'cloud-bound';
    const identifier = binding?.appIdentifier ?? '';
    const revision = await this.hashBytes(stringToUtf8(origin + '|' + certificateSha + '|' + profileSha + '|' + identifier +
      (recordId.length > 0 ? '|' + recordId : '')));
    return { schema: 1, origin: origin, teamId: binding?.teamId ?? '', appIdentifier: identifier,
      bundleName: binding?.bundleName ?? '', certificateSha256: certificateSha, profileSha256: profileSha,
      verifiedAt: binding?.verifiedAt ?? 0, revision: revision, recordId: recordId };
  }

  /** 仅处理本域小材料的SHA，不一次读入HAP；大包仍使用SideloadFiles流式算法。 */
  private async hashBytes(bytes: Uint8Array): Promise<string> {
    const digest = cryptoFramework.createMd('SHA256');
    await digest.update({ data: bytes });
    let text = '';
    for (const byte of (await digest.digest()).data) text += byte.toString(16).padStart(2, '0');
    return text;
  }

  /** 每次替换前留旧密文独立备份，不覆盖已退役文件，不把私钥明文用于备份。 */
  private retainEncrypted(path: string): void {
    if (!fs.accessSync(path)) return;
    if (!fs.statSync(path).isFile() || fs.statSync(path).size > 160 * 1024) throw new Error('原签名记录无法安全备份');
    // 恢复暂存只保留尚未完成的当前材料，原子替换成功时不额外复制失效草稿。
    if (this.root.endsWith('/signing-recovery')) return;
    const backup = path + '.retired-' + util.generateRandomUUID() + '.json';
    if (fs.accessSync(backup)) throw new Error('签名备份身份冲突');
    SideloadFiles.write(backup, fs.readTextSync(path));
  }

  /** 加密和来源证明一起提交；云端重试有旧密文时只使用旧key，明确用户导入才允许重建缺失key。 */
  private async store(material: SigningMaterialBundle, proof: SigningMaterialProof, explicitImport: boolean,
    beforeCommit?: () => void, renewalRevision?: string): Promise<void> {
    beforeCommit?.();
    this.assertWritable();
    const record: StoredSigningMaterial = { schema: 2, material: material, proof: proof };
    // 重签阶段可能需要重新申请设备 Profile。只允许同一受控流程的新材料继续持有这批清理单，
    // 单独导入和无归属的旧备份均不能取得清理资格。
    const plan = beforeCommit !== undefined && renewalRevision ? this.loadHandoff() : undefined;
    if (plan !== undefined && plan.keyCreated && this.available()) {
      const prior = await this.readMaterial();
      const ticket = await this.sealedHash(JSON.stringify(plan));
      beforeCommit?.();
      if (prior.lostKeyReceipt === ticket && prior.proof.revision === renewalRevision) {
        record.lostKeyReceipt = ticket;
      }
    }
    const body = JSON.stringify(record);
    if (stringToUtf8(body).byteLength > 64 * 1024) throw new Error('签名材料超过安全加密边界');
    const path = this.root + '/signing-vault.json';
    const hasHistory = fs.accessSync(path) || fs.accessSync(this.root + '/signing-draft.json');
    if (explicitImport && !record.lostKeyReceipt) this.retainEncrypted(path);
    const encrypted = await this.cipher.encrypt(body, explicitImport || !hasHistory);
    beforeCommit?.();
    this.assertWritable();
    if (!explicitImport && !record.lostKeyReceipt) this.retainEncrypted(path);
    SideloadFiles.write(path, JSON.stringify(encrypted));
  }

  /** 文件存在只代表有待校验记录；实际解密、来源和身份仍在签名前检查。 */
  available(): boolean { return fs.accessSync(this.root + '/signing-vault.json'); }
  /** 未完成草稿让重启/网络重试继续准备；完整材料提交后才清除此标记。 */
  preparationPending(): boolean { return fs.accessSync(this.root + '/signing-draft.json'); }
  retireDraft(): void {
    this.assertWritable();
    const path = this.root + '/signing-draft.json';
    if (fs.accessSync(path)) { this.retainEncrypted(path); fs.unlinkSync(path); }
  }
  finishDraft(beforeCommit?: () => void): void {
    this.assertWritable();
    beforeCommit?.();
    const path = this.root + '/signing-draft.json';
    if (fs.accessSync(path)) fs.unlinkSync(path);
  }

  /** 用户明确更新材料时将旧文件移到唯一备份，不覆盖上一次退役记录。 */
  invalidate(): void {
    this.assertWritable();
    for (const name of ['signing-vault.json', 'signing-draft.json']) {
      const path = this.root + '/' + name;
      if (!fs.accessSync(path)) continue;
      const backup = path + '.retired-' + util.generateRandomUUID() + '.json';
      if (fs.accessSync(backup)) throw new Error('签名备份身份冲突');
      fs.renameSync(path, backup);
    }
    this.syncRoot();
  }

  /** 草稿只有首次明确创建可建立key；加密前后核实许可，旧代次不得提交迟到草稿。 */
  async saveDraft(draft: SigningDraft, beforeCommit?: () => void): Promise<void> {
    beforeCommit?.();
    this.assertWritable();
    const hasHistory = fs.accessSync(this.root + '/signing-vault.json') || fs.accessSync(this.root + '/signing-draft.json');
    const encrypted = await this.cipher.encrypt(JSON.stringify(draft), !hasHistory);
    beforeCommit?.();
    this.assertWritable();
    SideloadFiles.write(this.root + '/signing-draft.json', JSON.stringify(encrypted));
  }

  /** 解密旧草稿只使用已有key；存储故障进入重试，不把它解释为登录账号错误。 */
  async readDraft(): Promise<SigningDraft | undefined> {
    const path = this.root + '/signing-draft.json';
    if (!fs.accessSync(path)) return undefined;
    if (!fs.statSync(path).isFile() || fs.statSync(path).size > 160 * 1024) throw new Error('签名准备记录过大');
    const value = JSON.parse(await this.cipher.decrypt(JSON.parse(fs.readTextSync(path)) as EncryptedBlob)) as SigningDraft;
    if (value.schema !== 1 || !new RegExp('^[0-9a-f]{32}$').test(value.id) || !value.p12Base64 || !value.csr) {
      throw new Error('本机签名准备记录无法读取，请重新打开 AMCL 后重试');
    }
    if (value.certificateRequestAt !== undefined || value.certificateRequestTeam !== undefined ||
      value.certificateFirstMissingAt !== undefined || value.certificateAccepted !== undefined || value.certificateObservedId !== undefined) {
      if (!Number.isSafeInteger(value.certificateRequestAt) || (value.certificateRequestAt ?? 0) <= 0 ||
        !value.certificateRequestTeam || value.certificateRequestTeam !== value.teamId ||
        typeof value.certificateAccepted !== 'boolean' || (value.certificateObservedId !== undefined &&
        (!value.certificateAccepted || typeof value.certificateObservedId !== 'string' || !value.certificateObservedId)) ||
        (value.certificateFirstMissingAt !== undefined &&
        (!Number.isSafeInteger(value.certificateFirstMissingAt) || value.certificateFirstMissingAt < (value.certificateRequestAt ?? 0)))) {
        throw new Error('上次签名申请的归属尚未核实，已停止重复申请');
      }
    }
    return value;
  }

  /** 读取认证后的记录并重算材料哈希；旧格式一律不会隐式变成cloud-bound。 */
  private async readMaterial(): Promise<StoredSigningMaterial> {
    const path = this.root + '/signing-vault.json';
    if (!fs.statSync(path).isFile() || fs.statSync(path).size > 160 * 1024) throw new Error('签名记录无法读取');
    const body = await this.cipher.decrypt(JSON.parse(fs.readTextSync(path)) as EncryptedBlob);
    const value = JSON.parse(body) as StoredSigningMaterial;
    if (value.schema !== 2) {
      const legacy = this.parse(body);
      return { schema: 2, material: legacy, proof: await this.createProof(legacy) };
    }
    const material = this.parse(JSON.stringify(value.material));
    const saved = value.proof;
    if (saved === undefined || saved.schema !== 1 ||
      (saved.origin !== 'imported' && saved.origin !== 'cloud-bound')) throw new Error('签名来源记录无法核实');
    let binding: SigningCloudBinding | undefined = undefined;
    if (saved.origin === 'cloud-bound') {
      if (!saved.teamId || !saved.appIdentifier || !saved.bundleName ||
        !Number.isFinite(saved.verifiedAt) || saved.verifiedAt <= 0) throw new Error('签名来源绑定无效');
      binding = { teamId: saved.teamId, appIdentifier: saved.appIdentifier, bundleName: saved.bundleName, verifiedAt: saved.verifiedAt };
    }
    const recordId = saved.recordId ?? '';
    if (typeof recordId !== 'string' || (recordId.length > 0 && !new RegExp('^[0-9a-f]{32}$').test(recordId))) throw new Error('签名材料修订记录无效');
    const proof = await this.createProof(material, binding, recordId);
    if (proof.certificateSha256 !== saved.certificateSha256 || proof.profileSha256 !== saved.profileSha256 ||
      proof.revision !== saved.revision) throw new Error('签名材料身份发生变化');
    return { schema: 2, material: material, proof: proof, lostKeyReceipt: value.lostKeyReceipt,
      retainedKeyReceipt: value.retainedKeyReceipt };
  }

  /** 提供仅含公有哈希/来源的证明，供热Ready安装前判断材料是否已更换。 */
  async readProof(): Promise<SigningMaterialProof> { return (await this.readMaterial()).proof; }
  async materialRevision(): Promise<string> { return (await this.readProof()).revision; }

  /** 原生签名与续期只消费内存快照。旧版本中断留下的明文仍由原清理入口回收。 */
  async forSigning(): Promise<NativeSigningMaterial> {
    const stored = await this.readMaterial();
    return { material: stored.material, proof: stored.proof };
  }

  /** 清理本域固定材料和完整writer的本次命名空间，不递归删除未知路径或用户原文件。 */
  clearTemporary(destination: string): void {
    for (const name of ['config.json', 'material.p12', 'material.cer', 'material.p7b', 'verified.cer', 'verified.p7b', 'profile-check.json']) {
      const path = destination + '/' + name;
      try { if (fs.accessSync(path)) fs.unlinkSync(path); } catch (_) { /* 继续清其他材料，启动时再次处理。 */ }
    }
    try {
      for (const name of fs.listFileSync(destination)) {
        if (!new RegExp('^(config\\.json|material\\.(p12|cer|p7b)|verified\\.(cer|p7b)|profile-check\\.json)\\.[0-9a-fA-F-]{36}\\.pending-dir$').test(name)) continue;
        const directory = destination + '/' + name;
        const content = directory + '/content.pending';
        const items = fs.listFileSync(directory);
        if (items.some((item: string): boolean => item !== 'content.pending')) continue;
        if (fs.accessSync(content)) fs.unlinkSync(content);
        fs.rmdirSync(directory);
      }
    } catch (_) { /* 仅保留当前UID可访问现场，不扩大清理到未知目录。 */ }
  }
}
