/** R0回归执行真实原子writer/HUKS/Vault，只有FileIO和硬件密钥接口替换；不触及真实密钥或账号。 */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import compiler from './lib/ets-compiler.mjs';
import { PROJECT_ROOT, workspaceTempRoot } from './lib/workspace-paths.mjs';

/** 每个夹具拥有唯一外置目录；短写/同步错误仅作用于受控平台接口，生产业务从源码直接加载。 */
function fixture({ shortWrite = Infinity, failAt = '', randomId } = {}) {
  const parent = workspaceTempRoot();
  const directory = fs.mkdtempSync(path.join(parent, 'amcl-update-storage-')).replaceAll('\\', '/');
  const modules = new Map(), keyMap = new Map(), sessions = new Map();
  const directoryDescriptors = new Map();
  let nextDirectoryDescriptor = -100;
  const state = { writeCount: 0, renamed: 0, generated: 0, aborted: 0, hasFailure: false, finishFailure: false, observed: [] };
  const files = {
    OpenMode: { READ_ONLY: 0, WRITE_ONLY: 1, CREATE: 64, NOFOLLOW: 131072 },
    accessSync: fs.existsSync, readTextSync: p => fs.readFileSync(p, 'utf8'),
    lstatSync(p) { return fs.lstatSync(p); },
    statSync(p) { const s = directoryDescriptors.has(p) ? fs.statSync(directoryDescriptors.get(p)) : typeof p === 'number' ? fs.fstatSync(p) : fs.statSync(p); return { size: s.size, isFile: () => s.isFile() }; },
    mkdirSync(p, recursive = false) { fs.mkdirSync(p, { recursive }); },
    openSync(p, mode = 0) {
      // Windows不能用Node打开目录fd；这里只替换OHOS明确支持的目录I/O边界，失败仍可单独注入。
      if (fs.existsSync(p) && fs.statSync(p).isDirectory()) { const fd = nextDirectoryDescriptor--; directoryDescriptors.set(fd, p); return { fd }; }
      return { fd: fs.openSync(p, mode === 0 ? 'r' : 'w') };
    },
    closeSync(f) { const fd = typeof f === 'number' ? f : f.fd; if (directoryDescriptors.has(fd)) directoryDescriptors.delete(fd); else fs.closeSync(fd); },
    writeSync(fd, data) {
      state.writeCount++;
      if (failAt === 'write') throw new Error('ENOSPC');
      if (failAt === 'zero') return 0;
      const bytes = Buffer.from(data);
      return fs.writeSync(fd, bytes, 0, Math.min(bytes.length, shortWrite));
    },
    fsyncSync(fd) {
      const dir = directoryDescriptors.has(fd);
      if (failAt === (dir ? 'directory-sync' : 'file-sync')) throw new Error('EIO');
      if (!dir) fs.fsyncSync(fd);
    },
    renameSync(a, b) { if (failAt === 'rename') throw new Error('EIO'); fs.renameSync(a, b); state.renamed++; },
    unlinkSync: fs.unlinkSync, rmdirSync: fs.rmdirSync, listFileSync: fs.readdirSync,
  };
  const HuksTag = { HUKS_TAG_ALGORITHM: 1, HUKS_TAG_KEY_SIZE: 2, HUKS_TAG_PURPOSE: 3, HUKS_TAG_BLOCK_MODE: 4,
    HUKS_TAG_PADDING: 5, HUKS_TAG_DIGEST: 6, HUKS_TAG_NONCE: 7, HUKS_TAG_AE_TAG: 8, HUKS_TAG_KEY_OVERRIDE: 9 };
  const property = (options, tag) => options.properties.find(p => p.tag === tag)?.value;
  const huks = { HuksTag, HuksKeyAlg: { HUKS_ALG_AES: 1 }, HuksKeySize: { HUKS_AES_KEY_SIZE_256: 256 },
    HuksKeyPurpose: { HUKS_KEY_PURPOSE_ENCRYPT: 1, HUKS_KEY_PURPOSE_DECRYPT: 2 }, HuksCipherMode: { HUKS_MODE_GCM: 1 },
    HuksKeyPadding: { HUKS_PADDING_NONE: 0 }, HuksKeyDigest: { HUKS_DIGEST_NONE: 0 },
    async hasKeyItem(alias) { if (state.hasFailure) { state.hasFailure = false; throw Object.assign(new Error('IPC failure'), { code: 12000005 }); } return keyMap.has(alias); },
    async generateKeyItem(alias, options) {
      state.observed.push(options);
      state.beforeGenerate?.(alias);
      assert.equal(property(options, HuksTag.HUKS_TAG_KEY_OVERRIDE), false, 'production must disable alias overwrite');
      if (keyMap.has(alias)) throw new Error('Alias already exists');
      state.generated++; keyMap.set(alias, crypto.randomBytes(32));
      state.afterGenerate?.(alias);
    },
    async initSession(alias) { state.sessionAliases?.push(alias); if (!keyMap.has(alias)) throw new Error('Key missing'); const handle = sessions.size + 1; sessions.set(handle, alias); return { handle }; },
    async finishSession(handle, options) {
      if (state.finishFailure) throw new Error('Hardware temporary failure');
      const alias = sessions.get(handle), key = keyMap.get(alias), nonce = Buffer.from(property(options, HuksTag.HUKS_TAG_NONCE));
      const input = Buffer.from(options.inData);
      const decrypt = property(options, HuksTag.HUKS_TAG_PURPOSE) === 2;
      const cipher = decrypt ? crypto.createDecipheriv('aes-256-gcm', key, nonce) : crypto.createCipheriv('aes-256-gcm', key, nonce);
      if (decrypt) cipher.setAuthTag(Buffer.from(property(options, HuksTag.HUKS_TAG_AE_TAG)));
      let output = Buffer.concat([cipher.update(input), cipher.final()]);
      if (!decrypt) output = Buffer.concat([output, cipher.getAuthTag()]);
      sessions.delete(handle); return { outData: new Uint8Array(output) };
    },
    async abortSession(handle) { sessions.delete(handle); state.aborted++; },
  };
  const logger = { info() {}, warn() {}, error() {} };
  const digestKit = { createRandom: () => ({ generateRandomSync: count => ({ data: new Uint8Array(crypto.randomBytes(count)) }) }),
    createMd: algorithm => { const hash = crypto.createHash(algorithm.toLowerCase()); return { async update({ data }) { hash.update(data); }, async digest() { return { data: new Uint8Array(hash.digest()) }; } }; } };
  function load(relative) {
    if (modules.has(relative)) return modules.get(relative);
    const source = fs.readFileSync(path.join(PROJECT_ROOT, relative), 'utf8');
    const js = compiler.transpileModule(source, { compilerOptions: { module: compiler.ModuleKind.CommonJS, target: compiler.ScriptTarget.ES2020 } }).outputText;
    const exports = {}; modules.set(relative, exports);
    const require = name => {
      if (name === '@kit.CoreFileKit') return { fileIo: files };
      if (name === '@kit.ArkTS') return { util: { generateRandomUUID: randomId ?? (() => crypto.randomUUID()) } };
      if (name === '@kit.CryptoArchitectureKit') return { cryptoFramework: digestKit };
      if (name === '@kit.UniversalKeystoreKit') return { huks };
      if (name === '@kit.AbilityKit') return {};
      if (name === 'commons') return { ...load('commons/src/main/ets/utils/Base64Util.ets'), ...load('commons/src/main/ets/utils/AtomicFileWriter.ets'), AppLogger: logger };
      if (name === 'account') return load('account/src/main/ets/HuksCryptoProvider.ets');
      if (name.startsWith('.')) return load(path.relative(PROJECT_ROOT, path.resolve(PROJECT_ROOT, path.dirname(relative), name + '.ets')).replaceAll('\\', '/'));
      throw new Error('Unmocked dependency: ' + name);
    };
    new Function('exports', 'require', js)(exports, require);
    return exports;
  }
  return { directory, files, state, keyMap, sessions, load,
    close() {
      // Windows递归清理只限mkdtemp独占的测试子目录，先核对物理绝对父路径与前缀。
      const resolved = fs.realpathSync(directory), base = fs.realpathSync(parent);
      assert.equal(path.dirname(resolved), base); assert(path.basename(resolved).startsWith('amcl-update-storage-'));
      fs.rmSync(resolved, { recursive: true, force: true });
    },
  };
}

