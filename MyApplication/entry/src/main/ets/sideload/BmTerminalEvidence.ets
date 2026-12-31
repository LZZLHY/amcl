/**
 * BMS只认系统BMSTool OnFinished，不以CLI/新版本代替终态。
 * 新证据把同child exec前的完整baseline与完整post按SHA和UTF-8原字节绑定；
 * 只分析新增suffix。旧记录缺baseline、截断/丢失/重复/未知前缀均保持unknown。
 * hilog monotonic仅整数秒为CLOCK_MONOTONIC，小数来自REALTIME，不能当单调浮点。
 */
import { util } from '@kit.ArkTS';
import { InstallExecutionIdentity, InstallExecutionObservation, BmEvidenceAuthority, BmClockBasis, BmClockWindow } from './SideloadInstallProtocol';

/** undefined表示没有读到文件；0字节真实普通文件才是合法空baseline。 */
export interface BmLogSnapshot { bytes: Uint8Array; sha256: string; }
interface BmLogLine { seconds: number; text: string; }

/** 仅输出固定原因与整数秒差值，不把设备日志或标识回传给界面。 */
export interface BmClockCheck {
  passed: boolean; reason: string; basis: string;
}

export class BmTerminalEvidence {
  /** 帮助命令与安装命令的日志均须匹配系统域、固定标签和目标 PID。
   * OpenHarmony 的格式为 domain/tag，部分设备还在中间写入进程名 bm。
   * 小数可能按毫秒、微秒或纳秒输出，但其来源是墙钟，时间判定只用整数秒。
   */
  private static line(pid: number, body: string): BmLogLine | undefined {
    const match = new RegExp('^[ \\t]*([0-9]+)\\.[0-9]{3}(?:[0-9]{3}){0,2}[ \\t]+' + pid +
      '[ \\t]+[0-9]+[ \\t]+I[ \\t]+C01123/(?:bm/)?BMSTool:[ \\t]+([^\\r\\n]*)\\r?$').exec(body);
    if (match === null) return undefined;
    const seconds = Number(match[1]);
    if (!Number.isSafeInteger(seconds) || seconds < 0) return undefined;
    let text = match[2];
    const trace = new RegExp('^\\[(?:[0-9a-fA-F]{1,16}(?:, [0-9a-fA-F]{1,16}, [0-9a-fA-F]{1,16}| [0-9a-fA-F]{1,16} [0-9a-fA-F]{1,16})?)\\][ \\t]*').exec(text);
    if (trace !== null) text = text.substring(trace[0].length);
    return { seconds: seconds, text: text };
  }

  private static startLine(text: string): boolean {
    return new RegExp('^\\[main\\.cpp\\(main:[0-9]+\\)\\][ \\t]*bm exec start$').test(text);
  }

  private static endLine(text: string): boolean {
    return new RegExp('^\\[main\\.cpp\\(main:[0-9]+\\)\\][ \\t]*bm exec end$').test(text);
  }

  /** 未识别的同类事件可能与已匹配终态矛盾，绝不可静默过滤掉。 */
  private static resemblesMarker(body: string): boolean {
    return body.includes('bm exec start') || body.includes('bm exec end') || body.includes('on finished result is');
  }

  private static reject(reason: string): BmClockCheck {
    return { passed: false, reason: reason, basis: '' };
  }

