/** 会话恢复的唯一裁决入口：显式终态优先，完整游戏流与平台证据分别保留。 */
import { ledgerManifestAsync, ledgerEndAsync, ledgerNextLaunchAtAsync, LedgerState, LedgerOutcome, listSessionEvidenceAsync,
  EvidenceFileRecord, EvidenceFileState, EvidenceRole, EvidenceTextCursor, lineIsCrashMarker, lineIsClientStop } from 'commons';
import { checkpointSessionCaptureAsync, readSessionCaptureAsync } from 'commons';
import { SessionMarker } from './SessionMarker';
import { readGraphicsRuntimeFailure } from './GraphicsRuntimeFailure';
import { PHONE_JVM_EXIT_SOURCE, readJvmExitEvidenceAsync } from './JvmExitEvidence';

/**
 * 归属字段只表示来源关系，不代表本局已捕获文件。SessionEvidence 会保留启动前旧
 * crash-report 的 not-produced/零字节占位项，不能把它的 source-baseline 当成新崩溃。
 * 只有明确本局归属且状态允许读取的非空候选才进入裁决；正文仍须由游标实际读到。
 * 不复用默认分享策略：用户的上传选择与本地会话结局是两个独立决策。
 */
function isCapturedSessionSource(file: EvidenceFileRecord): boolean {
  return hasSessionAttribution(file)
    && (file.state === EvidenceFileState.AVAILABLE || file.state === EvidenceFileState.COMPLETE
      || file.state === EvidenceFileState.WRITING || file.state === EvidenceFileState.PARTIAL);
}

/** 来源归属与捕获/可读状态分开判断：本局报告不可读也必须保留不确定性。 */
function hasSessionAttribution(file: EvidenceFileRecord): boolean {
  return file.attribution === 'source-baseline' || file.attribution === 'exact';
}

/** 非空路径和长度只筛选读取候选，绝不代替下面真正的正文读取。 */
function isSessionBodyCandidate(file: EvidenceFileRecord): boolean {
  return isCapturedSessionSource(file) && file.bytes > 0 && file.localPath.length > 0;
}

/**
 * 报告存在的最终证据是本局归档文件里实际可读的正文，不是清单中的 bytes 声明。
 * 文件在清单生成后被清理、变空或读取失败时返回 false；调用者保留不确定性，
 * 不能因此弹“本次崩溃”，也不能再以一条正常关闭标记保证没有遗漏此报告。
 */
async function hasCrashReportBody(file: EvidenceFileRecord): Promise<boolean> {
  const cursor = new EvidenceTextCursor();
  let hasBody: boolean = false;
  try {
    await cursor.open(file.localPath, file.path.endsWith('.gz'));
    let eof: boolean = false;
    while (!hasBody && !eof) {
      const page = await cursor.read();
      hasBody = page.bytesRead > 0 && page.text.trim().length > 0;
      eof = page.eof;
    }
  } catch (e) { hasBody = false; }
  finally {
    try { await cursor.close(); } catch (e) { hasBody = false; }
  }
  return hasBody;
}

/**
 * 只准备本局冻结裁决，不写终态或维护全局索引；owner在输入key和游戏锁复核后提交。
 * 真正异步FileIO负责补采/读取，旧规则的崩溃优先级与正文不可读不确定性保持不变。
 */