test('actual writer completes short UTF-8 writes and respects binary subview boundaries', () => {
  const f = fixture({ shortWrite: 3 });
  try {
    const { AtomicFileWriter } = f.load('commons/src/main/ets/utils/AtomicFileWriter.ets');
    const output = f.directory + '/record.json';
    AtomicFileWriter.write(output, '中文🙂完整');
    assert.equal(fs.readFileSync(output, 'utf8'), '中文🙂完整'); assert(f.state.writeCount > 1);
    AtomicFileWriter.write(output, new Uint8Array([9, 1, 2, 3, 9]).subarray(1, 4));
    assert.deepEqual([...fs.readFileSync(output)], [1, 2, 3]);
    assert.deepEqual(fs.readdirSync(f.directory), ['record.json']);
  } finally { f.close(); }
});

for (const failAt of ['write', 'zero', 'file-sync', 'rename', 'directory-sync']) {
  test('actual writer classifies ' + failAt + ' without inventing a rollback', () => {
    const f = fixture({ failAt });
    try {
      const { AtomicFileWriter, AtomicWriteError } = f.load('commons/src/main/ets/utils/AtomicFileWriter.ets');
      const output = f.directory + '/record.json'; fs.writeFileSync(output, 'OLD');
      assert.throws(() => AtomicFileWriter.write(output, 'NEW'), e => e instanceof AtomicWriteError &&
        e.kind === (failAt === 'directory-sync' ? 'durability-unknown' : 'not-committed'));
      assert.equal(fs.readFileSync(output, 'utf8'), failAt === 'directory-sync' ? 'NEW' : 'OLD');
    } finally { f.close(); }
  });
}

