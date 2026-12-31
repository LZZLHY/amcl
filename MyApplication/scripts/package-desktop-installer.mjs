/**
 * 从同次完整构建的 desktop 签名 HAP 生成华为 installer 格式的 APP。
 * 发布签名在内层 HAP，外层仅允许一个清单和原字节模块，不走商店 pack.info 流程。
 */
import { existsSync, mkdirSync, readFileSync, writeFileSync, mkdtempSync, rmSync, linkSync, renameSync, statSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { execFileSync } from 'node:child_process';
import { PRODUCT_ROOT } from './product-contract.mjs';
import { listZipEntryNames, readUniqueZipEntry } from './zip-entry-buffer.mjs';
import { evaluateProductHap } from './check-product-contract.mjs';
import { assertInstallerManifest, desktopBundle, desktopFacts, installerTools, sdkCommand,
  sha256, verifyDesktopIdentity } from './lib/desktop-installer.mjs';

const root = PRODUCT_ROOT;
const file = (path, name) => JSON.parse(readUniqueZipEntry(path, name).toString('utf8'));
const git = (...args) => execFileSync('git', ['-C', root, ...args], {encoding:'utf8'}).trim();
function requireClean(head) {
  if (git('rev-parse','HEAD') !== head || git('status','--porcelain=v1','--untracked-files=all')) {
    throw Error('电脑直装包要求冻结的干净源码，构建期间不得切换提交或改写输入');
  }
}

function packageDesktop() {
  const options = process.argv.slice(2);
  if (options.some(v => v !== '--release')) throw Error('参数只支持 --release');
  const release = options.includes('--release');
  const dir = resolve(root,'entry/build/desktop/outputs/desktop');
  const hapFile = join(dir,'entry-desktop-signed.hap');
  const provenance = readFileSync(join(dir,'desktop-build-provenance-signed.json'));
  const proof = JSON.parse(provenance);
  const head = git('rev-parse','HEAD');
  requireClean(head);
  const hap = readFileSync(hapFile);
  const facts = desktopFacts(file(hap,'module.json'), file(hap,'resources/rawfile/product-profile.json'),
    proof, sha256(hap), head, release);
  const issues = evaluateProductHap(hap, 'desktop', release);
  if (issues.length) throw Error(issues.join('\n'));
  const base = resolve(process.env.AMCL_INSTALLER_OUT || join(root,'build/outputs/desktop-installer'));
  // 每份不同内容单独存放，失败绝不留下可被误选的最终文件。
  const out = join(base,head,proof.hapSha256);
  mkdirSync(base,{recursive:true});
  const temp = mkdtempSync(join(base,'.pc-pack-'));
  const tools = installerTools();
  let done = false;
  try {
    const contents = join(temp,'Contents'), appDir = join(contents,desktopBundle);
    mkdirSync(appDir,{recursive:true});
    const nested = join(appDir,'entry.hap'), chain = join(temp,'chain.cer'), profile = join(temp,'embedded.p7b');
    writeFileSync(nested,hap,{flag:'wx'});
    sdkCommand(tools,tools.verifier,['verify-app','-inForm','zip','-inFile',nested,
      '-outCertChain',chain,'-outProfile',profile],temp);
    const signing = verifyDesktopIdentity(chain,profile,tools);
    if (signing.profileSha256 !== proof.signature.profileSha256) throw Error('HAP 验签收据不匹配');
    const workApp = join(temp,facts.name);
    sdkCommand(tools,tools.packer,['--mode','installer','--contents',contents,'--out-path',workApp],temp);
    const app = readFileSync(workApp);
    const member = 'Contents/'+desktopBundle+'/entry.hap';
    const names = listZipEntryNames(app);
    if (names.length !== 2 || !names.includes('manifest.json') || !names.includes(member) ||
        !readUniqueZipEntry(app,member).equals(hap)) throw Error('外层 APP 中的签名 HAP 已改变或包含额外载荷');
    assertInstallerManifest(file(app,'manifest.json'),facts);
    requireClean(head);
    if (!hap.equals(readFileSync(hapFile)) || !provenance.equals(readFileSync(join(dir,'desktop-build-provenance-signed.json')))) {
      throw Error('封装期间 HAP 或来源收据发生改变');
    }
    const report = {schema:1, format:'harmonyos-pc-installer', product:'desktop', ...facts, ...signing,
      sha256:sha256(app), sizeBytes:app.length, hapSha256:proof.hapSha256, provenanceSha256:sha256(provenance),
      packerSha256:sha256(readFileSync(tools.packer)), verifierSha256:sha256(readFileSync(tools.verifier)),
      releaseBuild:release, deviceVerified:false, published:false};
    // 先将收据和原件写入私有阶段目录，再同卷原子提交。重复执行不得覆盖历史原件。
    const staged = join(temp,'result');
    mkdirSync(staged);
    linkSync(workApp,join(staged,facts.name));
    writeFileSync(join(staged,'installer-provenance.json'),JSON.stringify(report,null,2)+'\n',{flag:'wx'});
    mkdirSync(join(base,head),{recursive:true});
    if (existsSync(out)) {
      const existing = JSON.parse(readFileSync(join(out,'installer-provenance.json')));
      if (JSON.stringify(existing)!==JSON.stringify(report) || !app.equals(readFileSync(join(out,facts.name)))) {
        throw Error('同一 HAP 已有不同的封装结果，拒绝覆盖');
      }
    } else renameSync(staged,out);
    if (statSync(join(out,facts.name)).size!==app.length || sha256(readFileSync(join(out,facts.name)))!==report.sha256) {
      throw Error('直装原件写入后校验失败');
    }
    done=true;
    console.log('[desktop-installer] PASS '+join(out,facts.name)+'\nSHA-256 '+report.sha256);
  } finally {
    // 自建 staging 目录是唯一清理范围；失败仅保留诊断用的打包现场，不持有私钥。
    if (done) rmSync(temp,{recursive:true,force:true});
    else console.error('[desktop-installer] 失败现场 '+temp);
  }
}
try { packageDesktop(); }
catch (e) { console.error('[desktop-installer] '+e.message); process.exitCode=1; }
