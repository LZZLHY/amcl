// 电脑本地安装包的公开签名身份与 SDK 证据。只保留证书指纹，不复制密钥、口令或登录信息。
import { releaseKindForVersion } from '../runtime-host-contract.mjs';
import { X509Certificate, createHash } from 'node:crypto';
import { readFileSync, readdirSync, lstatSync, existsSync, statSync } from 'node:fs';
import { resolve, join } from 'node:path';
import { spawnSync } from 'node:child_process';

export const desktopBundle = 'com.amcl.launcher';
export const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');
// 换证须核实华为签发的叶证书与对应 Profile 后追加一组，不能单凭随包证书自证来源。
const trustedPairs = new Map([
  ['3614cd170d19d9b212e69fad548fe8deb57b3007bc927365c4282ffe2a5f55de',
    '9558a27a9bec765b1f0cc1d8152865cd560838add74c76d2fa34d7f94cad2afd'],
]);

/** 宿主编译 SDK 与安装包工具分开选择，不能为新封装改变其他产品的工具链锁。 */
export function installerTools(env = process.env) {
  const home = env.AMCL_INSTALLER_SDK || (env.DEVECO_HOME && join(env.DEVECO_HOME, 'sdk')) ||
    (process.platform === 'win32' ? 'D:/Huawei/DevEco Studio/sdk' : '');
  if (!home) throw Error('请设置 AMCL_INSTALLER_SDK，指向包含 installer 模式的 SDK');
  const lib = [join(home, 'default/openharmony/toolchains/lib'), join(home, 'openharmony/toolchains/lib'),
    join(home, 'toolchains/lib')].find(dir => existsSync(join(dir, 'app_packing_tool.jar')));
  if (!lib) throw Error('找不到电脑安装包封装工具，请检查 AMCL_INSTALLER_SDK');
  const packer = resolve(lib, 'app_packing_tool.jar'), verifier = resolve(lib, 'hap-sign-tool.jar');
  if (!readFileSync(packer).includes(Buffer.from('ohos/InstallerPackager.class')) || !statSync(verifier).isFile()) {
    throw Error('指定 SDK 不支持 installer 模式，请使用 26.0.1 或更高的兼容工具');
  }
  const jbr = resolve(home, '../jbr/bin', process.platform === 'win32' ? 'java.exe' : 'java');
  return { packer, verifier, java: env.AMCL_INSTALLER_JAVA || (existsSync(jbr) ? jbr : 'java') };
}

/** SDK 输出可携带整个 Profile；由上层读取验证结果，失败时只暴露命令类型和状态。 */
export function sdkCommand(tools, jar, args, cwd) {
  const result = spawnSync(tools.java, ['-jar', jar, ...args], {
    cwd, encoding: 'utf8', windowsHide: true, maxBuffer: 4 * 1024 * 1024, timeout: 180000 });
  if (result.error || result.status !== 0) {
    throw Error('SDK ' + args.slice(0, args[0] === '--mode' ? 2 : 1).join(' ') +
      ' 失败，退出码 ' + (result.status ?? result.error?.code ?? 'unknown'));
  }
  return result.stdout;
}

/** CER 可能是根证书在前的完整链，始终取唯一非 CA 证书。 */
export function signerLeaf(bytes) {
  const chain = bytes.toString('utf8').match(/-----BEGIN CERTIFICATE-----[\s\S]+?-----END CERTIFICATE-----/g);
  const leaves = (chain || [bytes]).map(pem => new X509Certificate(pem)).filter(cert => !cert.ca);
  if (leaves.length !== 1) throw Error('无法确认唯一的签名叶证书');
  return leaves[0];
}

/** 生产签名只接受成对登记的本地安装证书、Profile 和有效的系统授权。 */
export function verifyDesktopIdentity(certFile, profileFile, tools, now = Date.now()) {
  const leaf = signerLeaf(readFileSync(certFile));
  const signerSha256 = sha256(leaf.raw), profileSha256 = sha256(readFileSync(profileFile));
  if (trustedPairs.get(signerSha256) !== profileSha256) throw Error('非已审核的 AMCL Developer ID 证书与 Profile 组合');
  const output = sdkCommand(tools, tools.verifier, ['verify-profile', '-inFile', resolve(profileFile)]);
  const first = output.indexOf('{'), last = output.lastIndexOf('}');
  if (first < 0 || last <= first) throw Error('SDK 未返回 Profile 验证结果');
  const proof = JSON.parse(output.slice(first, last + 1));
  const p = proof.content, b = p?.['bundle-info'];
  if (proof.verifiedPassed !== true || p?.type !== 'release' || p?.['app-distribution-type'] !== 'developer_id' ||
      b?.['bundle-name'] !== desktopBundle || !b?.['app-identifier'] || !b?.['developer-id'] ||
      !new X509Certificate(b['distribution-certificate'].includes('BEGIN CERTIFICATE') ?
        b['distribution-certificate'] : Buffer.from(b['distribution-certificate'], 'base64')).raw.equals(leaf.raw)) {
    throw Error('签名身份、分发类型、Profile 或包名不符');
  }
  const since = Math.max(Date.parse(leaf.validFrom), p.validity['not-before'] * 1000);
  const until = Math.min(Date.parse(leaf.validTo), p.validity['not-after'] * 1000);
  if (!(since <= now && now < until)) throw Error('Developer ID 签名材料尚未生效或已过期');
  return { signerSha256, profileSha256, validUntil: new Date(until).toISOString(), distributionType: 'developer_id' };
}