test('temporary namespace collision preserves the other writer files', () => {
  const f = fixture({ randomId: () => 'fixed-owned-id' });
  try {
    const namespace = f.directory + '/record.json.fixed-owned-id.pending-dir'; fs.mkdirSync(namespace);
    fs.writeFileSync(namespace + '/content.pending', 'OTHER');
    const { AtomicFileWriter } = f.load('commons/src/main/ets/utils/AtomicFileWriter.ets');
    assert.throws(() => AtomicFileWriter.write(f.directory + '/record.json', 'NEW'));
    assert.equal(fs.readFileSync(namespace + '/content.pending', 'utf8'), 'OTHER');
  } finally { f.close(); }
});

test('transient HUKS existence fault never generates and later reuse decrypts the same key', async () => {
  const f = fixture();
  try {
    const { HuksAesGcm256Provider: Provider } = f.load('account/src/main/ets/HuksCryptoProvider.ets');
    const alias = 'amcl_sideload_signing_v1', old = crypto.randomBytes(32); f.keyMap.set(alias, old);
    const provider = new Provider(alias); f.state.hasFailure = true;
    assert.equal(await provider.isAvailable(), false); assert.equal(f.state.generated, 0); assert.equal(f.keyMap.get(alias), old);
    assert.equal(await provider.isAvailable(), true);
    const encrypted = await provider.encrypt('旧私钥仍可恢复', false);
    assert.equal(await new Provider(alias).decrypt(encrypted), '旧私钥仍可恢复'); assert.equal(f.state.generated, 0);
  } finally { f.close(); }
});

test('concurrent providers create once and decrypt with missing key never creates', async () => {
  const f = fixture();
  try {
    const { HuksAesGcm256Provider: Provider } = f.load('account/src/main/ets/HuksCryptoProvider.ets');
    const providers = Array.from({ length: 8 }, () => new Provider('amcl_sideload_auth_v1'));
    assert.deepEqual(await Promise.all(providers.map(p => p.isAvailable())), Array(8).fill(true)); assert.equal(f.state.generated, 1);
    await assert.rejects(new Provider('amcl_missing_key').decrypt({ iv: 'x', tag: 'x', ciphertext: 'x' }), /原密钥不存在/);
    assert.equal(f.state.generated, 1);
  } finally { f.close(); }
});

test('failed finish aborts its actual hardware session and preserves the old key', async () => {
  const f = fixture();
  try {
    const { HuksAesGcm256Provider: Provider } = f.load('account/src/main/ets/HuksCryptoProvider.ets');
    const provider = new Provider('amcl_sideload_signing_v1'); await provider.isAvailable(); f.state.finishFailure = true;
    await assert.rejects(provider.encrypt('私有测试数据'));
    assert.equal(f.state.aborted, 1); assert.equal(f.sessions.size, 0); assert.equal(f.state.generated, 1);
  } finally { f.close(); }
});

test('only verified fresh login recovers a definitely missing auth key and preserves the old ciphertext', async () => {
  const f = fixture();
  try {
    const { DeveloperAuthVault } = f.load('entry/src/main/ets/sideload/DeveloperAuthVault.ets');
    const alias = 'amcl_sideload_auth_v1';
    const credential = { schema: 1, jwt: 'fixture-verified-jwt', expiresAt: Date.now() + 60000, savedAt: Date.now() };
    const first = new DeveloperAuthVault({ filesDir: f.directory });
    await first.save(credential, () => true, true);
    const original = fs.readFileSync(f.directory + '/sideload-update/developer-auth.json', 'utf8');
    f.keyMap.delete(alias);
    const restored = new DeveloperAuthVault({ filesDir: f.directory });
    await assert.rejects(restored.save({ ...credential, jwt: '' }, () => true));
    assert.equal(f.state.generated, 1);
    assert.equal(fs.readFileSync(f.directory + '/sideload-update/developer-auth.json', 'utf8'), original);
    f.state.hasFailure = true;
    await assert.rejects(restored.save(credential, () => true, true), /IPC failure/);
    assert.equal(f.state.generated, 1);
    await restored.save(credential, () => true, true);
    assert.equal(f.state.generated, 2);
    assert.equal((await restored.read()).jwt, credential.jwt);
    const backups = fs.readdirSync(f.directory + '/sideload-update').filter(name => name.includes('.retired-'));
    assert.equal(backups.length, 1);
    assert.equal(fs.readFileSync(f.directory + '/sideload-update/' + backups[0], 'utf8'), original);
    const current = fs.readFileSync(f.directory + '/sideload-update/developer-auth.json', 'utf8');
    await restored.save({ ...credential, jwt: 'late-cancelled' }, () => false, true);
    assert.equal(fs.readFileSync(f.directory + '/sideload-update/developer-auth.json', 'utf8'), current);
  } finally { f.close(); }
});

