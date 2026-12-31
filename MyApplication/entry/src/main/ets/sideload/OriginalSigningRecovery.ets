/** 自动保留现装公钥：优先使用本机保险库，其次使用构建期已核实的公开默认模板。 */
import { common } from '@kit.AbilityKit';
import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { NativeSigning } from './NativeSigning';
import { stringToUtf8 } from 'commons';
import { DeveloperAuthSession } from './DeveloperAuthSession';
import { SigningDraft, SigningVault, SigningMaterialBundle } from './SigningVault';
import { SigningPreparationError, SigningPreparationIssue } from './SigningPreparationError';
import { completeCertificateCount } from './SigningServiceResponse';

interface SigningTemplate { provider: string; appIdSha256: string; privatePem: string; csr: string; }
interface TemplateCatalog { schema: number; templates: SigningTemplate[]; }
interface RestoredKeyResult extends SigningDraft { error?: string; }
interface AvailableCertificate { teamId: string; certificateBase64: string; id: string; objectId: string; }
interface RestoreKeyInput {
  bundleName: string; appId: string; defaultTeamId: string; privatePem: string; csr: string;
  certificates: AvailableCertificate[]; provider: string; saved?: SigningMaterialBundle; allowProfileContinuation: boolean;
}

export class OriginalSigningRecovery {
  /** 模板在构建期核验，手机更新不下载第三方安装器，也不读取其他应用的账号或私有目录。 */
  private static async template(context: common.UIAbilityContext, appId: string): Promise<SigningTemplate | undefined> {
    let catalog: TemplateCatalog;
    try {
      const bytes = context.resourceManager.getRawFileContentSync('sideload/public-signing-templates.json');
      if (bytes.byteLength > 64 * 1024) throw new Error('Template size');
      catalog = JSON.parse(new util.TextDecoder().decodeWithStream(bytes)) as TemplateCatalog;
      if (catalog.schema !== 1 || !Array.isArray(catalog.templates)) throw new Error('Template format');
    } catch (_) { throw new SigningPreparationError(SigningPreparationIssue.Preparation, '更新签名组件异常，请重新打开 AMCL 后重试'); }
    const digest = cryptoFramework.createMd('SHA256'); await digest.update({ data: stringToUtf8(appId) });
    let hash = ''; for (const byte of (await digest.digest()).data) hash += byte.toString(16).padStart(2, '0');
    return catalog.templates.find((value: SigningTemplate): boolean => value.appIdSha256 === hash);
  }

