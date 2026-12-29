#!/usr/bin/env node
/**
 * 审核 Pages 实际要发布的静态更新数据。推荐按产品/通道独立存在，日志 latest 只描述
 * 展示顺序；旧 update.json 只与 sideload stable 的原件身份对应。此工具不联网、不改头。
 */
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const PRODUCTS = ['sideload', 'desktop'];
const CHANNELS = ['stable', 'preview'];
const VERSION = /^\d+\.\d+\.\d+(?:-(?:pre[1-9]\d*|(?:alpha|beta|rc|pre)\.\d+))?$/;
// 四段阶段来自精确发行，三段客户端只能停留在过渡版及旧历史，不得收到四段标签。
const FOUR = /^(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.[1-9]\d*$/;
const HASH = /^[a-f0-9]{64}$/;

/** 结构断言集中保留字段语境，坏文件必须让 CI 失败，不能把解析失败当作没有推荐。 */
function requireValue(condition, message) { if (!condition) throw new Error(message); }
function object(value) { return value !== null && typeof value === 'object' && !Array.isArray(value); }
/** 公开快照不依赖私仓解析器。区分同号测试、正式标签，禁止缺少阶段声明的应用源码。 */
export function releaseTag(app) {
  const name=app.versionName;
  if (VERSION.test(name)) return 'v'+name;
  requireValue(FOUR.test(name) && name.split('.').every(n=>Number.isSafeInteger(Number(n))) &&
    ['stable','preview'].includes(app.releaseKind),'invalid four-part release identity');
  return 'v'+name+(app.releaseKind==='preview'?'-beta':'');
}
function stage(name) { return name.includes('-'); }
function releaseIdentity(value) {
  return object(value) && Number.isSafeInteger(value.versionCode) && value.versionCode > 0 &&
    typeof value.versionName === 'string' && value.versionName.length <= 80 && value.tag===releaseTag(value);
}

/** 限制输入体积并拒绝链接，避免稀疏发布夹具意外读取仓库外的文件。 */
function readJson(root, relative, limit) {
  const file = path.join(root, relative), stat = fs.lstatSync(file);
  requireValue(stat.isFile() && !stat.isSymbolicLink() && stat.size > 0 && stat.size <= limit, `${relative}: invalid file`);
  return JSON.parse(fs.readFileSync(file, 'utf8'));
}

/**
 * 验证一个准确推荐，而不是从日志或文件时间推断最新。历史兼容清单允许没有 delivery；
 * 一旦有 delivery，就完整核对所有资产与推荐身份，不让损坏的新字段被旧兼容分支吞掉。
 */
function validateManifest(manifest, product, channel, label, { legacy = false, protocol = 1 } = {}) {
  requireValue(object(manifest), `${label}: manifest object required`);
  requireValue(Number.isSafeInteger(manifest.versionCode) && manifest.versionCode > 0, `${label}: invalid code`);
  const four=FOUR.test(manifest.versionName);
  requireValue(typeof manifest.versionName==='string' && (VERSION.test(manifest.versionName) || (four && label.startsWith('updates/v4/'))),label+': invalid version');
  requireValue(manifest.tag===releaseTag(manifest),label+': tag/version mismatch');
  const beta=four?manifest.releaseKind==='preview':stage(manifest.versionName);
  requireValue(!beta || channel==='preview',label+': stable must not contain prerelease');
  requireValue((!four && manifest.prerelease===undefined) || manifest.prerelease===beta,label+': prerelease mismatch');
  if (four) {
    const {serial,baseSerial}=manifest;
    requireValue([serial,baseSerial].every(n=>Number.isSafeInteger(n)&&n>0&&n<=2147483647) &&
      serial-baseSerial===Number(manifest.versionName.split('.')[3]) && manifest.versionCode===(beta?baseSerial:serial),
      label+': invalid release serial');
    // 跨轮白名单决定是否可以直接签装测试包，校验其作用域，不能在静态副本中扩大发行资格。
    const approved=manifest.upgradeFrom??[];
    requireValue(Array.isArray(approved) && approved.length<=16 && new Set(approved).size===approved.length &&
      approved.every(key=>{
        const match=typeof key==='string' && /^(sideload|desktop|desktop-app):(v[^:]+):([1-9]\d*)$/.exec(key);
        if(!beta || !match || Number(match[3])>=baseSerial)return false;
        const name=match[2].slice(1).replace(/-beta$/,'');
        return (VERSION.test(name) && match[2]==='v'+name) || (FOUR.test(name) && name.split('.').every(n=>Number.isSafeInteger(Number(n))));
      }),label+': invalid cross-release approval');
  }
  requireValue(manifest.updateChannel === channel || (legacy && manifest.updateChannel === undefined), `${label}: wrong channel`);
  requireValue(!['developer', 'dev'].includes(manifest.releaseKind ?? manifest.releaseType), `${label}: developer is manual only`);
  const projection = { ...(four?{releaseKind:manifest.releaseKind,serial:manifest.serial,baseSerial:manifest.baseSerial}:{}), versionCode: manifest.versionCode, versionName: manifest.versionName, tag: manifest.tag };
  if (manifest.delivery === undefined) {
    requireValue(legacy, `${label}: published product feed requires delivery`);
    return projection;
  }
  requireValue(manifest.delivery.schema === 1 && manifest.delivery.ready === true && Array.isArray(manifest.delivery.assets) && manifest.delivery.assets.length > 0,
    `${label}: delivery is not ready`);
  requireValue((manifest.delivery.protocol??1)===protocol,`${label}: delivery protocol/path mismatch`);
  requireValue(legacy || manifest.delivery.assets.length === 1, `${label}: product feed must contain exactly one asset`);
  requireValue(typeof manifest.publicationId === 'string' &&
    (legacy ? /^[A-Za-z0-9._:-]{1,128}$/.test(manifest.publicationId) : HASH.test(manifest.publicationId)), `${label}: publication identity missing or invalid`);
  const seen = new Set();
  for (const asset of manifest.delivery.assets) {
    requireValue(object(asset) && PRODUCTS.includes(asset.product) && !seen.has(asset.product), `${label}: ambiguous product asset`);
    seen.add(asset.product);
    requireValue(asset.versionCode === manifest.versionCode && asset.versionName === manifest.versionName && asset.tag === manifest.tag,
      `${label}: asset version mismatch`);
    requireValue(HASH.test(asset.sha256) && Number.isSafeInteger(asset.sizeBytes) && asset.sizeBytes > 0, `${label}: invalid asset identity`);
    if(four)requireValue(asset.releaseKind===manifest.releaseKind && asset.audit?.releaseKind===manifest.releaseKind &&
      asset.audit.versionName===manifest.versionName && asset.audit.versionCode===manifest.versionCode &&
      asset.audit.product===asset.product,label+': HAP release kind mismatch');
    const named = 'amcl-'+manifest.tag+'-'+asset.product+'-unsigned.hap';
    const old = `amcl-v${manifest.versionName}-unsigned.hap`;
    requireValue(asset.name === named || (!four && asset.product === 'sideload' && asset.legacyUniversal === true && asset.name === old), `${label}: wrong asset name`);
    requireValue(asset.url === `https://github.com/LZZLHY/amcl/releases/download/${manifest.tag}/${asset.name}`, `${label}: wrong GitHub original`);
    if (protocol===2 || asset.websiteUrl !== undefined) requireValue(asset.websiteUrl === `https://amcl.lovedhy.cn/api/packages/files/${asset.sha256}/${encodeURIComponent(asset.name)}`,
      `${label}: wrong website content identity`);
    requireValue(Array.isArray(asset.mirrors) && (protocol===2 || asset.mirrors.some(mirror => object(mirror) && mirror.ready === true)), `${label}: no historical ready mirror receipt`);
    if (asset.product === product) Object.assign(projection, {
      publicationId: manifest.publicationId, sha256: asset.sha256, sizeBytes: asset.sizeBytes,
      name: asset.name, url: asset.url, websiteUrl: asset.websiteUrl ?? '', legacyUniversal: asset.legacyUniversal === true,
    });
  }
  requireValue(seen.has(product), `${label}: expected product is missing`);
  return projection;
}

/** 完整检查当前导出集合；缺省产品不补占位文件，不把不同产品的日志进度强行绑定。 */
export function validateUpdateFeeds(root) {
  root = fs.realpathSync(root);
  const update = readJson(root, 'update.json', 256 * 1024);
  const changelog = readJson(root, 'changelog.json', 8 * 1024 * 1024);
  const legacy = validateManifest(update, 'sideload', 'stable', 'update.json', { legacy: true });
  requireValue(releaseIdentity(changelog.latest) && Array.isArray(changelog.releases) && changelog.releases.length > 0, 'changelog: missing releases or invalid latest');
  // 归档允许同号测试和正式并存，相同标签只能有一条，四段记录必须携带明确类型和实际流水。
  const tags=new Set();
  for(const release of changelog.releases) {
    requireValue(releaseIdentity(release) && !tags.has(release.tag),'changelog: invalid or duplicate release tag');
    tags.add(release.tag);
    if(FOUR.test(release.versionName))requireValue(release.prerelease===(release.releaseKind==='preview') &&
      Number.isSafeInteger(release.baseSerial) && release.baseSerial>0 && Number.isSafeInteger(release.serial) &&
      release.serial-release.baseSerial===Number(release.versionName.split('.')[3]) &&
      release.versionCode===(release.prerelease?release.baseSerial:release.serial),'changelog: inconsistent four-part release');
  }
  const hasRelease = identity => changelog.releases.some(release => releaseIdentity(release) && release.versionName === identity.versionName &&
    release.versionCode === identity.versionCode && release.tag === identity.tag &&
    (!identity.releaseKind || (release.releaseKind===identity.releaseKind && release.serial===identity.serial && release.baseSerial===identity.baseSerial)));
  requireValue(hasRelease(changelog.latest), 'changelog: latest is not a published release');
  requireValue(hasRelease(legacy), 'update.json: stable release missing from changelog');
  const checked = ['update.json'];
  const identities = [legacy];
  const updates = path.join(root, 'updates');
  if (fs.existsSync(updates)) {
    requireValue(fs.lstatSync(updates).isDirectory() && !fs.lstatSync(updates).isSymbolicLink(), 'updates: invalid directory');
    // v2与旧入口各自绑定自己的真实头；兼容入口可以停留在此前有镜像的发行。
    const roots=[{directory:updates,prefix:'updates',protocol:1}];
    const modern=path.join(updates,'v2');
    if(fs.existsSync(modern)){
      requireValue(fs.lstatSync(modern).isDirectory()&&!fs.lstatSync(modern).isSymbolicLink(),'updates/v2: invalid directory');
      roots.push({directory:modern,prefix:'updates/v2',protocol:2});
    }
    const current=path.join(updates,'v4'),pairs=new Map();
    if(fs.existsSync(current)){
      requireValue(fs.lstatSync(current).isDirectory()&&!fs.lstatSync(current).isSymbolicLink(),'updates/v4: invalid directory');
      roots.push({directory:current,prefix:'updates/v4',protocol:2});
    }
    for(const scope of roots)for (const entry of fs.readdirSync(scope.directory, { withFileTypes: true })) {
      if(scope.protocol===1&&['v2','v4'].includes(entry.name))continue;
      requireValue(entry.isDirectory() && !entry.isSymbolicLink() && PRODUCTS.includes(entry.name), 'updates: unknown product');
      const directory = path.join(scope.directory, entry.name);
      for (const file of fs.readdirSync(directory, { withFileTypes: true })) {
        const channel = file.name.replace(/\.json$/, '');
        requireValue(file.isFile() && !file.isSymbolicLink() && file.name === channel + '.json' && CHANNELS.includes(channel), 'updates: unknown channel or entry');
        const relative = `${scope.prefix}/${entry.name}/${file.name}`;
        const candidate = readJson(root, relative, scope.prefix==='updates/v4'?8191:256*1024);
        const identity = validateManifest(candidate, entry.name, channel, relative,{protocol:scope.protocol});
        requireValue(hasRelease(identity), `${relative}: published release missing from changelog`);
        if (scope.protocol===1 && entry.name === 'sideload' && channel === 'stable') {
          // 旧入口只有在同一正式原件时才可继续服务；notes/date 的兼容展示投影允许不同。
          for (const key of Object.keys(identity)) requireValue(legacy[key] === identity[key], `update.json: differs from sideload stable (${key})`);
        }
        if(scope.protocol===2) {
          const pair=pairs.get(entry.name)??{};
          pair[(scope.prefix==='updates/v4'?'current':'compat')+channel]=identity;
          pairs.set(entry.name,pair);
        }
        checked.push(relative);
        identities.push(identity);
      }
    }
    // 四段入口和旧版入口按产品成对核实，防止只提交 stable 或把过期测试版带回 Pages。
    for(const [product,p] of pairs){
      const s=p.currentstable,b=p.currentpreview;
      if (!(s||b)) {
        requireValue(p.compatstable?.tag!=='v1.0.10',product+': bridge requires four-part readers');
        continue;
      }
      requireValue(s&&b,product+': both subscription feeds required');
      // 过渡版发布前先同步现有正式版，两个读者此时读同一三段推荐。
      const bridge=s.releaseKind || b.releaseKind ? 'v1.0.10' : s.tag;
      for(const old of [p.compatstable,p.compatpreview]){
        requireValue(old && old.tag===bridge && old.sha256===p.compatstable.sha256 && old.versionCode===p.compatstable.versionCode,
          product+': keep the 1.0.10 bridge');
      }
      if (!s.releaseKind) requireValue(s.sha256===p.compatstable.sha256 &&
        s.versionCode===p.compatstable.versionCode,product+': bridge original differs between readers');
      if(s.releaseKind)requireValue(s.versionCode>p.compatstable.versionCode && s.baseSerial>=p.compatstable.versionCode,
        product+': four-part release predates bridge');
      const n=s.versionName.split('.').map(Number),t=b.versionName.split('.').map(Number);
      const newer=t[0]>n[0] || (t[0]===n[0] && (t[1]>n[1] || (t[1]===n[1] && t[2]===n[2]+1)));
      requireValue((s.tag===b.tag && s.sha256===b.sha256 && s.versionCode===b.versionCode) ||
        (b.releaseKind==='preview' && newer && b.versionCode===s.versionCode),product+': stale preview recommendation');
    }
  }
  return { schemaVersion: 1, ok: true, checked, identities, latestLogVersion: changelog.latest.versionName, legacyStableVersion: update.versionName };
}

/**
 * 公开源码对应它自己的实际发行，不一定对应 sideload stable 或全局日志 latest。
 * 随包日志是该源码构建时的冻结快照，后续新增其它产品/预览日志不能倒逼旧包改变字节。
 */
export function validatePublishedSourceVersion(app, bundledChangelog, publicChangelog, feedReport) {
  const matches = value => object(value) && value.versionCode === app.versionCode &&
    value.versionName === app.versionName && value.tag === releaseTag(app);
  requireValue(Array.isArray(feedReport.identities) && feedReport.identities.some(matches), 'source version does not match any published product recommendation');
  requireValue(Array.isArray(publicChangelog.releases) && publicChangelog.releases.some(matches), 'source version is absent from published changelog');
  requireValue(matches(bundledChangelog.latest) && Array.isArray(bundledChangelog.releases) && bundledChangelog.releases.some(matches),
    'bundled changelog is not bound to the source release');
}

/** CLI 只接受明确的仓库根；JSON 报告可供 CI 审核，不存在跳过断言的开关。 */
if (process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1])) {
  try {
    const args = process.argv.slice(2);
    requireValue(args.length === 2 && args[0] === '--root', 'Usage: node tools/validate-update-feeds.mjs --root <repository>');
    console.log(JSON.stringify(validateUpdateFeeds(args[1])));
  } catch (error) { console.error(error.message); process.exitCode = 1; }
}
