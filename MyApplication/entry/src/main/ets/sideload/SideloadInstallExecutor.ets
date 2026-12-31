/**
 * 自更新安装副作用的唯一执行边界。协调器拥有业务状态/Registry租约，本类只拥有本轮
 * flock、持久fence、受控HDC配方和回执证据。prepare不调用bm；dispatch先调用同步
 * durable checkpoint回调，恢复只观察或原子撤销，绝不自动重新派发。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { systemDateTime } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import testNapi from 'libentry.so';
import { SideloadConnection } from './SideloadConnection';
import { SideloadFiles } from './SideloadFiles';
import { UpdateInstallGate } from './UpdateInstallGate';
import { InstallFence } from './InstallFence';
import { BmTerminalEvidence, BmLogSnapshot } from './BmTerminalEvidence';
import { InstallExecutionIdentity, InstallExecutionObservation, InstallExecutionGuards,
  InstallExecutionError, SideloadInstallProtocol, BmClockWindow } from './SideloadInstallProtocol';
export { InstallExecutionIdentity, InstallExecutionObservation, InstallExecutionGuards, InstallExecutionError } from './SideloadInstallProtocol';

export class SideloadInstallExecutor {
  private filesDir: string;
  private connection: SideloadConnection;
  private gate: UpdateInstallGate = new UpdateInstallGate();
  private fence: InstallFence;
  private activeKey: string = '';
  private prepared: boolean = false;
  private dispatchRequested: boolean = false;
  /** 只在本进程从无fence建立的新attempt中成立；冷启动不得据默认false推断没派发过。 */
  private noDispatchCertificate: string = '';
  private releaseProof: InstallExecutionObservation | undefined = undefined;
  private proofIdentity: string = '';
  private proofKind: string = '';
  private completedKey: string = '';
  private cleanupKeys: Set<string> = new Set();

  private report: (stage: string, outcome: string, metric?: number) => void;
  constructor(filesDir: string, connection: SideloadConnection,
    report: (stage: string, outcome: string, metric?: number) => void = (): void => {}) {
    this.report = report;
    this.filesDir = filesDir; this.connection = connection; this.fence = new InstallFence(filesDir);
  }
  private key(identity: InstallExecutionIdentity): string { return identity.installId + ':' + identity.nonce; }
  /** 公开观察对象可被调用方持有，清fence的授权事实另存不可变文本，不能靠修改对象升级。 */
  private authorize(identity: InstallExecutionIdentity, proof: InstallExecutionObservation): void {
    this.releaseProof = proof; this.proofKind = proof.kind;
    this.proofIdentity = SideloadInstallProtocol.record(identity, 'proof', false, 0);
  }
  private local(identity: InstallExecutionIdentity): string {
    const path = this.filesDir + '/sideload-update/install/' + identity.installId;
    SideloadFiles.ensureDirectory(path); return path;
  }
  private unknown(identity: InstallExecutionIdentity): InstallExecutionObservation {
    return { kind: 'unknown', safeToRelease: false, bmSubmitted: true, code: 0,
      message: '尚未取得本次系统安装的完成证据，请保持无线调试后核实', installId: identity.installId, nonce: identity.nonce };
  }
  private guards(guards: InstallExecutionGuards): void {
    try { guards.assertCurrent(); } catch (_) { throw new InstallExecutionError('cancelled', '本轮更新已撤销'); }
    try { guards.assertForeground(); } catch (_) { throw new InstallExecutionError('foreground', '已暂停安装，返回 AMCL 后会继续'); }
  }
  private validate(identity: InstallExecutionIdentity): void {
    if ((identity.protocol ?? 2) !== 2 || !SideloadInstallProtocol.validate(identity) ||
      !identity.signedPath.startsWith(this.filesDir + '/sideload-update/tasks/')) {
      throw new InstallExecutionError('preparation', '安装事务身份或内部路径无效');
    }
  }
  private async send(identity: InstallExecutionIdentity, name: string, remote: string): Promise<void> {
    const local = this.local(identity) + '/' + name;
    await this.connection.sendVerified(local, remote + '/' + name, await SideloadFiles.sha256(local));
  }

  /** EX后先持久fence，之后才上传受控配方；每个await后重新核对owner及前台。 */
  async prepare(identity: InstallExecutionIdentity, guards: InstallExecutionGuards): Promise<void> {
    this.validate(identity);
    const key = this.key(identity);
    if (this.completedKey === key) throw new InstallExecutionError('outcome-unknown', '已完结的安装身份不可再次准备');
    if (this.activeKey && this.activeKey !== key) throw new InstallExecutionError('outcome-unknown', '已有其他安装事务');
    if (this.fence.blocked() && this.activeKey !== key) throw new InstallExecutionError('outcome-unknown', '请先核实上一次安装结果');
    if (this.dispatchRequested) throw new InstallExecutionError('outcome-unknown', '安装执行权不可重复准备');
    // 本次调用尚未经过任何effect。先排除旧fence/其他owner，才登记仅本进程有效的
    // NoInvocation证书；随后前台撤销、游戏SH或EX获取失败也可安全结束本次准备。
    // 冷启动默认空证书绝不能证明旧派发不存在，同nonce已派发也不能重新取得证书。
    this.activeKey = key; this.noDispatchCertificate = key;
    this.guards(guards);
    if (this.prepared && this.activeKey === key) return;
    this.gate.acquire(this.filesDir, key);
    this.fence.arm(identity);
    await this.connection.check(); this.guards(guards);
    this.report('device', this.connection.reusedChannel ? 'reused' : 'verified');
    if (await SideloadFiles.sha256(identity.signedPath) !== identity.signedSha256) throw new InstallExecutionError('preparation', '已准备安装包发生变化');
    this.guards(guards);
    const remote = SideloadInstallProtocol.remote(identity); const local = this.local(identity);
    await this.connection.command(['shell', 'umask 077; mkdir -p ' + SideloadFiles.quote(remote)]); this.guards(guards);
    SideloadFiles.write(local + '/capability.sh', SideloadInstallProtocol.capabilityScript(remote));
    await this.send(identity, 'capability.sh', remote); this.guards(guards);
    await this.connection.command(['shell', 'sh ' + SideloadFiles.quote(remote + '/capability.sh')], true, local + '/capability.txt');
    this.guards(guards);
    let capability = '';
    try { if (fs.accessSync(local + '/capability.txt')) capability = fs.readTextSync(local + '/capability.txt').trim(); }
    catch (_) { /* 未得到精确能力收据时不能派发；读取错误不回显任意shell文字。 */ }
    const mode = capability === 'AMCL_INSTALL_CAPABILITY_V2:link' ? 'link' :
      capability === 'AMCL_INSTALL_CAPABILITY_V2:flock-rename' ? 'flock-rename' : '';
    if (!mode) {
      throw new InstallExecutionError('preparation', '设备未通过可靠安装协议能力检查，请自行下载安装包');
    }
    this.fence.setMode(identity, mode);
    const ticks = testNapi.sideloadInstallClockTicks();
    SideloadFiles.write(local + '/clock-calibration.sh', SideloadInstallProtocol.clockCalibrationScript(identity, remote, ticks));
    await this.send(identity, 'clock-calibration.sh', remote); this.guards(guards);
    const clockBasis = await this.verifyClock(identity, guards, remote, local);
    this.report('clock', clockBasis.length > 0 ? 'measured' : 'same-clock');
    this.guards(guards);
    SideloadFiles.write(local + '/worker.sh', SideloadInstallProtocol.workerScript(identity, remote, ticks, mode, clockBasis));
    SideloadFiles.write(local + '/claim.record', SideloadInstallProtocol.record(identity, 'claimed', true, 2, mode));
    SideloadFiles.write(local + '/revoke.record', SideloadInstallProtocol.record(identity, 'revoked', false, 4, mode));
    this.report('transport', 'started');
    await this.connection.sendVerified(identity.signedPath, remote + '/candidate.hap', identity.signedSha256); this.guards(guards);
    this.report('transport', 'verified');
    for (const name of ['claim.record', 'revoke.record', 'worker.sh']) { await this.send(identity, name, remote); this.guards(guards); }
    const durable = local + '/remote-durable.txt';
    await this.connection.command(['shell', 'set -e; fsync ' + ['candidate.hap', 'claim.record', 'revoke.record', 'worker.sh']
      .map((name: string): string => SideloadFiles.quote(remote + '/' + name)).join(' ') + '; fsync ' +
      SideloadFiles.quote(remote) + '; printf AMCL_INSTALL_REMOTE_DURABLE'], true, durable);
    let confirmed = false;
    try { confirmed = fs.readTextSync(durable).trim() === 'AMCL_INSTALL_REMOTE_DURABLE'; }
    catch (_) { /* HDC传输返回0不等于shell同步成功，缺精确标记不能继续。 */ }
    if (!confirmed) throw new InstallExecutionError('preparation', '设备安装包尚未可靠保存，请重试准备');
    this.guards(guards); this.prepared = true;
  }

  /** 仅在安装派发前提供可执行的提示，绝不把准备阶段的失败当作安装成功。 */
  private clockError(reason: string): InstallExecutionError {
    return new InstallExecutionError('preparation', reason + '。尚未提交安装，可保留更新包重试；若仍失败，请使用原签名手动侧载。');
  }

  /** 两种单调时钟在用户调整日期时仍可用。不可取得时只允许原有的同轴校准。 */
  private clockMs(type: systemDateTime.TimeType): number {
    try {
      const value = systemDateTime.getUptime(type, false);
      return Number.isSafeInteger(value) && value > 0 ? value : 0;
    } catch (_) { return 0; }
  }

  /**
   * 只读取本轮已落盘的三个小文件。短查询有独立的 64 KiB 缓冲，接收异常或内容不符时
   * 再用文件通道取回原件。两条路径均按相同的真实长度和摘要核对，不再次运行帮助命令。
   */
  private async clockFile(identity: InstallExecutionIdentity, name: string, size: number, digest: string,
    guards: InstallExecutionGuards): Promise<BmLogSnapshot> {
    let mismatch = false;
    for (let attempt = 0; attempt < 2; attempt++) {
      this.guards(guards);
      const value = await this.readSnapshot(identity, name, attempt === 0);
      this.guards(guards);
      if (value !== undefined) {
        if (value.bytes.byteLength === size && value.sha256 === digest) {
          this.report('clock-read', attempt === 0 ? 'success' : 'retry', size);
          return value;
        }
        mismatch = true;
      }
    }
    const subject = name === 'clock-process.json' ? '系统安装进程记录' :
      (name === 'clock-before.log' ? '系统安装日志基线' : '系统安装日志');
    throw this.clockError(mismatch ? subject + '接收不完整或与设备原件不符' : '未能完整接收' + subject);
  }

  /**
   * 先确认帮助命令和采集本身成功，再核对真实文件、完整基线、PID 与时钟。
   * ACTIVE 在外、STARTUP 在内，避免从待判断的日志反推出期望差值。
   */
  private async verifyClock(identity: InstallExecutionIdentity, guards: InstallExecutionGuards,
    remote: string, local: string): Promise<string> {
    const result = local + '/clock-result-' + util.generateRandomUUID() + '.txt';
    const window: BmClockWindow = {
      activeBefore: this.clockMs(systemDateTime.TimeType.ACTIVE),
      startupBefore: this.clockMs(systemDateTime.TimeType.STARTUP), startupAfter: 0, activeAfter: 0
    };
    let status = '';
    try {
      await this.connection.command(['shell', 'sh ' + SideloadFiles.quote(remote + '/clock-calibration.sh')], true, result);
      window.startupAfter = this.clockMs(systemDateTime.TimeType.STARTUP);
      window.activeAfter = this.clockMs(systemDateTime.TimeType.ACTIVE);
      if (fs.statSync(result).size < 320) status = fs.readTextSync(result).trim();
    } catch (_) {
      this.guards(guards);
      throw this.clockError('系统安装工具检查中断，未收到执行结果');
    } finally {
      try { if (fs.accessSync(result)) fs.unlinkSync(result); } catch (_) { /* 只清理本次检查的状态文件。 */ }
    }
    this.guards(guards);
    const help = new RegExp('^AMCL_CLOCK:help:([0-9]{1,3})$').exec(status);
    if (help !== null) {
      if (help[1] === '63') throw this.clockError('未能采集系统安装日志基线');
      throw this.clockError('系统安装工具检查失败（错误码 ' + help[1] + '）');
    }
    if (status === 'AMCL_CLOCK:read:1') throw this.clockError('采集系统安装日志失败、超时或超出大小限制');
    const parts = status.split(':');
    if (parts.length !== 9 || parts[0] !== 'AMCL_CLOCK' || parts[1] !== 'read' ||
      (parts[2] !== '0' && parts[2] !== '2')) throw this.clockError('系统安装工具检查回执无效');
    for (let i = 3; i <= 7; i += 2) {
      if (!/^(0|[1-9][0-9]{0,4})$/.test(parts[i]) || Number(parts[i]) >= (i === 3 ? 2048 : 65536) ||
        !/^[0-9a-f]{64}$/.test(parts[i + 1])) throw this.clockError('系统安装记录长度或摘要无效');
    }
    if (parts[3] === '0') throw this.clockError('未能读取系统安装进程记录');
    const record = await this.clockFile(identity, 'clock-process.json', Number(parts[3]), parts[4], guards);
    let process = '';
    try { process = util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(record.bytes); }
    catch (_) { throw this.clockError('系统安装进程记录无法解析'); }
    const baseline = await this.clockFile(identity, 'clock-before.log', Number(parts[5]), parts[6], guards);
    const post = await this.clockFile(identity, 'clock-axis.log', Number(parts[7]), parts[8], guards);
    if (post.bytes.byteLength === baseline.bytes.byteLength && post.sha256 === baseline.sha256) {
      throw this.clockError('未读取到新的系统安装日志，请检查系统日志级别或稍后重试');
    }
    const suffix = BmTerminalEvidence.suffix(baseline.bytes, post.bytes);
    if (suffix === undefined) throw this.clockError('系统安装日志不完整或基线已变化');
    const resultClock = BmTerminalEvidence.checkClock(identity, process, suffix, window);
    if (!resultClock.passed) throw this.clockError(resultClock.reason);
    if (parts[2] !== '0') throw this.clockError('系统安装工具起止标记未就绪');
    if (!BmTerminalEvidence.targetCanRead(identity, resultClock.basis, suffix)) {
      this.report('clock', 'incompatible');
      throw new InstallExecutionError('preparation', '目标版本无法核实本机系统安装记录，尚未提交安装。请使用原签名手动侧载。');
    }
    return resultClock.basis;
  }

  /** checkpoint抛错时没有发请求；一旦请求入队，网络错误保持unknown且必须经decision裁决。 */
  async dispatch(identity: InstallExecutionIdentity, commitDispatchIntent: () => void,
    guards: InstallExecutionGuards): Promise<InstallExecutionObservation> {
    this.validate(identity); this.guards(guards);
    if (!this.prepared || this.activeKey !== this.key(identity) || this.dispatchRequested) {
      throw new InstallExecutionError('outcome-unknown', '安装执行权不可重复派发');
    }
    commitDispatchIntent(); // 同步可靠Repository提交成功后才进入外部副作用窗口。
    this.fence.markDispatching(identity); // schema2 Preparing不得与任何可能迟到的请求并存。
    this.dispatchRequested = true; this.noDispatchCertificate = '';
    const remote = SideloadInstallProtocol.remote(identity);
    try {
      await this.connection.command(['shell', 'setsid /bin/sh ' + SideloadFiles.quote(remote + '/worker.sh') +
        ' > ' + SideloadFiles.quote(remote + '/worker.log') + ' 2>&1 < /dev/null &']);
      return this.unknown(identity);
    } catch (_) { throw new InstallExecutionError('outcome-unknown', '安装已请求，调试断连不能证明系统安装失败'); }
    finally { this.releaseProcessLeases(identity); await this.connection.close(); }
  }

  /** read只使用内部生成路径，捕获/截断/不存在均返回空，不把错误文字回显为终态。 */
  private async read(identity: InstallExecutionIdentity, name: string, maxBytes: number = 8192): Promise<string> {
    // remote name可能含CLAIM绑定的证据子目录；本地接收件只用UUID，不能隐式生成不存在的父目录。
    const local = this.local(identity) + '/observed-' + util.generateRandomUUID();
    try {
      await this.connection.command(['file', 'recv', SideloadInstallProtocol.remote(identity) + '/' + name, local]);
      if (!fs.statSync(local).isFile() || fs.statSync(local).size >= maxBytes) return '';
      return fs.readTextSync(local);
    } catch (_) { return ''; }
    finally { try { if (fs.accessSync(local)) fs.unlinkSync(local); } catch (_) { /* 清理不改变观测证据。 */ } }
  }
  /**
   * baseline/post必须实际取得普通文件，按原始字节读取并算SHA；缺失、短读或超界返回undefined。
   * 0B文件仍返回明确存在的空Uint8Array和空文件SHA，不能把HDC错误文字或读取失败''当baseline。
   * 本地接收件使用独占UUID名，所有句柄和临时件只属于本次读取，异常不授予清fence许可。
   */
  private async readSnapshot(identity: InstallExecutionIdentity, name: string, shortQuery: boolean = false): Promise<BmLogSnapshot | undefined> {
    const local = this.local(identity) + '/snapshot-' + util.generateRandomUUID();
    let file: fs.File | undefined = undefined;
    try {
      const source = SideloadInstallProtocol.remote(identity) + '/' + name;
      if (shortQuery) await this.connection.command(['shell', 'cat ' + SideloadFiles.quote(source)], true, local);
      else await this.connection.command(['file', 'recv', source, local]);
      const stat = fs.statSync(local);
      if (!stat.isFile() || !Number.isSafeInteger(stat.size) || stat.size < 0 || stat.size >= 65536) return undefined;
      const bytes = new Uint8Array(stat.size); file = fs.openSync(local, fs.OpenMode.READ_ONLY);
      let copied = 0;
      while (copied < bytes.byteLength) {
        const chunk = new ArrayBuffer(bytes.byteLength - copied);
        const count = fs.readSync(file.fd, chunk, { length: chunk.byteLength });
        if (count <= 0 || count > chunk.byteLength) return undefined;
        bytes.set(new Uint8Array(chunk, 0, count), copied); copied += count;
      }
      fs.closeSync(file); file = undefined;
      // 摘要必须消费刚读取的同一份bytes，不能另开文件把第二次读取的SHA套到首次快照上。
      const digest = cryptoFramework.createMd('SHA256');
      // HarmonyOS HCF的update要求DataBlob长度大于0；真实空baseline已经通过普通文件和
      // 完整读取核验，应使用SDK允许的“零次update后digest”计算空内容摘要。仍不能把
      // 不存在/读取失败补成空文件，也不通过硬编码空SHA跳过同一份bytes的摘要流程。
      if (bytes.byteLength > 0) await digest.update({ data: bytes });
      const result = await digest.digest();
      let sha256 = '';
      for (const byte of result.data) sha256 += byte.toString(16).padStart(2, '0');
      return { bytes: bytes, sha256: sha256 };
    } catch (_) { return undefined; }
    finally {
      if (file !== undefined) { try { fs.closeSync(file); } catch (_) { /* 未完整读取仍是unknown。 */ } }
      try { if (fs.accessSync(local)) fs.unlinkSync(local); } catch (_) { /* 清理不升级证据。 */ }
    }
  }
  /**
   * 旧 schema 脚本不认识 decision，旧 install-returned 永远不能升级为合格 BMS 终态。
   * 只有协调器的核实流程另有外层 finally 时，才把会话交还给同一次核实内的载荷清理。
   */
  async observe(identity: InstallExecutionIdentity, closeInCoordinator: boolean = false): Promise<InstallExecutionObservation> {
    if ((identity.protocol ?? 2) !== 2) return this.unknown(identity);
    this.validate(identity);
    try {
      await this.connection.check();
      const mode = this.fence.mode(identity);
      if (['link', 'flock-rename'].indexOf(mode) < 0) return this.unknown(identity);
      const decisionBody = await this.read(identity, 'decision');
      const decision = SideloadInstallProtocol.parse(identity, decisionBody, mode);
      if (decision.kind === 'revoked' && decision.safeToRelease) { this.authorize(identity, decision); return decision; }
      const returned = SideloadInstallProtocol.parse(identity, await this.read(identity, 'result.json'), mode);
      if (decision.kind === 'claimed' && returned.kind === 'cli-returned') {
        const authority = SideloadInstallProtocol.evidenceAuthority(identity, decisionBody, mode);
        if (authority === undefined) { this.report('evidence', 'missing'); return returned; }
        const directory = authority.directory;
        const process = await this.read(identity, directory + '/bm-process.json', 2048);
        let receipt = await this.read(identity, directory + '/bm-log-evidence.json', 4096);
        if (!receipt) {
          this.report('evidence', 'not-sealed');
          // 原worker完整post超时时仍有持续PID预留。只观察/封存原日志，不再派发bm；
          // 远端已有sealed receipt时脚本不会覆写，旧v2无authority也不会进入此恢复路径。
          try {
            await this.connection.command(['shell', SideloadInstallProtocol.observeEvidenceScript(identity, authority, decisionBody)]);
            receipt = await this.read(identity, directory + '/bm-log-evidence.json', 4096);
          } catch (_) { return returned; }
        }
        const baseline = await this.readSnapshot(identity, directory + '/bm-before.log');
        const post = await this.readSnapshot(identity, directory + '/bm-terminal.log');
        this.report('evidence', 'baseline', baseline?.bytes.byteLength);
        this.report('evidence', 'post', post?.bytes.byteLength);
        const terminal = BmTerminalEvidence.classify(identity, authority, process, receipt, baseline, post);
        this.report('evidence', terminal === undefined ? 'unmatched' : 'parsed');
        if (terminal !== undefined) { this.authorize(identity, terminal); return terminal; }
        return returned;
      }
      return decision.kind === 'claimed' ? decision : this.unknown(identity);
    } finally { if (!closeInCoordinator) await this.connection.close(); }
  }
  /**
   * 本进程明知尚未安排dispatch时可证明NoInvocation；冷启动没有该证书必须走remote
   * revoke CAS。输给CLAIM的撤销只观察，不用自身bmSubmitted=false裁决另一个赢家。
   */
  async revoke(identity: InstallExecutionIdentity): Promise<InstallExecutionObservation> {
    if ((identity.protocol ?? 2) !== 2) return this.unknown(identity);
    this.validate(identity);
    if ((this.noDispatchCertificate === this.key(identity) && !this.dispatchRequested) || this.fence.preparing(identity)) {
      const proof: InstallExecutionObservation = { kind: 'pre-install-failed', safeToRelease: true, bmSubmitted: false,
        code: 0, message: '尚未派发系统安装，本次准备已停止', installId: identity.installId, nonce: identity.nonce };
      this.authorize(identity, proof); return proof;
    }
    try {
      await this.connection.check(); const local = this.local(identity) + '/revoke-decision-' + util.generateRandomUUID() + '.txt';
      const remote = SideloadInstallProtocol.remote(identity);
      const mode = this.fence.mode(identity);
      if (['link', 'flock-rename'].indexOf(mode) < 0) return this.unknown(identity);
      // 准备阶段崩溃可能尚未上传revoke记录。只补全一份全新撤销源，不创建CLAIM；
      // 不覆写可能已与decision硬链接的旧inode，避免让已撤销记录出现截断窗口。
      const source = 'revoke-' + util.generateRandomUUID().replace(new RegExp('-', 'g'), '') + '.record';
      await this.connection.command(['shell', 'umask 077; mkdir -p ' + SideloadFiles.quote(remote)]);
      SideloadFiles.write(this.local(identity) + '/' + source, SideloadInstallProtocol.record(identity, 'revoked', false, 4, mode));
      await this.send(identity, source, remote);
      await this.connection.command(['shell', 'fsync ' + SideloadFiles.quote(remote + '/' + source) + '; fsync ' + SideloadFiles.quote(remote)]);
      await this.connection.command(['shell', SideloadInstallProtocol.revokeScript(identity, remote, source, mode)], true, local);
      const observed = fs.accessSync(local) && fs.statSync(local).size < 8192 ?
        SideloadInstallProtocol.parse(identity, fs.readTextSync(local), mode) : this.unknown(identity);
      if (fs.accessSync(local)) fs.unlinkSync(local);
      if (observed.kind === 'revoked' && observed.safeToRelease) this.authorize(identity, observed);
      return observed;
    } catch (_) { return this.unknown(identity); }
    finally { await this.connection.close(); }
  }
  /** 只释放本owner短期FD；不删除fence/decision，也不触碰Coordinator的Registry租约。 */
  releaseProcessLeases(identity: InstallExecutionIdentity): void { this.gate.release(this.key(identity)); }
  /** 协调器先持久保存终态后调用；只接受本Executor实际核实的同一proof对象。 */
  complete(identity: InstallExecutionIdentity, proof: InstallExecutionObservation, installedIdentity: boolean): void {
    if (this.completedKey === this.key(identity)) return; // 旧owner的幂等收尾不触碰新attempt。
    if (proof !== this.releaseProof || !proof.safeToRelease || proof.kind !== this.proofKind ||
      this.proofIdentity !== SideloadInstallProtocol.record(identity, 'proof', false, 0) ||
      proof.installId !== identity.installId || proof.nonce !== identity.nonce ||
      (this.proofKind === 'bms-success' && !installedIdentity)) throw new InstallExecutionError('outcome-unknown', '安装结果或执行权尚未成立');
    if (this.proofKind === 'pre-install-failed' && this.noDispatchCertificate === this.key(identity) &&
      this.activeKey === this.key(identity) && !this.dispatchRequested && !this.fence.blocked()) {
      // guards/gate失败可能连fence都未建立。真实NoInvocation无需抢游戏持有的SH，
      // 也无需访问HDC或删除远端载荷；只关闭本owner可能已取得的FD并清内存许可。
      // 有fence（含读不确定）仍必须进入下方EX下的durable clear，不能借此分支绕过。
      this.releaseProcessLeases(identity); this.finishLocal(identity); return;
    }
    this.gate.acquire(this.filesDir, this.key(identity), true);
    try {
      this.fence.clear(identity); this.cleanupKeys.add(this.key(identity)); this.finishLocal(identity);
    }
    finally { this.releaseProcessLeases(identity); }
  }
  /** 完结一个已核实owner，不把它的内存证书或dispatch标记带到下一次安装。 */
  private finishLocal(identity: InstallExecutionIdentity): void {
    this.completedKey = this.key(identity); this.releaseProof = undefined; this.proofIdentity = ''; this.proofKind = '';
    this.activeKey = ''; this.prepared = false; this.noDispatchCertificate = ''; this.dispatchRequested = false;
  }
  /**
   * 只在安全完结后的当前收尾窗口调用并await；失败是后置清理失败，不改变安装结论。
   * decision/永久锁/claim/revoke/结果日志保留，既不能让执行权复活，也不删除未知candidate。
   */
  async cleanupPayload(identity: InstallExecutionIdentity): Promise<void> {
    const key = this.key(identity);
    if (!this.cleanupKeys.has(key)) return;
    if (this.activeKey) throw new InstallExecutionError('preparation', '已有新的安装准备，稍后清理旧候选');
    const remote = SideloadInstallProtocol.remote(identity);
    const result = this.local(identity) + '/cleanup-' + util.generateRandomUUID() + '.txt';
    try {
      await this.connection.check();
      const payloads = ['candidate.hap', 'worker.sh', 'capability.sh', 'clock-calibration.sh'];
      await this.connection.command(['shell', 'set -e; rm -f ' + payloads.map((name: string): string =>
        SideloadFiles.quote(remote + '/' + name)).join(' ') + '; fsync ' + SideloadFiles.quote(remote) +
        '; printf AMCL_INSTALL_PAYLOAD_CLEAN'], true, result);
      let cleaned = false;
      try { cleaned = fs.accessSync(result) && fs.readTextSync(result).trim() === 'AMCL_INSTALL_PAYLOAD_CLEAN'; }
      catch (_) { /* 缺少精确成功标记仍是待重试清理，不回显普通shell错误。 */ }
      if (!cleaned) {
        throw new InstallExecutionError('preparation', '候选清理尚未确认，可稍后重试');
      }
      this.cleanupKeys.delete(key);
    } finally {
      try { if (fs.accessSync(result)) fs.unlinkSync(result); } catch (_) { /* 本次诊断临时件不影响终态。 */ }
      await this.connection.close();
    }
  }
}
