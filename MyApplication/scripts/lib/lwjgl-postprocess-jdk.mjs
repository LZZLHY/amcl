import { execFileSync, spawnSync } from 'node:child_process';
import { realpathSync } from 'node:fs';
import { dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

// 槽准备、下载与 SDL 布局校验共用项目的 Python 入口，兼容 Windows 的 py -3。
export function locateLwjglPython() {
  const commands = process.env.AMCL_PYTHON ? [process.env.AMCL_PYTHON]
    : process.platform === 'win32' ? ['py', 'python3', 'python'] : ['python3', 'python'];
  for (const command of commands) {
    const prefix = command === 'py' && !process.env.AMCL_PYTHON ? ['-3'] : [];
    if (spawnSync(command, [...prefix, '--version']).status === 0) return { command, prefix };
  }
  throw new Error('LWJGL tools require Python 3. Set AMCL_PYTHON to its executable.');
}

// 由同一份兼容工具链配置选定编译器，运行器必须来自该 JDK 的 bin 目录。
export function lwjglJdkHome({ command, prefix } = locateLwjglPython()) {
  const query = "from lib.game_compat_inputs import jdk_tool\nprint(jdk_tool('javac', minimum=17))";
  const compiler = execFileSync(command, [...prefix, '-B', '-c', query],
    { cwd: fileURLToPath(new URL('../', import.meta.url)), encoding: 'utf8' }).trim();
  return dirname(dirname(realpathSync(compiler)));
}

export function lwjglPostprocessEnvironment(python, prefix) {
  return { ...process.env, JAVA_HOME: lwjglJdkHome({ command: python, prefix }) };
}