test('user import cannot forge cloud provenance and internal binding survives actual encryption', async () => {
  const f = fixture();
  try {
    const { SigningVault } = f.load('entry/src/main/ets/sideload/SigningVault.ets');
    const vault = new SigningVault({ filesDir: f.directory });
    const material = { schema: 1, keyAlias: 'test', keyPassword: 'fake-only', storePassword: 'fake-only', signAlg: 'SHA256withECDSA',
      p12Base64: Buffer.from('test-p12').toString('base64'), certificateBase64: Buffer.from('test-cert').toString('base64'), profileBase64: Buffer.from('test-profile').toString('base64'),
      origin: 'cloud-bound', appIdentifier: 'forged' };
    await vault.importBundle(JSON.stringify(material));
    const imported = await vault.readProof(); assert.equal(imported.origin, 'imported'); assert.equal(imported.appIdentifier, '');
    const binding = { teamId: 'verified-team', appIdentifier: 'verified-app', bundleName: 'com.amcl.launcher', verifiedAt: Date.now() };
    await vault.storeVerifiedCloudMaterial(material, binding);
    const bound = await vault.readProof(); assert.equal(bound.origin, 'cloud-bound'); assert.equal(bound.appIdentifier, 'verified-app');
    assert.notEqual(imported.revision, bound.revision);
    // 交接使用同一次认证读取的内存快照，私钥与口令不再经过明文临时文件。
    const extracted = await vault.forSigning();
    assert.equal(extracted.proof.revision, bound.revision);
    assert.equal(extracted.proof.origin,'cloud-bound');assert.equal(extracted.proof.profileSha256,bound.profileSha256);
    assert.equal(extracted.material.p12Base64,material.p12Base64);
    assert.match(extracted.proof.recordId,/^[0-9a-f]{32}$/);assert.equal(extracted.proof.recordId,bound.recordId);
    assert(!fs.existsSync(f.directory + '/private/material.p12'));
    assert(fs.readdirSync(f.directory + '/sideload-update').some(name => name.includes('.retired-')));
    vault.clearTemporary(f.directory + '/private'); assert(!fs.existsSync(f.directory + '/private/config.json'));
    await assert.rejects(vault.storeVerifiedCloudMaterial(material, binding, () => { throw new Error('已取消'); }), /取消/);
    assert.equal((await vault.readProof()).revision, bound.revision);
  } finally { f.close(); }
});

test('same public certificates with new private signing configuration always change the stored revision', async () => {
  const f = fixture();
  try {
    const { SigningVault } = f.load('entry/src/main/ets/sideload/SigningVault.ets');
    const vault = new SigningVault({ filesDir: f.directory });
    const material = { schema: 1, keyAlias: 'first', keyPassword: 'fixture-only-first', storePassword: 'fixture-only-first', signAlg: 'SHA256withECDSA',
      p12Base64: Buffer.from('first test p12').toString('base64'), certificateBase64: Buffer.from('same cert').toString('base64'), profileBase64: Buffer.from('same profile').toString('base64') };
    await vault.importBundle(JSON.stringify(material)); const first = await vault.readProof();
    assert.equal((await vault.readProof()).revision, first.revision, 'read must not manufacture a new revision');
    await vault.importBundle(JSON.stringify({ ...material, keyAlias: 'second', keyPassword: 'fixture-only-second', p12Base64: Buffer.from('second test p12').toString('base64') }));
    const second = await vault.readProof();
    assert.equal(second.certificateSha256, first.certificateSha256); assert.equal(second.profileSha256, first.profileSha256);
    assert.notEqual(second.revision, first.revision); assert.notEqual(second.recordId, first.recordId);
    let checks = 0;
    await assert.rejects(vault.saveDraft({ schema: 1, id: 'a'.repeat(32), p12Base64: material.p12Base64, csr: 'fixture' }, () => { if (++checks > 1) throw new Error('已取消草稿提交'); }), /取消/);
    assert.equal(fs.existsSync(f.directory + '/sideload-update/signing-draft.json'), false);
  } finally { f.close(); }
});


/** 实际 HUKS Provider 和签名库交接，硬件接口使用每个测试独立的随机密钥。 */
const signingAlias='amcl_sideload_signing_v1';
const recoveryAlias='amcl_sideload_signing_prepare_v1';
const signedInput={schema:1,keyAlias:'test',keyPassword:'fixture-pass',storePassword:'fixture-pass',signAlg:'SHA256withECDSA',
  p12Base64:Buffer.from('fixture').toString('base64'),certificateBase64:Buffer.from('cert').toString('base64'),profileBase64:Buffer.from('profile').toString('base64')};
