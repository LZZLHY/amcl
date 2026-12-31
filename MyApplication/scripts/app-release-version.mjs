#!/usr/bin/env node
/**
 * 冻结数字版本。只从上次正式发行的生产提交和本次完整开发日志取流水，不用行数或本地包名代替。
 * 默认只读计算；显式 --write 才更新包配置与编译常量，不构建、不创建标签，也不修改发布推荐。
 */
import { existsSync,readFileSync,writeFileSync } from 'node:fs';
import { join,resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { execFileSync } from 'node:child_process';
import { PRODUCT_ROOT,parseJson5 } from './product-contract.mjs';
import { checkDevelopmentChangelog } from './check-dev-changelog.mjs';

const constants='commons/src/main/ets/common/Constants.ets';
const packageFile='AppScope/app.json5';
const logFile='docs/CHANGELOG.md';
const digits=/^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/;

export function readSerial(log) {
  const check=checkDevelopmentChangelog(log);
  if (!check.ok || !check.highestSerial) throw Error('开发日志中存在无效记录，不能冻结流水：'+JSON.stringify(check.errors.slice(0,2)));
  return check.highestSerial;
}

/** 每一系列从同一个正式基线计算。测试到正式允许同号，不为封版虚构开发记录。 */
export function releasePlan(previous,serial,releaseKind,series) {
  if (!['preview','stable'].includes(releaseKind) || previous.releaseKind!=='stable' ||
      ![previous.serial,previous.versionCode,serial].every(n=>Number.isSafeInteger(n)&&n>0&&n<=2147483647) ||
      serial<=previous.serial || previous.versionCode!==previous.serial) throw Error('正式基线或候选流水无效');
  const prior=previous.versionName.split('.');
  if (![3,4].includes(prior.length) || prior.some(x=>!/^(0|[1-9]\d*)$/.test(x)||!Number.isSafeInteger(Number(x))) ||
      (prior.length===4 && Number(prior[3])<1)) throw Error('正式版本身份无效');
  const [major,minor,cycle]=prior.map(Number);
  const next=series??[major,minor,cycle+1].join('.');
  if (!digits.test(next) || next.split('.').some(n=>!Number.isSafeInteger(Number(n)))) throw Error('开发系列应为三段数字');
  const [a,b,c]=next.split('.').map(Number);
  if (!(a>major || (a===major && (b>minor || (b===minor && c===cycle+1))))) throw Error('系列须前进，日常只增加第三段');
  const bridge=previous.versionName==='1.0.9';
  if ((bridge && (next!=='1.0.10'||releaseKind!=='stable')) ||
      (!bridge && prior.length===3 && previous.versionName!=='1.0.10')) throw Error('先使用最后一个三段正式版 1.0.10 完成过渡');
  const versionName=bridge?next:next+'.'+(serial-previous.serial);
  const prerelease=releaseKind==='preview';
  return {versionName,releaseKind,prerelease,tag:'v'+versionName+(prerelease?'-beta':''),
    baseSerial:previous.serial,serial,versionCode:prerelease?previous.versionCode:serial};
}

/** 编译常量是同号不同阶段的本地事实；版本名和安装码还要与实际工程配置核对。 */
export function sourceRelease(root=PRODUCT_ROOT) {
  const source=readFileSync(join(root,constants),'utf8');
  const text=name=>new RegExp("export const "+name+" = '([^']+)'").exec(source)?.[1];
  const app=parseJson5(readFileSync(join(root,packageFile),'utf8')).app;
  const releaseKind=text('APP_RELEASE_KIND');
  if (app.versionName!==text('APP_VERSION') || !['stable','preview','developer'].includes(releaseKind)) throw Error('包版本与编译常量不一致');
  const numeric=app.versionName.split('.');
  if(numeric.length===4 && numeric.every(n=>/^\d+$/.test(n))){
    const base=Number(/export const APP_BASE_SERIAL = (\d+)/.exec(source)?.[1]);
    // 公开快照不附私有开发日志，按其已冻结的版本与基线复核；私仓仍须读取真实开发流水。
    const serial=existsSync(join(root,'SOURCE_SNAPSHOT.json')) && !existsSync(join(root,logFile))
      ? base+Number(numeric[3]) : readSerial(readFileSync(join(root,logFile),'utf8'));
    if (!Number.isSafeInteger(base) || base<1 || serial<=base || String(serial-base)!==numeric[3] ||
        app.versionCode!==(releaseKind==='preview'?base:serial) || releaseKind==='developer') throw Error('四段包的流水或安装码已经变化，请重新冻结');
    return {versionName:app.versionName,versionCode:app.versionCode,releaseKind,baseSerial:base,serial};
  }
  return {versionName:app.versionName,versionCode:app.versionCode,releaseKind};
}

/** 上次基线绑定精确 Git 提交；只接受正式包及实际最高开发流水，不读取当前设备或远程可变头。 */
export function fromCommit(commit,kind,series,root=PRODUCT_ROOT) {
  if (!/^[a-f0-9]{40}$/.test(commit)) throw Error('需要上次正式版的完整生产提交');
  const git=(...args)=>execFileSync('git',['-C',root,...args],{encoding:'utf8',maxBuffer:32*1024*1024});
  git('merge-base','--is-ancestor',commit,'HEAD');
  const before=file=>git('show',commit+':'+file);
  const app=parseJson5(before(packageFile)).app;
  const declared=/export const APP_RELEASE_KIND = '([^']+)'/.exec(before(constants))?.[1];
  const previous={...app,releaseKind:declared??(app.versionName==='1.0.9'?'stable':'invalid'),serial:readSerial(before(logFile))};
  return releasePlan(previous,readSerial(readFileSync(join(root,logFile),'utf8')),kind,series);
}

