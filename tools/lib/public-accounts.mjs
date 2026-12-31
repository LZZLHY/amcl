import fs from 'node:fs';
import { createHash } from 'node:crypto';
import path from 'node:path';
import { execFileSync } from 'node:child_process';

// 拒绝整个错误来源。仅跳过几个文件会把登录按钮、生成契约和启动调用留在公开项目里。
const privatePath = /(?:^|\/)(?:authlib\/|offline-account\/|(?:OfflineAccount(?:\.test)?|AuthlibInjector\w*|Yggdrasil\w*|OfflineAppearance\w*|Appearance(?:Library|Png|Types))\.ets$|authlib[-_]injector[^/]*\.jar$)/i;
const accountCode = /\b(?:OfflineAccount|AuthlibInjector\w*|YggdrasilApi|AUTHLIB_INJECTOR|(?:own|release)OfflineAppearance|OfflineAppearance\w*|setAuthlibInjector|addOfflinePlayer|choosePlayerRole|readPlayerRoles|saveOfflineAppearance|importAppearanceImage|requestRemoveAppearanceAsset|discardOfflineAppearance|readOfflineAppearance)\b|AccountType\s*\.\s*OFFLINE\b|['"]accounts\.addOffline['"]|['"](?:legacy|mojang)['"]\s*,?\s*\/\/\s*(?:离线|第三方)|['"]provider['"]\s*:\s*['"]authlib['"]/i;
const sourceText = /\.(?:ets|ts|js|mjs|cjs|cpp|h|java|json5?|lock|yaml|yml|xml)$/i;
// 负向回归主动尝试并拒绝旧能力，构建基线包含历史文件名。只认可已核对的完整内容，不能单凭测试路径跳过检查。
// 用 LF 计算，保证 Windows 开发树与 Linux CI 一致，修改这些回归时需重新审阅。
const reviewedChecks = new Map([
  ['scripts/test-offline-appearance-real-authlib.mjs', new Set(['83788cf58269ea1d3d8f8ce3f78be4e384f44a44aca8bb69588bad7ba2995bf9'])],
  ['scripts/check-launcher-skill-coverage.mjs', new Set(['bb196e514b7fad717d956a248907100dd92da6bdf04dfd96cbf538f4cc423628'])],
  // 第二份只增加账号未就绪、打开外观和轮询授权的断言。两份均要求撤销的登录入口失败且未写账号。
  ['scripts/test-player-skill-accounts-layout.mjs', new Set([
    '766fc6b6f95001279fe505889e1d12627df47bd77bfa142b138029624bf1bac0',
    '73815901442c0a677620776c3d9b319f6526fe62b592e3f19da1b0acd9fdc64d',
  ])],
  ['scripts/test-offline-appearance-runtime.mjs', new Set(['25eb9260b8cac7c2a49d237a22d35cd7ad3c3e819aa37c85e9f478e397cb337c', '2cca5c072b00733ac3cf75058c4efaf6d59573820e5bc57c94653aa630e3bed3'])],
  // 三份清单只有历史 CI 路径指向旧账户文件。末份仅撤销注释行数检查，登录入口仍逐项拒绝。
  ['config/build-gate-baseline.json', new Set(['1dbc968f9b859333f1215cba1c53b02fb0092e8c5bb4ae99c362916ee71f9f43', 'e226673f62fca457b9ffefbcd1a740858263a82011256cb12d8989cc9665f6ab',
    '5d70a3325dee87f05867f7474b31c8b7eaed6aff9627a40ba0e86a2665c9ffed'])],
]);

/** 只检查应用源、生成物和输入。历史版本说明、拒绝规则及仓库维护文档没有登录能力。 */
export function assertPublicAccountFile(name, read) {
  const reject = () => { throw new Error('Microsoft-only public source required: ' + name); };
  if (privatePath.test(name)) reject();
  if (name === 'SOURCE_SNAPSHOT.json' || name === 'entry/src/main/resources/rawfile/changelog.json') return;
  if (!sourceText.test(name) && !/^entry\/skills\/.*\.md$/i.test(name)) return;
  const text = read().toString('utf8');
  if (reviewedChecks.get(name)?.has(createHash('sha256').update(text.replace(/\r\n/g,'\n')).digest('hex'))) return;
  if (accountCode.test(text) || (name === 'deps.lock' && /authlib[-_]injector/i.test(text))) reject();
  if (name === 'account/src/main/ets/Account.ets') {
    const types = text.match(/enum\s+AccountType\s*\{([^}]+)\}/)?.[1]?.replace(/\/\/[^\n]*/g,'').trim();
    if (!/^MICROSOFT\s*=\s*['"]msa['"]\s*,?$/.test(types ?? '')) reject();
  }
  if (name === 'config/launcher-skill/account-layout.json') {
    const login = JSON.parse(text).find(item => item.name === 'beginPlayerLogin');
    const providers = login?.args?.find(arg => arg.name === 'provider')?.enum;
    if (JSON.stringify(providers) !== '["microsoft"]') reject();
  }
}

/** 候选和最终 CI 同时核对实际交付树，防止手工修改绕过导出器。 */
export function checkPublicAccounts(root) {
  const names = execFileSync('git', ['-C', root, 'ls-files', '-z', '--cached', '--others', '--exclude-standard', '--', 'MyApplication/'],
    { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 }).split('\0').filter(Boolean);
  for (const full of names) {
    const name = full.slice('MyApplication/'.length);
    assertPublicAccountFile(name, () => fs.readFileSync(path.join(root,full)));
  }
}