  /** 仅处理同一次帮助命令基线之后的日志。校时永不授予实际安装成功。 */
  static checkClock(identity: InstallExecutionIdentity, processJson: string, log: string, window?: BmClockWindow): BmClockCheck {
    if (!processJson || processJson.length >= 2048) return BmTerminalEvidence.reject('未读到完整的系统安装进程记录');
    if (!log) return BmTerminalEvidence.reject('未读取到系统安装日志');
    if (log.length >= 65536 || !log.endsWith('\n')) return BmTerminalEvidence.reject('系统安装日志不完整');
    try {
      const row = JSON.parse(processJson) as Record<string, Object>;
      const pid = row['bmPid'] as number, start = row['startTicks'] as number, ticks = row['clockTicks'] as number;
      if (row['installId'] !== identity.installId || row['nonce'] !== identity.nonce || !Number.isSafeInteger(pid) || pid <= 0 ||
        !Number.isSafeInteger(start) || start <= 0 || !Number.isInteger(ticks) || ticks <= 0 || ticks > 1000000) {
        return BmTerminalEvidence.reject('系统安装进程身份不匹配');
      }
      let first = -1, last = -1;
      for (const body of log.split('\n')) {
        const parsed = BmTerminalEvidence.line(pid, body);
        if (parsed === undefined) {
          if (BmTerminalEvidence.resemblesMarker(body)) return BmTerminalEvidence.reject('系统安装日志的来源或格式不匹配');
          continue;
        }
        if (BmTerminalEvidence.startLine(parsed.text)) {
          if (first >= 0) return BmTerminalEvidence.reject('系统安装日志含有多次启动记录');
          first = parsed.seconds;
        } else if (BmTerminalEvidence.endLine(parsed.text)) {
          if (first < 0 || last >= 0 || parsed.seconds < first) return BmTerminalEvidence.reject('系统安装日志的起止记录冲突');
          last = parsed.seconds;
        } else if (BmTerminalEvidence.resemblesMarker(parsed.text)) {
          return BmTerminalEvidence.reject('系统安装日志含有未知或冲突的事件');
        }
      }
      if (first < 0 || last < 0) return BmTerminalEvidence.reject('未取得完整的系统安装工具起止记录');
      const lower = start / ticks;
      if (first + 1 > lower && first <= Math.floor(lower) + 2) return { passed: true, reason: '', basis: '' };
      if (window !== undefined) {
        // 只有独立时钟读数和真实命令区间同时包住两端时，才允许慢启动超过原固定两秒。
        if (window.activeBefore > 0 && window.activeAfter >= window.activeBefore &&
          window.activeAfter - window.activeBefore <= 60000 &&
          (start + 1) / ticks * 1000 > window.activeBefore && lower * 1000 <= window.activeAfter + 1 &&
          first + 1 > lower && last * 1000 <= window.activeAfter) {
          return { passed: true, reason: '', basis: '' };
        }
        const basis = BmClockBasis.encode(window, start, ticks, first, last);
        if (BmClockBasis.lowerBound(basis, start, ticks) > 0) return { passed: true, reason: '', basis: basis };
      }
      return BmTerminalEvidence.reject('系统安装日志与进程时钟不匹配（秒差 ' + (first - Math.floor(lower)) + '）');
    } catch (_) { return BmTerminalEvidence.reject('系统安装进程记录无法解析'); }
  }

  /**
   * 替换后读取证据的是目标应用。1.0.9 及以前的读者只认识原始格式和同轴下界。
   * 1.0.10 预览沿用正式安装码。只按已验签原件划分兼容界限，既不改写日志也不降低证据版本。
   * 新版允许的慢启动不影响旧版安装终态，故这里只核格式，不重套旧版帮助探针的两秒窗口。
   */
  static targetCanRead(identity: InstallExecutionIdentity, basis: string, suffix: string): boolean {
    if (identity.versionCode > 1001272 || (identity.versionCode === 1001272 &&
      /^1\.0\.10-pre[1-9][0-9]*$/.test(identity.targetVersionName ?? ''))) return true;
    if (basis !== '') return false;
    const legacy = new RegExp('^\\s*[0-9]+\\.[0-9]{3}\\s+[0-9]+\\s+[0-9]+\\s+I\\s+C01123/bm/BMSTool: ' +
      '(?:\\[(?:[0-9a-f]{1,16}(?:, [0-9a-f]{1,16}, [0-9a-f]{1,16}| [0-9a-f]{1,16} [0-9a-f]{1,16})?)\\] ?)?' +
      '\\[main\\.cpp\\(main:[0-9]+\\)\\]bm exec (?:start|end)$');
    // 已通过 checkClock 的同 PID 唯一起止对才可能走到这里。
    return suffix.split('\n').every((body: string): boolean =>
      !BmTerminalEvidence.resemblesMarker(body) || legacy.test(body));
  }

  /** 提供旧版已存样本的直接校核入口，不推断历史样本未采集的时钟。 */
  static clockAligned(identity: InstallExecutionIdentity, processJson: string, log: string): boolean {
    return BmTerminalEvidence.checkClock(identity, processJson, log).passed;
  }

