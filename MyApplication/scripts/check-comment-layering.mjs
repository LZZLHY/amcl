#!/usr/bin/env node
/**
 * 输入链路注释的只读审阅提示。20、40 行只用于定位，长度不决定退出码。
 * 与标识符检查共用文件范围及词法切分。相邻的独立块注释分别统计，
 * 避免把两个接口的说明拼成一段。结果不写入仓库，也不进入构建检查。
 */
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { resolveCommentScopeFiles, splitCommentsAndCode } from './check-comment-identifiers.mjs';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const REVIEW = 20;
const LONG = 40;

/** 各块按实际跨越的行数计数，同一行的多个注释只占一行。 */
export function measureFile(text, options) {
  const { comments } = splitCommentsAndCode(text, options);
  const blocks = [];
  let previous;
  for (const entry of comments) {
    if (previous && entry.blockOffset === previous.blockOffset && entry.line === previous.line + 1) {
      blocks.at(-1).lines++;
    } else {
      blocks.push({ startLine: entry.line, lines: 1 });
    }
    previous = entry;
  }
  const worst = blocks.reduce((a, b) => b.lines > a.lines ? b : a, { lines: 0, startLine: 0 });
  const totalLines = text.split('\n').length;
  const commentLines = new Set(comments.map(entry => entry.line)).size;
  return {
    totalLines, commentLines, pct: Math.round(commentLines * 100 / totalLines),
    worstBlock: worst.lines, worstBlockAt: worst.startLine,
    blocksOverWarn: blocks.filter(b => b.lines >= REVIEW).length,
    blocksOverLoud: blocks.filter(b => b.lines >= LONG).length,
  };
}

/** 只扫描现有输入链路。读文件出错由调用方获知，避免漏读后报零。 */
export function measureScope() {
  const perFile = {};
  let totalLines = 0, commentLines = 0, blocksOverWarn = 0, blocksOverLoud = 0;
  for (const file of resolveCommentScopeFiles()) {
    const rel = path.relative(ROOT, file).replace(/\\/g, '/');
    const m = measureFile(fs.readFileSync(file, 'utf8'), { hashComments: /\.(cmake|txt|json5)$/.test(file) });
    perFile[rel] = m;
    totalLines += m.totalLines;
    commentLines += m.commentLines;
    blocksOverWarn += m.blocksOverWarn;
    blocksOverLoud += m.blocksOverLoud;
  }
  return { fileCount: Object.keys(perFile).length, totalLines, commentLines,
    pct: totalLines ? Math.round(commentLines * 100 / totalLines) : 0,
    blocksOverWarn, blocksOverLoud, perFile };
}

/** 只输出统计或位置。旧基线写入参数和其他未知参数均不再接受。 */
function main(args) {
  if (args.some(arg => !['--json', '--worst'].includes(arg))) {
    console.error('用法 node scripts/check-comment-layering.mjs [--json | --worst]，仅供审阅，无基线写入。');
    process.exitCode = 2;
    return;
  }
  const measured = measureScope();
  if (args.includes('--json')) {
    console.log(JSON.stringify({ measured }, null, 2));
    return;
  }
  console.log(`仅供审阅。扫描 ${measured.fileCount} 个文件，≥${REVIEW} 行 ${measured.blocksOverWarn} 处，` +
    `其中 ≥${LONG} 行 ${measured.blocksOverLoud} 处。`);
  if (args.includes('--worst')) {
    const rows = Object.entries(measured.perFile).filter(([, m]) => m.worstBlock >= REVIEW);
    for (const [file, m] of rows.sort((a, b) => b[1].worstBlock - a[1].worstBlock)) {
      console.log(`${m.worstBlock >= LONG ? '重点' : '提示'} ${file}:${m.worstBlockAt}  ${m.worstBlock} 行`);
    }
  }
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) main(process.argv.slice(2));