/** 只接受一个独立目录中的一对文件，选择错误或混放时不得回退到商店证书。 */
export function desktopSigningFiles(dir, tools = installerTools()) {
  if (!dir || !lstatSync(dir).isDirectory()) throw Error('请指定独立的 AMCL_DEVELOPER_ID_DIR');
  const entries = readdirSync(dir, { withFileTypes: true });
  const one = ext => {
    const found = entries.filter(item => item.name.toLowerCase().endsWith(ext));
    if (found.length !== 1 || !found[0].isFile()) throw Error('Developer ID 目录应仅含一份有效的 ' + ext);
    return resolve(dir, found[0].name);
  };
  const certpath = one('.cer'), profile = one('.p7b');
  verifyDesktopIdentity(certpath, profile, tools);
  return { certpath, profile };
}

/** 版本和设备范围从 HAP 读取。拒绝把商店、通用、调试或不同构建结果当成电脑直装包。 */
export function desktopFacts(module, product, proof, hapSha256, head, requireRelease) {
  const a = module.app, m = module.module;
  if (a?.bundleName !== desktopBundle || (a.bundleType ?? 'app') !== 'app' || a.debug !== false ||
      a.buildMode !== 'release' || m?.type !== 'entry' || m.name !== 'entry' ||
      JSON.stringify(m.deviceTypes) !== '["2in1"]' || product?.name !== 'desktop' ||
      product.family !== 'desktop' || product.channel !== 'sideload' || product.developerDiagnostics !== false ||
      product.publishable !== true || product.build?.nativeGlValidation || product.updateTrialProtocol !== undefined ||
      !Number.isSafeInteger(a.versionCode) || a.versionCode < 1 || !Number.isSafeInteger(a.minAPIVersion) ||
      !/^\d+\.\d+\.\d+(-pre[1-9]\d*|\.[1-9]\d*)?$/.test(a.versionName) ||
      product.releaseKind !== releaseKindForVersion(a.versionName,product.releaseKind)) {
    throw Error('本地安装仅接受正式构建的 desktop 单入口 2in1 HAP');
  }
  if (proof?.purpose !== 'desktop-system-gl-build' || proof.product !== 'desktop' || proof.mode !== 'release' ||
      proof.nativeGlValidation || proof.mask !== 0 || proof.signature?.result !== 'valid-signature' ||
      proof.signature?.artifactKind !== 'signed' || proof.hapSha256 !== hapSha256 ||
      !/^[a-f0-9]{40}$/.test(head) || proof.sourceHead !== head || product.sourceRevision !== head ||
      proof.sourceStatusSha256 !== sha256(Buffer.alloc(0)) || (requireRelease && proof.releasable !== true)) {
    throw Error('电脑包与完整构建收据、干净源码或发行资格不匹配');
  }
  // 文件名使用精确发行标签，避免同号正式 APP 覆盖测试原件。
  const tag='v'+a.versionName+(product.releaseKind==='preview'&&!a.versionName.includes('-')?'-beta':'');
  return { tag, releaseKind:product.releaseKind, bundleName:a.bundleName, versionName:a.versionName, versionCode:a.versionCode, minAPIVersion:a.minAPIVersion,
    sourceRevision:head, name:'amcl-' + tag + '-desktop.app' };
}

/** 只接受官方 installer 结构，保留外层目录和原始已签名 HAP 的一对一绑定。 */
export function assertInstallerManifest(manifest, facts) {
  const m = manifest?.apps?.[0];
  if (manifest?.version !== 1 || manifest.distributionType !== 'developer_id' || !Array.isArray(manifest.apps) || manifest.apps.length !== 1 ||
      m?.bundleName !== desktopBundle || m.versionName !== facts.versionName || m.versionCode !== facts.versionCode ||
      m.minAPIVersion !== facts.minAPIVersion || m.coreApp !== true || m.path !== 'Contents/' + desktopBundle) {
    throw Error('installer 安装清单与已签名 HAP 不一致');
  }
}