const renewedInput={...signedInput,p12Base64:Buffer.from('replacement').toString('base64')};
const binding={teamId:'fixture-team',appIdentifier:'fixture-app',bundleName:'com.amcl.launcher',verifiedAt:1};
async function prepareFresh(stage){
  await stage.storeVerifiedCloudMaterial(renewedInput,binding);
  stage.finishDraft();
}
async function signingCase(f,kind='both'){
  const context={filesDir:f.directory};
  const {SigningVault}=f.load('entry/src/main/ets/sideload/SigningVault.ets');
  const vault=new SigningVault(context);
  const root=f.directory+'/sideload-update',material=root+'/signing-vault.json',draft=root+'/signing-draft.json';
  if(kind!=='draft')await vault.importBundle(JSON.stringify(signedInput));
  if(kind!=='material')await vault.saveDraft({...signedInput,id:'a'.repeat(32),csr:'fixture'});
  const history=[material,draft].filter(fs.existsSync).map(file=>[file,fs.readFileSync(file)]);
  const originalKey=f.keyMap.get(signingAlias);
  f.state.sessionAliases=[];
  return {vault,SigningVault,context,root,material,draft,history,originalKey,
    unchanged(){for(const [file,bytes]of history)assert.deepEqual(fs.readFileSync(file),bytes);},
    retained(){for(const [file,bytes]of history){
      const archived=fs.readdirSync(root).filter(name=>name.startsWith(path.basename(file)+'.lost-key-'));
      assert.equal(archived.length,1);assert.deepEqual(fs.readFileSync(root+'/'+archived[0]),bytes);
    }}};
}

test('签名恢复不能跨到账号主密钥、登录域或其他密钥，原有状态和普通首次初始化仍有效',async()=>{
  const f=fixture();
  try{
    const {HuksAesGcm256Provider:Provider}=f.load('account/src/main/ets/HuksCryptoProvider.ets');
    for(const alias of ['amcl_account_master_v1','amcl_sideload_auth_v1',recoveryAlias]){
      const p=new Provider(alias);
      await assert.rejects(p.createMissingSigningKey(()=>assert.fail('cross-domain callback')),/不属于签名/);
      assert.equal(f.keyMap.has(alias),false);
      const encrypted=await p.encrypt('normal');assert.equal(await p.decrypt(encrypted),'normal');
    }
    const c=await signingCase(f);
    assert.equal(await c.vault.recoverMissingKey(c.context,()=>{},async()=>assert.fail('healthy key')),false);
    c.unchanged();
    assert.equal((await c.vault.readProof()).origin,'imported');
  }finally{f.close();}
});

for(const kind of ['material','draft','both']){
  test('缺钥后仅归档原密文，原路径原别名可读取新材料 '+kind,async()=>{
    const f=fixture();
    try{
      const c=await signingCase(f,kind);
      const account=crypto.randomBytes(32); f.keyMap.set('amcl_account_master_v1',account);
      f.keyMap.delete(signingAlias);
      let prepares=0;
      const ok=await c.vault.recoverMissingKey(c.context,()=>{},async stage=>{
        prepares++;c.unchanged();
        assert.equal(stage.available(),false);assert.equal(await stage.readDraft(),undefined);
        await prepareFresh(stage);c.unchanged();assert(!f.keyMap.has(signingAlias));
      });
      assert.equal(ok,true);assert.equal(prepares,1);c.retained();
      // 正式别名只用于加密新记录并回读同一份新密文，不用新密钥解旧库或旧草稿。
      assert.equal(f.state.sessionAliases.filter(alias=>alias===signingAlias).length,2);
      assert.notDeepEqual(f.keyMap.get(signingAlias),c.originalKey);assert.equal(f.keyMap.get('amcl_account_master_v1'),account);
      assert.equal(fs.existsSync(c.draft),false);
      const envelope=JSON.parse(fs.readFileSync(c.material,'utf8'));
      assert.deepEqual(Object.keys(envelope).sort(),['ciphertext','iv','tag']);
      assert.equal(fs.existsSync(c.root+'/signing-recovery/signing-vault.json'),false);
      const {HuksAesGcm256Provider:Provider}=f.load('account/src/main/ets/HuksCryptoProvider.ets');
      const opened=JSON.parse(await new Provider(signingAlias).decrypt(envelope));
      assert.equal(opened.schema,2);assert.equal(opened.material.p12Base64,renewedInput.p12Base64);
      assert.equal(opened.proof.origin,'cloud-bound');assert.equal(opened.proof.appIdentifier,binding.appIdentifier);
      const reopened=new c.SigningVault(c.context);
      assert.equal((await reopened.readProof()).revision,opened.proof.revision);
      assert.equal(await reopened.recoverMissingKey(c.context,()=>{},prepareFresh),false);
      assert(!fs.readFileSync(c.material,'utf8').includes('fixture-pass'));
    }finally{f.close();}
  });
}

