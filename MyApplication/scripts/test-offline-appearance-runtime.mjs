/** 检查原认证代理及本地外观注入的真实拒绝边界，对普通 Java 启动参数留正向对照。 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import compiler from './lib/ets-compiler.mjs';
const file = 'launch/src/main/ets/LaunchProfileBuilder.ets';
const source = fs.readFileSync(new URL('../'+file,import.meta.url),'utf8');
const tree = compiler.createSourceFile(file,source,compiler.ScriptTarget.Latest,true);
const guard = tree.statements.find(n=>compiler.isFunctionDeclaration(n)&&n.name?.getText(tree)==='isAlternativeAuthArgument');
assert.ok(guard);
const js=compiler.transpileModule(guard.getText(tree),{compilerOptions:{module:compiler.ModuleKind.CommonJS,target:compiler.ScriptTarget.ES2020}}).outputText;
const api={}; new Function('exports',js)(api);
const blocked=api.isAlternativeAuthArgument;
for (const arg of ['-javaagent:/data/authlib-injector.jar=https://example.invalid',
  '-Dauthlibinjector.side=client','-javaagent:"/data/Authlib_Injector.jar"','-javaagent:/path/nide8auth.jar',
  '-DMINECRAFT.API.AUTH.HOST=https://example.invalid','-Dminecraft.api.env=custom']) {
  assert.equal(blocked(arg),true, arg);
}
for (const arg of ['-Djava.library.path=/data','-javaagent:/data/AMCL-CPU.jar','-Djava.net.preferIPv6Addresses=false','-Xms2G']) {
  assert.equal(blocked(arg),false,arg);
}
assert(!source.includes('setAuthlibInjector('));
console.log('PASS JVM identity guard rejects legacy identity injection and keeps unrelated settings');

// 真实游戏参数检查应拒绝版本清单夹带的其他身份，兼容连字符和老版本缺少的可选参数。
const matchNode=tree.statements.find(n=>compiler.isFunctionDeclaration(n)&&n.name?.getText(tree)==='matchesPlayerArguments');
const matchExports={};new Function('exports',compiler.transpileModule(matchNode.getText(tree),{compilerOptions:{
  module:compiler.ModuleKind.CommonJS,target:compiler.ScriptTarget.ES2020}}).outputText)(matchExports);
const matches=args=>matchExports.matchesPlayerArguments(args,'Steve','0123-abcd','fixture');
assert.equal(matches(['--username','Steve','--uuid','0123abcd','--accessToken','fixture','--userType','msa']),true);
assert.equal(matches(['--server','example.invalid','--username','Steve']),true);
for (const args of [['--username','Other'],['--uuid=dead-beef'],['--accessToken','different'],
  ['--username=Steve','--userNAME','Other'],['--userType','legacy'],['--accessToken']]) assert.equal(matches(args),false);
// 旧模板同样只能消费本次核验过的会话，重复参数也拒绝。
assert.equal(matches(['--session','token:fixture:0123abcd']),true);
assert.equal(matches(['--session=token:fixture:deadbeef']),false);
assert.equal(matches(['--session','token:fixture:0123abcd','--session=token:fixture:0123abcd']),false);
