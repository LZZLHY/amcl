/** CI 页面 AST 兼容只变换声明，保留方法体字节和注释/字符串中的示例。 */
import assert from 'node:assert/strict';
import ts, { normalizeStructDeclarations } from './lib/ets-compiler.mjs';
import { loadActionComponent } from './lib/unified-actions-fixture.mjs';
const body = 'method(value: string): string { return value + "struct Fake {"; }';
const source = '// struct Comment {\nconst text = `\nstruct StringExample {\n`;\n'
  + '@Component\nexport struct Page {\n' + body + '\n}\n';
const normalized = normalizeStructDeclarations(source);
assert.equal(normalized.length, source.length);
assert(normalized.includes('struct Comment {'));
assert(normalized.includes('struct StringExample {'));
assert(normalized.includes(body));
assert(normalized.includes('export class  Page {'));
const ast = ts.createSourceFile('Page.ets', source, ts.ScriptTarget.Latest, true);
const page = ast.statements.find(node => node.members?.some(member => member.name?.getText(ast) === 'method'));
assert(page, 'the actual page method must be present on SDK and plain TypeScript');
assert.equal(page.members.find(member => member.name?.getText(ast) === 'method').getText(ast), body);
console.log('PASS ETS host parser: declaration compatibility and exact production method body');

// 同一个真实导航文件有多个 ArkUI 组件。用内存中的辅助声明验证识别的边界，
// 既不能把兄弟组件的布局送给通用 TS，也不能一并扔掉正常的类和枚举。
const menu = 'entry/src/main/ets/components/GameSettingsNavigation.ets';
const Directory = loadActionComponent(menu, 'GameSettingsDirectory', {
  dependencies: { commons: { AppIconName: {} }, './TouchEditorTheme': { EditorPalette: class {} } },
  mutate(text) {
    const target = 'export struct GameSettingsDirectory {';
    assert.equal(text.split(target).length, 2);
    return text.replace(target, target + '\n  hostMark: string = new NavigationHelper().label()') +
      '\n// struct Other {}\nenum NavigationKind { Current = 4 }\n' +
      'export class NavigationHelper { label(): string { return "class 辅助 " + NavigationKind.Current; } }\n';
  },
});
const directory = new Directory();
assert.equal(directory.hostMark, 'class 辅助 4');
assert.equal(directory.summary_('resolution'), '仅本局');
assert.equal(directory.summary_('layout'), '当前方案');
assert.equal(directory.build, undefined, '非绘制模式不得引入组件入口');
console.log('PASS sibling components isolated while ordinary classes, enums and real navigation methods execute');