for(const cause of ['transient','invalid-envelope','wrong-tag','expired-auth','cancelled','delayed-key','competing-key','partial-rename','replaced-record']){
  test('签名恢复拒绝提交并保留旧状态 '+cause,async()=>{
    const f=fixture();
    try{
      const c=await signingCase(f);
      if(cause!=='transient'&&cause!=='wrong-tag')f.keyMap.delete(signingAlias);
      if(cause==='transient')f.state.hasFailure=true;
      if(cause==='invalid-envelope'||cause==='wrong-tag'){
        const blob=JSON.parse(fs.readFileSync(c.material,'utf8'));
        blob.tag=cause==='invalid-envelope'?'???'+blob.tag:Buffer.alloc(16,7).toString('base64');
        fs.writeFileSync(c.material,JSON.stringify(blob));c.history[0][1]=fs.readFileSync(c.material);
      }
      let calls=0,cancelled=false;
      if(cause==='competing-key')f.state.beforeGenerate=alias=>{if(alias===signingAlias)f.keyMap.set(alias,c.originalKey);};
      if(cause==='partial-rename'){
        const rename=f.files.renameSync;
        f.files.renameSync=(a,b)=>{if(a===c.material)throw Error('fault between records');rename(a,b);};
      }
      const run=()=>c.vault.recoverMissingKey(c.context,()=>{if(cancelled)throw Error('revoked');},async stage=>{
        calls++;
        if(cause==='expired-auth')throw Error('fixture authentication expired');
        await prepareFresh(stage);
        if(cause==='cancelled')cancelled=true;
        if(cause==='delayed-key')f.keyMap.set(signingAlias,c.originalKey);
        if(cause==='replaced-record'){
          const newer=fs.readFileSync(c.draft);fs.writeFileSync(c.material,newer);c.history[0][1]=newer;
        }
      });
      if(cause==='wrong-tag'){
        assert.equal(await run(),false);await assert.rejects(c.vault.readProof());
      }else await assert.rejects(run());
      c.unchanged();
      assert.equal(calls,['transient','wrong-tag','invalid-envelope'].includes(cause)?0:1);
      if(['competing-key','delayed-key','transient','wrong-tag'].includes(cause))assert.equal(f.keyMap.get(signingAlias),c.originalKey);
      else assert(!f.keyMap.has(signingAlias));
    }finally{f.close();}
  });
}

test('签名恢复的并发实例不能插队写入，取消后保留旧材料且允许重试',async()=>{
  const f=fixture();
  try{
    const c=await signingCase(f);f.keyMap.delete(signingAlias);
    const other=new c.SigningVault(c.context);
    await assert.rejects(c.vault.recoverMissingKey(c.context,()=>{},async stage=>{
      await assert.rejects(other.recoverMissingKey(c.context,()=>{},prepareFresh),/恢复/);
      await assert.rejects(other.importBundle(JSON.stringify(signedInput)),/恢复/);
      assert.throws(()=>other.invalidate(),/恢复/);
      await stage.saveDraft({...signedInput,id:'e'.repeat(32),csr:'fixture'});throw Error('cancel');
    }),/cancel/);
    c.unchanged();
    assert.equal(await other.recoverMissingKey(c.context,()=>{},async stage=>{
      assert.equal((await stage.readDraft()).id,'e'.repeat(32));await prepareFresh(stage);
    }),true);c.retained();
  }finally{f.close();}
});

// 刚创建密钥但确认文件的第二次原子替换未完成。冷启动不因别名存在认领旧件或向云端重复申请。
for (const mode of ['resume','original-back','changed','busy','stage-gone','wrong-batch','cancelled','key-changed']) {
 test('签名交接第二次落盘中断 '+mode,async()=>{
  const f=fixture();
  try {
   const c=await signingCase(f); f.keyMap.delete(signingAlias);
   const marker=c.root+'/signing-key-loss.json',rename=f.files.renameSync;
   let n=0,calls=0;
   f.files.renameSync=(a,b)=>{if(b===marker&&++n===2)throw Error('ENOSPC');rename(a,b);};
   await assert.rejects(c.vault.recoverMissingKey(c.context,()=>{},prepareFresh),
     e=>n===2&&e.name==='AtomicWriteError'&&e.kind==='not-committed'&&e.published===false);
   c.retained();assert(!fs.existsSync(c.material));assert(f.keyMap.has(signingAlias));
   assert.equal(JSON.parse(fs.readFileSync(marker,'utf8')).keyCreated,false);
   const restarted=new c.SigningVault(c.context);
   const stageFile=c.root+'/signing-recovery/signing-vault.json';
   let active=true;
   const retry=key=>restarted.recoverMissingKey(c.context,()=>{if(!active)throw Error('cancelled');},async stage=>{
     calls++;await prepareFresh(stage);
     if(mode==='cancelled')active=false;
     if(mode==='key-changed')f.keyMap.set(signingAlias,crypto.randomBytes(32));
   },key);
   if(mode==='original-back'){
    f.keyMap.set(signingAlias,c.originalKey);
    assert.equal(await retry(),false);c.unchanged();assert.equal(calls,0);
    assert.equal((await restarted.readProof()).origin,'imported');assert(!fs.existsSync(marker));return;
   }
   if(mode==='stage-gone'){
    fs.unlinkSync(stageFile);await assert.rejects(retry());assert.equal(calls,0);c.retained();return;
   }
   if(mode==='changed'){
    fs.writeFileSync(marker,JSON.stringify({...JSON.parse(fs.readFileSync(marker,'utf8')),materialHash:'e'.repeat(64)}));
    await assert.rejects(retry(),/不一致/);assert.equal(calls,0);c.retained();return;
   }
   let offered='';
   await assert.rejects(retry(),e=>{offered=e.retryKey;return !!offered&&e.message.includes('重试更新');});
   assert.equal(calls,0);c.retained();
   if(mode==='wrong-batch'||mode==='busy'){
    if(mode==='busy')f.state.finishFailure=true;
    await assert.rejects(retry(mode==='wrong-batch'?'different':offered));
    assert.equal(calls,0);c.retained();return;
   }
   if(mode==='cancelled'||mode==='key-changed'){
    await assert.rejects(retry(offered));assert.equal(calls,1);assert(!fs.existsSync(c.material));c.retained();return;
   }
   const alias=f.keyMap.get(signingAlias);
   assert.equal(await retry(offered),true);assert.equal(calls,1);assert.equal(f.keyMap.get(signingAlias),alias);
   const proof=await restarted.readProof();assert.equal(proof.origin,'cloud-bound');
   assert.equal(await restarted.finishKeyLoss(proof,()=>{}),false);
   c.retained();assert(!fs.existsSync(marker));assert(!fs.existsSync(stageFile));
   assert.equal(await retry(),false);assert.equal(calls,1);
  }finally{f.close();}
 });
}