/** 只改两个已知配置位置，任一字段缺失即停止，失败恢复本次读取的原始内容。 */
export function writeRelease(plan,root=PRODUCT_ROOT) {
  const paths=[join(root,packageFile),join(root,constants)];
  const old=paths.map(file=>readFileSync(file,'utf8'));
  function replace(text,re,value){
    if((text.match(re)??[]).length!==1)throw Error('版本配置缺失或重复：'+re);
    return text.replace(re,value);
  }
  let app=replace(old[0],/"versionName"\s*:\s*"[^"]+"/g,'"versionName": "'+plan.versionName+'"');
  app=replace(app,/"versionCode"\s*:\s*\d+/g,'"versionCode": '+plan.versionCode);
  let compiled=replace(old[1],/export const APP_VERSION = '[^']+'/g,"export const APP_VERSION = '"+plan.versionName+"'");
  compiled=replace(compiled,/export const APP_RELEASE_KIND = '[^']+'/g,"export const APP_RELEASE_KIND = '"+plan.releaseKind+"'");
  compiled=replace(compiled,/export const APP_BASE_SERIAL = \d+/g,'export const APP_BASE_SERIAL = '+plan.baseSerial);
  try {
    writeFileSync(paths[0],app);writeFileSync(paths[1],compiled);
    sourceRelease(root);
  } catch(error){ for(const [i,file] of paths.entries())writeFileSync(file,old[i]);throw error; }
}

if (process.argv[1] && resolve(process.argv[1])===fileURLToPath(import.meta.url)) {
  const args=process.argv.slice(2), opts={};
  while(args.length){
    const key=args.shift();
    if(!['--base-commit','--kind','--series','--write'].includes(key) || key in opts)throw Error('参数无效或重复：'+key);
    if(key!=='--write' && (!args.length||args[0].startsWith('--')))throw Error('缺少参数值：'+key);
    opts[key]=key==='--write' ? true : args.shift();
  }
  const plan=fromCommit(opts['--base-commit'],opts['--kind'],opts['--series']);
  if(opts['--write'])writeRelease(plan);
  console.log(JSON.stringify({...plan,baseCommit:opts['--base-commit'],written:!!opts['--write']}));
}
