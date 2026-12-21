"""构建匹配单一客户端 ABI 的独立 Fabric Vulkan 恢复模块。游戏类仅作编译输入。"""
import argparse
import hashlib
import json
import os
import re
from pathlib import Path
import subprocess
import zipfile

from lib.game_compat_inputs import (LOCK, LWJGL_LOCK, VENDORED_LOCKS, input_directory, jdk_tool, lwjgl_inputs,
                                    prepare, verified_file, vendored_classpath, vulkan_client)
from lib.game_compat_sessions import cached_build, compile_key, file_sha256, finish_build, new_compat_session

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'prebuilt/runtime-compat'
NAME = 'amcl-vulkan-recovery'
CLIENT = vulkan_client()


def output_if_changed(path, data):
    if path.exists():
        old = path.read_bytes()
        if old == data or (path.suffix == '.ets' and old.replace(b'\r\n', b'\n') == data):
            return
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)


def build(args):
    cache = input_directory(args.inputs)
    if args.download:
        verified_file(cache, CLIENT, download=True)
        return
    client = Path(os.environ.get('AMCL_VULKAN_RECOVERY_CLIENT', cache / CLIENT['file']))
    if not client.is_file():
        raise RuntimeError('请先运行 scripts/prepare-game-compat-inputs.py --download 准备锁定的快照客户端')
    with client.open('rb') as stream:
        if client.stat().st_size != CLIENT['size'] or hashlib.file_digest(stream, 'sha256').hexdigest() != CLIENT['sha256']:
            raise RuntimeError('26.4 Snapshot 1 编译输入与锁定客户端不符')
    inputs = prepare(cache)
    # 现有公共依赖缓存包含另一个版本的 client，必须在专用编译类路径中排除它。
    dependencies = inputs['classpath'][1:]
    libraries = lwjgl_inputs(('lwjgl.jar', 'lwjgl-vulkan.jar', 'lwjgl-sdl.jar'))
    classpath = [client, *vendored_classpath(), *libraries, *dependencies]
    cp = os.pathsep.join(map(str, classpath))
    sources = sorted((SOURCE / 'src-vulkan264').rglob('*.java'))
    resources = SOURCE / 'resources-vulkan264'
    recipe = [Path(__file__), ROOT / 'scripts/lib/game_compat_inputs.py', ROOT / 'scripts/lib/game_compat_sessions.py',
              ROOT / 'scripts/lib/build_dependencies.py', LOCK, LWJGL_LOCK, *VENDORED_LOCKS,
              *sources, *sorted(resources.iterdir())]
    compiler = jdk_tool('javac')
    version = subprocess.check_output([compiler, '-version'], text=True).strip()
    input_key = compile_key(ROOT, recipe, [file_sha256(path) for path in classpath], compiler, version)
    products = [ROOT / 'entry/src/main/resources/rawfile' / (NAME + '.jar'),
                ROOT / 'launch/src/main/ets/VulkanRecoveryArtifact.ets']
    # 显式输出和生命周期测试要求实际产物，不以默认构建缓存替代。
    if cached_build(ROOT, NAME, input_key, products, force=args.test or args.output is not None):
        print(f'[vulkan-recovery] UP-TO-DATE input={input_key} sha256={file_sha256(products[0])}')
        return
    directory = new_compat_session('vulkan-recovery-build', args.output)
    classes = directory / 'classes'
    classes.mkdir()
    subprocess.run([compiler, '--release', '21', '-encoding', 'UTF-8', '-proc:none',
                    '-cp', cp, '-d', str(classes), *map(str, sources)], check=True)
    entries = {}
    for f in classes.rglob('*.class'):
        key = f.relative_to(classes).as_posix()
        data = f.read_bytes()
        if not key.startswith('com/amcl/compat/vulkan264/') or int.from_bytes(data[6:8], 'big') != 65:
            raise RuntimeError('意外的恢复模块编译输出 ' + key)
        entries[key] = data
    if 'com/amcl/compat/vulkan264/RecoveryPlugin.class' not in entries:
        raise RuntimeError('缺少实际 Mixin 插件')
    for f in resources.iterdir():
        entries[f.name] = f.read_bytes().replace(b'\r\n', b'\n')
    jar = directory / (NAME + '.jar')
    with zipfile.ZipFile(jar, 'w') as writer:
        for key in sorted(entries):
            info = zipfile.ZipInfo(key, (2000, 1, 1, 0, 0, 0))
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            writer.writestr(info, entries[key])
    if args.test:
        test_classes = directory / 'test-classes'
        test_classes.mkdir()
        test_cp = str(jar) + os.pathsep + cp
        subprocess.run([jdk_tool('javac'), '--release', '25', '-proc:none', '-encoding', 'UTF-8', '-cp', test_cp,
                        '-d', test_classes, SOURCE / 'test-vulkan264/SurfaceLifecycleTest.java'], check=True)
        subprocess.run([jdk_tool('java'), '-cp', str(test_classes) + os.pathsep + test_cp,
                        'com.amcl.compat.vulkan264.SurfaceLifecycleTest'], check=True)
    data = jar.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    output_if_changed(ROOT / 'entry/src/main/resources/rawfile' / jar.name, data)
    # ArkTS 入口使用本次确实生成的制品身份，进程内按摘要发布到不可变文件路径。
    predicate = json.loads(entries['fabric.mod.json'])['depends']['fabricloader']
    if not re.fullmatch(r'>=[0-9]+(?:\.[0-9]+)*', predicate):
        raise ValueError('不支持的 Fabric Loader 版本条件 ' + predicate)
    ets = ("/** 由 build-vulkan-recovery.py 从固定快照接口生成。 */\n"
           f"export const VULKAN_RECOVERY_MIN_LOADER = '{predicate[2:]}';\n"
           f"export const VULKAN_RECOVERY_JAR = '{jar.name}';\n"
           f"export const VULKAN_RECOVERY_RUNTIME_JAR = '{NAME}-{digest}.jar';\n"
           f"export const VULKAN_RECOVERY_SIZE = {len(data)};\n"
           f"export const VULKAN_RECOVERY_SHA256 = '{digest}';\n")
    output_if_changed(ROOT / 'launch/src/main/ets/VulkanRecoveryArtifact.ets', ets.encode())
    proof = {'sha256': digest, 'size': len(data), 'clientSha256': CLIENT['sha256'],
             'entries': sorted(entries), 'sourceSha256': {f.relative_to(ROOT).as_posix():
             hashlib.sha256(f.read_bytes().replace(b'\r\n', b'\n')).hexdigest() for f in sources}}
    finish_build(ROOT, NAME, input_key, products, directory, 'receipt.json', proof, args.output is not None)
    print('[vulkan-recovery] ' + digest + ' ' + str(directory))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output')
    parser.add_argument('--inputs')
    parser.add_argument('--test', action='store_true', help='用本次 JAR 和实际客户端接口执行资源生命周期回归')
    parser.add_argument('--download', action='store_true', help='获取并核实快照编译专用输入')
    build(parser.parse_args())