// 平台可能在创建完成后丢失响应。恢复时若第二次在发布后中断，不能再次申请或删除原件。
for(const kind of ['material','draft','both']){
 test('密钥创建回包丢失且发布后清单未删 '+kind,async()=>{
  const f=fixture();
  try {
   const c=await signingCase(f,kind);f.keyMap.delete(signingAlias);
   f.state.afterGenerate=alias=>{if(alias===signingAlias)throw Error('IPC response lost');};
   let key='';
   await assert.rejects(c.vault.recoverMissingKey(c.context,()=>{},prepareFresh),e=>!!(key=e.retryKey));
   c.retained();assert(!fs.existsSync(c.material));assert(!fs.existsSync(c.draft));
   const ticket=c.root+'/signing-key-loss.json',unlink=f.files.unlinkSync;
   f.files.unlinkSync=p=>{if(p===ticket)throw Error('interruption after publish');unlink(p);};
   const next=new c.SigningVault(c.context);
   await assert.rejects(next.recoverMissingKey(c.context,()=>{},prepareFresh,key),/after publish/);
   const proof=await next.readProof();c.retained();
   assert.equal(await next.finishKeyLoss(proof,()=>{}),false);
   f.files.unlinkSync=unlink;
   const reboot=new c.SigningVault(c.context);
   assert.equal(await reboot.recoverMissingKey(c.context,()=>{},async()=>assert.fail('unexpected network')),false);
   c.retained();assert(!fs.existsSync(ticket));assert.equal((await reboot.readProof()).revision,proof.revision);
  }finally{f.close();}
 });
}

for(const point of ['after-key','cipher-failure','publish-failure']){
  test('密钥已创建但正式文件未提交，重开仅用加密暂存重新核实 '+point,async()=>{
    const f=fixture();
    try{
      const c=await signingCase(f);f.keyMap.delete(signingAlias);
      if(point==='publish-failure'){
        const rename=f.files.renameSync;let fail=true;
        f.files.renameSync=(a,b)=>{if(fail&&b===c.material){fail=false;throw Error('ENOSPC');}rename(a,b);};
      }
      const guard=()=>{
        if(!f.keyMap.has(signingAlias))return;
        if(point==='after-key')throw Error('late cancellation');
        if(point==='cipher-failure')f.state.finishFailure=true;
      };
      await assert.rejects(c.vault.recoverMissingKey(c.context,guard,prepareFresh));
      assert(!fs.existsSync(c.material));assert(!fs.existsSync(c.draft));c.retained();
      const key=f.keyMap.get(signingAlias);assert(key);
      const stageFile=c.root+'/signing-recovery/signing-vault.json';
      assert(!fs.readFileSync(stageFile,'utf8').includes('fixture-pass'));
      f.state.finishFailure=false;
      const fresh=new c.SigningVault(c.context);let authorized=0;
      await assert.rejects(fresh.recoverMissingKey(c.context,()=>{},async()=>{}),/准备尚未完成/);
      assert(!fs.existsSync(c.material));
      assert.equal(await fresh.recoverMissingKey(c.context,()=>{},async stage=>{
        authorized++;assert.equal((await stage.readProof()).origin,'cloud-bound');await prepareFresh(stage);
      }),true);
      assert.equal(authorized,1);assert.equal(f.keyMap.get(signingAlias),key);
      assert.equal((await fresh.readProof()).appIdentifier,binding.appIdentifier);c.retained();
    }finally{f.close();}
  });
}