export async function prepareRecoveredSessionOutcome(filesDir: string, activityId: number,
  nextLaunchAt: number, explicitOutcome: LedgerOutcome | undefined = undefined,
  isCurrent: (() => boolean) | undefined = undefined, allowSharedSources: boolean = true): Promise<LedgerOutcome> {
  // 热恢复没有经过全局 resolveStale。只补采本局，绝不能把启动器仍在运行的下载活动标成中断。
  // 下一局边界继续使用既有 capture 契约，不能读到后续版本覆盖的 latest/crash 文件。
  const initialExit = await readJvmExitEvidenceAsync(filesDir, activityId);
  const manifest = await ledgerManifestAsync(filesDir, activityId);
  if (manifest !== null && manifest.state !== LedgerState.RUNNING && manifest.state !== LedgerState.INTERRUPTED
    && !manifest.outcomeSource.startsWith('platform.') && manifest.outcomeSource !== 'session.full-evidence'
    && manifest.outcomeSource !== 'session.jvm-exit' && manifest.outcomeSource !== 'session.graphics') {
    return { state: manifest.state, source: manifest.outcomeSource, summary: manifest.outcomeSummary, errorKind: manifest.errorKind };
  }
  // 恢复发现时刻不能覆盖旧局的采集边界。真实平台/JVM终点可升级，其他情况复用已保存边界；
  // 只有从未建立边界的未完局才使用本轮发现估计，结局仍不把该估计声明为真实游戏结束时间。
  const capture = await readSessionCaptureAsync(filesDir, activityId);
  const exactManifestEnd: boolean = manifest !== null && manifest.endTimeEstimated !== true
    && manifest.endedAt >= manifest.startedAt && manifest.endedAt > 0;
  const platformEnd: boolean = exactManifestEnd && manifest !== null && manifest.outcomeSource.startsWith('platform.');
  const captureEnd: number = platformEnd ? manifest!.endedAt : initialExit?.timestamp
    ?? (exactManifestEnd ? manifest!.endedAt : capture !== undefined && capture.endedAt > 0 ? capture.endedAt
      : manifest !== null && manifest.endedAt > 0 ? manifest.endedAt : Date.now());
  await checkpointSessionCaptureAsync(filesDir, activityId, captureEnd, nextLaunchAt, true, isCurrent,
    platformEnd || initialExit !== undefined || exactManifestEnd, allowSharedSources);
  // 退出文件是 JVM 请求事实，不是原生崩溃的免责证明；后续真实 crash/平台事件仍优先。
  const exit = initialExit;
  const files: EvidenceFileRecord[] = await listSessionEvidenceAsync(filesDir, activityId);
  let crash: EvidenceFileRecord | undefined = undefined;
  let unreadableCrash: boolean = false;
  for (const file of files) {
    if ((file.role !== EvidenceRole.CRASH_REPORT && file.role !== EvidenceRole.JVM_FATAL)
      || !hasSessionAttribution(file)) continue;
    // 只有明确的未产出/不适用项才可忽略。已归属本局但 missing/unavailable/
    // 未知状态的报告并不等于“不存在”，不能在读取失败后被 Stopping 掩盖。
    if (file.state === EvidenceFileState.NOT_PRODUCED || file.state === EvidenceFileState.NOT_APPLICABLE) continue;
    if (isSessionBodyCandidate(file) && await hasCrashReportBody(file)) { crash = file; break; }
    // complete/partial 等记录意味着本局已有捕获；其正文若后来消失，只能报告不确定，
    // 与从未产出的旧 baseline 占位项不同，不能借正常日志宣称该报告不存在。
    unreadableCrash = true;
  }
  let summary: string = crash === undefined ? '' : '本次启动产生了崩溃报告：' + crash.path;
  let crashAt: number = -1;
  let stopAt: number = -1;
  let position: number = 0;
  let readable: boolean = false;
  const main = files.find((file: EvidenceFileRecord): boolean => file.path === 'game/logs/latest.log'
    && isSessionBodyCandidate(file))
    ?? files.find((file: EvidenceFileRecord): boolean => file.role === EvidenceRole.MINECRAFT_OUTPUT
      && file.attribution === 'exact' && isSessionBodyCandidate(file));
  if (main !== undefined) {
    const cursor = new EvidenceTextCursor();
    let carry: string = '';
    let overlong: boolean = false;
    try {
      await cursor.open(main.localPath, main.path.endsWith('.gz'));
      let eof: boolean = false;
      let hasBody: boolean = false;
      while (!eof) {
        const page = await cursor.read();
        eof = page.eof;
        if (page.bytesRead > 0 && page.text.trim().length > 0) hasBody = true;
        // 必须收齐一行才认终态。超长正文丢弃至换行，不能将下一页行尾当成新事件。
        const parts: string[] = page.text.split('\n');
        for (let index = 0; index < parts.length; index++) {
          const part: string = parts[index];
          if (!overlong && carry.length + part.length <= 8192) carry += part;
          else overlong = true;
          if (index === parts.length - 1 && !eof) break;
          position++;
          if (!overlong) {
            if (lineIsCrashMarker(carry)) crashAt = position;
            if (lineIsClientStop(carry)) stopAt = position;
          }
          carry = '';
          overlong = false;
        }
        if (summary.length === 0) summary = SessionMarker.extractErrorSummary(page.text);
      }
      // 读取到 EOF 才能使用“最后一个关闭标记”作成功结论；partial/writing 仍可
      // 提供明确崩溃线索，但不能把已知采集缺口或未封账流表述为“完整正常关闭”。
      readable = hasBody && main.state !== EvidenceFileState.PARTIAL
        && main.state !== EvidenceFileState.WRITING;
    } catch (e) { readable = false; }
    finally {
      try { await cursor.close(); } catch (e) { readable = false; }
    }
  }
  // 只有收口方在无活动游戏后读取运行故障。不能用独立故障把本次游戏提前封成准备失败。
  const graphics = manifest === null ? undefined : await readGraphicsRuntimeFailure(filesDir, manifest);
  let outcome: LedgerOutcome;
  if (crash !== undefined || crashAt >= 0 && crashAt > stopAt) {
    outcome = { state: LedgerState.CRASHED, source: 'session.full-evidence', summary: summary || '游戏日志包含崩溃现场' };
  } else if (manifest !== null && manifest.state === LedgerState.CRASHED
    && manifest.outcomeSource.startsWith('platform.')) {
    // 精确归属的平台崩溃不能被 Stopping 或 exit(0) 请求覆盖；原始退出事实仍归档保留。
    outcome = { state: manifest.state, source: manifest.outcomeSource, summary: manifest.outcomeSummary };
  } else if (explicitOutcome !== undefined && !unreadableCrash) {
    // 游戏进程发布的显式完成事实仍低于真实本局报告及精确平台崩溃；不能以旧success journal免责。
    outcome = { state: explicitOutcome.state, source: explicitOutcome.source,
      summary: explicitOutcome.summary, errorKind: explicitOutcome.errorKind };
  } else if (graphics !== undefined && !unreadableCrash) {
    // 出帧之后的致命图形故障高于普通退出请求。真实本局崩溃和精确平台证据仍可更正。
    outcome = graphics;
  } else if (!unreadableCrash && exit !== undefined) {
    // 手机记录只证明本局已请求正常退出，不能证明平台已经执行重启或首页已获焦。
    const normalSummary = exit.source === PHONE_JVM_EXIT_SOURCE ? '手机游戏的 JVM 已请求正常退出（请求代码 0）'
      : 'JVM 已请求正常退出（请求代码 0），独立游戏进程已结束；该记录不是操作系统退出状态证明';
    outcome = { state: exit.exitCode === 0 ? LedgerState.SUCCESS : LedgerState.FAILED,
      source: 'session.jvm-exit', summary: exit.exitCode === 0 ? normalSummary
        : `JVM 已请求以非零代码 ${exit.exitCode} 退出，请查看本局日志` };
  } else if (!unreadableCrash && readable && stopAt >= 0 && stopAt > crashAt) {
    outcome = { state: LedgerState.SUCCESS, source: 'session.full-evidence', summary: '完整游戏日志记录了客户端正常关闭' };
  } else if (manifest !== null && (manifest.outcomeSource.startsWith('platform.')
    || !allowSharedSources && manifest.state !== LedgerState.RUNNING && manifest.state !== LedgerState.INTERRUPTED)) {
    // 失去可变来源只影响诊断完整性；不能据此把已提交的成功或失败改判为未知。
    outcome = { state: manifest.state, source: manifest.outcomeSource, summary: manifest.outcomeSummary };
  } else {
    outcome = { state: LedgerState.INTERRUPTED, source: 'session.full-evidence',
      summary: unreadableCrash ? '本局报告正文不可读，无法确定本次退出原因'
        : readable ? '本次游戏会话已结束，未发现明确的客户端退出或崩溃终态'
          : '游戏日志不可用或采集不完整，无法判定本次退出原因' };
  }
  // 已核验的平台时间优先；JVM 退出记录次之。日志关键词只有顺序，没有可靠墙钟终点。
  outcome.endedAt = manifest !== null && manifest.outcomeSource.startsWith('platform.')
    && manifest.endTimeEstimated !== true && manifest.endedAt > 0 ? manifest.endedAt
      : explicitOutcome?.endedAt ?? exit?.timestamp ?? (exactManifestEnd ? manifest!.endedAt : 0);
  outcome.recoveredAt = Date.now();
  return outcome;
}

/** 兼容原调用方；新协调入口使用prepare并自行复核后提交，不会由页面拥有持久恢复。 */
export async function resolveRecoveredSessionOutcome(filesDir: string, activityId: number): Promise<LedgerOutcome> {
  const nextLaunchAt = await ledgerNextLaunchAtAsync(filesDir, activityId);
  const outcome = await prepareRecoveredSessionOutcome(filesDir, activityId, nextLaunchAt);
  await ledgerEndAsync(filesDir, activityId, outcome, { nextLaunchAt: nextLaunchAt, capturePrepared: true });
  return outcome;
}