  /** 先验证原始字节与完整 UTF-8，再按字节边界取增量，避免解码或换行归一化掩盖缺失。 */
  static suffix(baseline: Uint8Array, post: Uint8Array): string | undefined {
    if (baseline.byteLength >= 65536 || post.byteLength >= 65536 || post.byteLength <= baseline.byteLength ||
      post[post.byteLength - 1] !== 10 || (baseline.byteLength > 0 && baseline[baseline.byteLength - 1] !== 10)) return undefined;
    for (let i = 0; i < baseline.byteLength; i++) if (baseline[i] !== post[i]) return undefined;
    try {
      util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(baseline);
      return util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(post.slice(baseline.byteLength));
    } catch (_) { return undefined; }
  }
  /**
   * authority来自同nonce原子CLAIM，snapshot来自Executor实际字节读取及SHA。
   * receipt明确绑定完整采集版本/格式/长度/摘要；不得把旧v2的读取失败''补成空baseline。
   */
  static classify(identity: InstallExecutionIdentity, authority: BmEvidenceAuthority | undefined,
    processJson: string, receiptJson: string, baseline: BmLogSnapshot | undefined,
    post: BmLogSnapshot | undefined): InstallExecutionObservation | undefined {
    if (authority === undefined || baseline === undefined || post === undefined || (authority.version !== 1 && authority.version !== 2) ||
      processJson.length > 2048 || receiptJson.length > 4096 || baseline.bytes.byteLength >= 65536 || post.bytes.byteLength >= 65536) return undefined;
    try {
      const process = JSON.parse(processJson) as Record<string, Object>, receipt = JSON.parse(receiptJson) as Record<string, Object>;
      const pid = Number(process['bmPid']), start = Number(process['startTicks']), ticks = Number(process['clockTicks']);
      if (process['installId'] !== identity.installId || process['nonce'] !== identity.nonce || process['bmEvidenceVersion'] !== authority.version ||
        pid !== authority.pid || !Number.isSafeInteger(pid) || pid <= 0 || !Number.isSafeInteger(start) || start <= 0 ||
        process['bmGroup'] !== pid || process['bmSession'] !== pid ||
        process['reservationPid'] !== authority.reservationPid || process['reservationStartTicks'] !== authority.reservationStartTicks ||
        process['reservationInode'] !== authority.reservationInode ||
        !Number.isInteger(ticks) || ticks <= 0 || ticks > 1000000) return undefined;
      if (receipt['protocol'] !== 2 || receipt['bmEvidenceVersion'] !== authority.version || receipt['installId'] !== identity.installId ||
        receipt['nonce'] !== identity.nonce || receipt['candidateSha256'] !== identity.signedSha256 ||
        receipt['targetVersionCode'] !== identity.versionCode || receipt['beforeUid'] !== identity.beforeUid ||
        receipt['bmPid'] !== pid || receipt['format'] !== 'hilog-monotonic-msec' ||
        receipt['pidReservationComplete'] !== true || receipt['reservationPid'] !== authority.reservationPid ||
        receipt['reservationStartTicks'] !== authority.reservationStartTicks || receipt['reservationInode'] !== authority.reservationInode ||
        receipt['baselineComplete'] !== true || receipt['postComplete'] !== true) return undefined;
      const sha = new RegExp('^[0-9a-f]{64}$');
      if (!sha.test(baseline.sha256) || !sha.test(post.sha256) ||
        authority.baselineBytes !== baseline.bytes.byteLength || authority.baselineSha256 !== baseline.sha256 ||
        process['baselineBytes'] !== baseline.bytes.byteLength || process['baselineSha256'] !== baseline.sha256 ||
        receipt['baselineBytes'] !== baseline.bytes.byteLength || receipt['baselineSha256'] !== baseline.sha256 ||
        receipt['postBytes'] !== post.bytes.byteLength || receipt['postSha256'] !== post.sha256) return undefined;
      const suffix = BmTerminalEvidence.suffix(baseline.bytes, post.bytes);
      if (suffix === undefined) return undefined;
      const basis = authority.clockBasis;
      if (process['clockBasis'] !== basis || receipt['clockBasis'] !== basis ||
        (authority.version === 1 ? basis !== undefined : !basis)) return undefined;
      const lower = basis === undefined ? start / ticks : BmClockBasis.lowerBound(basis, start, ticks);
      if (!Number.isFinite(lower) || lower <= 0) return undefined;
      let began = false; let ended = false; let code: number | undefined = undefined; let previousSeconds = -1;
      for (const body of suffix.split('\n')) {
        const parsed = BmTerminalEvidence.line(pid, body);
        if (parsed === undefined) {
          if (BmTerminalEvidence.resemblesMarker(body)) return undefined;
          continue;
        }
        // 不比较混合小数；整数秒回退或与当前proc明确不相交仍拒绝。
        if (parsed.seconds < previousSeconds || parsed.seconds + 1 <= lower) return undefined;
        previousSeconds = parsed.seconds;
        const startLine = BmTerminalEvidence.startLine(parsed.text);
        const endLine = BmTerminalEvidence.endLine(parsed.text);
        const terminal = new RegExp('^\\[status_receiver_impl\\.cpp\\(OnFinished:[0-9]+\\)\\][ \\t]*on finished result is ([0-9]+),').exec(parsed.text);
        if ((parsed.text.includes('bm exec start') && !startLine) || (parsed.text.includes('bm exec end') && !endLine) ||
          (parsed.text.includes('on finished result is') && terminal === null)) return undefined;
        if (startLine) {
          // 完整baseline采集/fsync可耗时，不能把child出生后的2秒误当exec期限。
          // 来源归属由CLAIM绑定baseline与持续PID预留证明；此处只保持proc粗下界和唯一性。
          if (began) return undefined; began = true; continue;
        }
        if (terminal !== null) {
          if (!began || ended || code !== undefined) return undefined; code = Number(terminal[1]); if (!Number.isSafeInteger(code)) return undefined;
        }
        if (endLine) { if (!began || ended) return undefined; ended = true; }
      }
      if (!began || !ended || code === undefined) return undefined;
      return { kind: code === 0 ? 'bms-success' : 'bms-failure', safeToRelease: true, bmSubmitted: true, code: code,
        message: code === 0 ? '系统安装已完成，等待目标版本身份确认' : '系统安装已明确结束，错误码 ' + code,
        installId: identity.installId, nonce: identity.nonce };
    } catch (_) { return undefined; }
  }
}