  /** 当前账号可为同一私钥签发新证书；旧叶指纹变化不阻止续期，空证书列表也允许建草稿。 */
  static async restore(context: common.UIAbilityContext, auth: DeveloperAuthSession, vault: SigningVault | undefined,
    bundleName: string, appId: string, identifier: string,
    download: (team: string, source: string) => Promise<Uint8Array>, assertActive: () => void,
    allowProfileContinuation: boolean = false,
    report: (stage: string, outcome: string, metric?: number) => void = (): void => {}): Promise<SigningDraft | undefined> {
    if (bundleName !== 'com.amcl.launcher' || !appId) return undefined;
    const useSavedKey = vault !== undefined && vault.available();
    const template = useSavedKey ? undefined : await OriginalSigningRecovery.template(context, appId);
    assertActive();
    if (!useSavedKey && template === undefined) return undefined;
    report('key', useSavedKey ? 'cached-key' : template?.provider === 'hokit-default' ? 'template-hokit' :
      template?.provider === 'xiaobai-default' ? 'template-xiaobai' : 'other');
    const teams = auth.teamIds();
    if (teams.length === 0) throw new SigningPreparationError(SigningPreparationIssue.Permission, '当前授权没有可用的开发者团队，请重新登录后重试');
    const certificates: AvailableCertificate[] = [];
    // 身份不同的团队互不影响。只有选定团队确实查全，才能把“没有可复用证书”交给新增流程。
    const incomplete = new Set<string>();
    const base64 = new util.Base64Helper(); let total = 0;
    for (const team of teams) {
      let response: Record<string, Object>;
      // 列表接口需要空JSON对象；不能用空字符串替代，否则请求在本机参数检查时失败。
      const certificateQuery: Record<string, string> = {};
      try { response = await auth.request('/api/cps/harmony-cert-manage/v1/cert/list', http.RequestMethod.POST, team, certificateQuery); }
      catch (error) {
        assertActive(); if (DeveloperAuthSession.isExpired(error as Error)) throw error as Error;
        incomplete.add(team); continue;
      }
      assertActive();
      const list = response['certList'] as Record<string, Object>[];
      if (!Array.isArray(list) || !completeCertificateCount(response, list.length)) { incomplete.add(team); continue; }
      for (const certificate of list) {
        if (certificate === null || typeof certificate !== 'object') { incomplete.add(team); continue; }
        // 已标识为发布证书的记录不属于调试签名。旧版未带类型时仍核实公钥和有效期。
        if (certificate['certType'] === '2' || certificate['certType'] === 2) continue;
        if (typeof certificate['certObjectId'] !== 'string' || !certificate['certObjectId'] ||
          typeof certificate['id'] !== 'string' || !certificate['id']) { incomplete.add(team); continue; }
        if (certificates.length >= 32 || total >= 2 * 1024 * 1024) { incomplete.add(team); break; }
        let bytes: Uint8Array;
        try { bytes = await download(team, certificate['certObjectId'] as string); }
        catch (error) {
          assertActive(); if (DeveloperAuthSession.isExpired(error as Error)) throw error as Error;
          incomplete.add(team); continue;
        }
        assertActive();
        if (bytes.byteLength === 0) { incomplete.add(team); continue; }
        if (total + bytes.byteLength > 2 * 1024 * 1024) { incomplete.add(team); break; }
        total += bytes.byteLength;
        certificates.push({ teamId: team, certificateBase64: base64.encodeToStringSync(bytes), id: certificate['id'] as string, objectId: certificate['certObjectId'] as string });
      }
    }
    const id = util.generateRandomUUID().replace(new RegExp('-', 'g'), '');
    const prior = useSavedKey && vault !== undefined ? await vault.forSigning() : undefined;
    assertActive();
    const input: RestoreKeyInput = { bundleName: bundleName, appId: appId, defaultTeamId: auth.preferredTeamId(),
      privatePem: template?.privatePem ?? '', csr: template?.csr ?? '', certificates: certificates, saved: prior?.material,
      provider: useSavedKey ? 'cached-key' : 'bundled-template', allowProfileContinuation: allowProfileContinuation };
    report('certificate', incomplete.size > 0 ? 'unavailable' : 'ready', certificates.length);
    const value = await NativeSigning.restore(input);
    assertActive();
    if (value['failureReason'] === 'Certificate list incomplete') {
      throw new SigningPreparationError(SigningPreparationIssue.Service, '尚未核实全部调试证书，请稍后重试更新');
    }
    const restored = value as Object as RestoredKeyResult;
    if (restored.error !== undefined) {
      // 只投影固定分类，保留实际失败位置，任何密钥正文、用户 ID 或第三方原始异常都不进入分享。
      const reason = value['failureReason'];
      if (reason === 'Profile identifier mismatch') {
        report('key', 'identity');
        throw new SigningPreparationError(SigningPreparationIssue.Identity, '原签名公钥与现装应用身份不一致，未申请新证书');
      }
      if (reason === 'Invalid template encoding' || reason === 'Signing alias unavailable' ||
        reason === 'Signing public key encoding unsupported') {
        report('key', reason === 'Invalid template encoding' ? 'template-encoding' :
          reason === 'Signing public key encoding unsupported' ? 'public-key-format' : 'key-read');
        throw new SigningPreparationError(SigningPreparationIssue.Preparation, '本机无法读取对应的签名密钥，已保留现装应用。请分享本次更新记录');
      }
      report('key', 'failed');
      throw new SigningPreparationError(SigningPreparationIssue.Preparation, '自动签名准备失败，当前安装已保留，请重试更新');
    }
    if (!restored.teamId || !teams.includes(restored.teamId) || (!allowProfileContinuation && restored.originalAppId !== appId) ||
      !restored.p12Base64 || !restored.csr || !restored.keyAlias || !restored.keyPassword || !restored.storePassword) {
      throw new SigningPreparationError(SigningPreparationIssue.Response, '自动签名结果不完整，请重试更新');
    }
    if (!restored.originalCertificateId && incomplete.has(restored.teamId)) {
      throw new SigningPreparationError(SigningPreparationIssue.Service,
        '已有调试证书尚未核对完整，已暂停申请新证书。请稍后重试。');
    }
    // 续期的清理资格只能追溯至本次实际提取的旧记录，不能从外部输入或第三方返回中取得。
    restored.renewalRevision = prior?.proof.revision;
    restored.schema = 1; restored.id = id; restored.appIdentifier = identifier;
    return restored;
  }
}