// 只允许本次凭据替换后当前真实签名修订认领两份旧密文。普通退役记录和授权域始终不碰。
for (const fault of ['normal','cancel','revision','active','huks','handoff','bytes','partial-delete','not-regular']) {
 test('签名成功后精确收尾并可恢复 '+fault,async()=>{
  const f=fixture();
  try {
   const c=await signingCase(f);f.keyMap.delete(signingAlias);
   const prior=c.root+'/signing-vault.json.retired-previous.json',unrelated=c.root+'/developer-auth.json';
   fs.writeFileSync(prior,'ordinary');fs.writeFileSync(unrelated,'untouched');
   await c.vault.recoverMissingKey(c.context,()=>{},prepareFresh);
   c.retained();
   const marker=c.root+'/signing-key-loss.json',raw=fs.readFileSync(marker,'utf8');
   assert(!raw.includes('ciphertext')&&!raw.includes('fixture')&&raw.length<1024);
   const plan=JSON.parse(raw),suffix='.lost-key-'+plan.batch+'.json';
   const vault=c.material+suffix,draft=c.draft+suffix;
   const sealed=fs.readFileSync(c.material);const fresh=new c.SigningVault(c.context);
   const proof=await fresh.readProof();const guard=()=>{};
   if(fault==='revision'){
    assert.equal(await fresh.finishKeyLoss({...proof,recordId:'e'.repeat(32)},guard),false);c.retained();
    assert.equal(await fresh.finishKeyLoss({...proof,revision:'bad'},guard),false);c.retained();
   }
   if(fault==='cancel'){
    let guardCalls=0;await assert.rejects(fresh.finishKeyLoss(proof,()=>{if(++guardCalls>1)throw Error('revoked');}),/revoked/);c.retained();
   }
   if(fault==='handoff'){
    fs.writeFileSync(marker,JSON.stringify({...plan,batch:'../escape'}));await assert.rejects(fresh.finishKeyLoss(proof,guard));c.retained();
    fs.writeFileSync(marker,JSON.stringify({...plan,batch:'e'.repeat(32)}));assert.equal(await fresh.finishKeyLoss(proof,guard),false);
    c.retained();fs.writeFileSync(marker,raw);
   }
   if(fault==='bytes'){
    fs.copyFileSync(c.material,draft);await assert.rejects(fresh.finishKeyLoss(proof,guard),/不一致/);
    assert(fs.existsSync(vault));fs.writeFileSync(draft,c.history[1][1]);c.retained();
   }
   if(fault==='not-regular'){
    const real=f.files.lstatSync;
    f.files.lstatSync=p=>p===vault?{isFile:()=>true,isSymbolicLink:()=>true}:real(p);
    await assert.rejects(fresh.finishKeyLoss(proof,guard));c.retained();f.files.lstatSync=real;
   }
   if(fault==='huks'){
    f.state.finishFailure=true;await assert.rejects(fresh.finishKeyLoss(proof,guard));f.state.finishFailure=false;c.retained();
   }
   if(fault==='active'){
    let calls=0;await assert.rejects(fresh.finishKeyLoss(proof,()=>{if(++calls===2)fs.copyFileSync(vault,c.material);}),/变化/);
    c.retained();fs.writeFileSync(c.material,sealed);
   }
   if(fault==='partial-delete'){
    const unlink=f.files.unlinkSync;f.files.unlinkSync=p=>{if(p===vault)throw Error('interrupt');unlink(p);};
    await assert.rejects(fresh.finishKeyLoss(proof,guard),/interrupt/);f.files.unlinkSync=unlink;
    assert(fs.existsSync(marker)&&fs.existsSync(vault)&&!fs.existsSync(draft));
   }
   const restarted=new c.SigningVault(c.context);
   assert.equal(await restarted.finishKeyLoss(proof,guard),true);
   assert.equal(await restarted.finishKeyLoss(proof,guard),false);
   assert(!fs.existsSync(marker)&&!fs.existsSync(vault)&&!fs.existsSync(draft));
   assert.deepEqual(fs.readFileSync(c.material),sealed);
   assert.equal(fs.readFileSync(prior,'utf8'),'ordinary');assert.equal(fs.readFileSync(unrelated,'utf8'),'untouched');
   assert.equal((await restarted.readProof()).revision,proof.revision);
  } finally {f.close();}
 });
}

for(const controlled of [true,false]){
 test('签名交接后，受控换材与独立导入的清理权限区分 '+controlled,async()=>{
  const f=fixture();
  try{
   const c=await signingCase(f);f.keyMap.delete(signingAlias);await c.vault.recoverMissingKey(c.context,()=>{},prepareFresh);
   const previous=await c.vault.readProof();
   if(controlled)await c.vault.storeVerifiedCloudMaterial(renewedInput,binding,()=>{},previous.revision);
   else await c.vault.importBundle(JSON.stringify(renewedInput));
   const current=await c.vault.readProof();
   assert.notEqual(previous.revision,current.revision);
   assert.equal(await c.vault.finishKeyLoss(previous,()=>{}),false);
   assert.equal(await c.vault.finishKeyLoss(current,()=>{}),controlled);
   if(!controlled)c.retained();
  }finally{f.close();}
 });
}
