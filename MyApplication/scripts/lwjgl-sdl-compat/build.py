"""用锁定的 LWJGL 源码为官方 SDL 事件布局生成兼容绑定，输出独立 JAR。"""
import argparse
import hashlib
import json
import shutil
import sys
import os
import subprocess
import tempfile
import urllib.request
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from lib.game_compat_inputs import jdk_tool

ANNOTATIONS = '1fad6e6be7557781e4d33729d49ae1cdc8fdda6fe477bb0cc68ce351eafdfbab'
CLASSES = ('SDL_PinchFingerEvent', 'SDL_PenProximityEvent', 'SDL_PenButtonEvent', 'SDL_PenTouchEvent',
           'SDL_PenMotionEvent', 'SDL_PenAxisEvent')
PACKAGE = 'org/lwjgl/sdl/'
GENERATED = 'modules/lwjgl/sdl/src/generated/java/' + PACKAGE

def digest(data):
    return hashlib.sha256(data).hexdigest()

def build(args):
    origin = args.jar_dir / 'lwjgl-sdl.jar'
    # 普通增量准备可能已经取得锁定的最终 JAR；重复运行只接受当前清单中的精确字节。
    current = digest(origin.read_bytes())
    manifest = json.loads((Path(__file__).resolve().parents[2]/'prebuilt/lwjgl3/modern-slot.manifest.json').read_bytes())
    final = next(row for row in manifest['jars'] if row['name'] == origin.name)
    if current == final['sha256'] and origin.stat().st_size == final['size']:
        if origin.resolve() != args.output.resolve():
            args.output.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(origin, args.output)
        return
    # 跨版本候选只接受本现代槽经通用后处理的原件，防止将旧槽类拼入新绑定。
    runtime = json.loads((Path(__file__).resolve().parents[2]/'prebuilt/sdl3/runtime-manifest.json').read_bytes())
    source = manifest['sourceCommit']
    if source != runtime['lwjglSource'] or current != runtime['lwjglOriginal']['sha256'] or origin.stat().st_size != runtime['lwjglOriginal']['size']:
        raise ValueError('SDL JAR 或 LWJGL 源提交与配方基线不符')
    args.output.parent.mkdir(parents=True, exist_ok=True)
    compiler = shutil.which(str(args.javac)) if args.javac else jdk_tool('javac', minimum=17)
    if not compiler:
        raise ValueError('无法定位 javac: ' + str(args.javac))
    javac = Path(compiler).resolve()
    java = javac.with_name('java.exe' if os.name == 'nt' else 'java')
    if not java.is_file():
        raise ValueError('所选 JDK 缺少配套的 java: ' + str(java))
    # 临时树隔离 javac 和 git apply，始终从同一个 Git 对象取源。
    with tempfile.TemporaryDirectory(dir=args.output.parent) as tmp:
        tmp = Path(tmp)
        generated = tmp / GENERATED
        generated.mkdir(parents=True)
        for name in CLASSES:
            data = subprocess.check_output(['git', '-C', args.source, 'show', source + ':' + GENERATED + name + '.java'])
            (generated / (name + '.java')).write_bytes(data)
        patch = Path(__file__).with_name('ohos-event-layout.patch').resolve()
        # 此处临时目录可能位于应用工作树内，显式把最小树设为 Git 工作目录。
        subprocess.run(['git', 'init', '-q', tmp], check=True)
        subprocess.run(['git', '-C', tmp, 'apply', '--whitespace=nowarn', patch], check=True)
        annotations = tmp / 'jspecify.jar'
        if args.annotations:
            data = args.annotations.read_bytes()
        else:
            url = 'https://repo.maven.apache.org/maven2/org/jspecify/jspecify/1.0.0/jspecify-1.0.0.jar'
            with urllib.request.urlopen(url, timeout=45) as response:
                data = response.read()
        if digest(data) != ANNOTATIONS:
            raise ValueError('JSpecify 编译依赖摘要不符')
        annotations.write_bytes(data)
        out = tmp / 'classes'
        out.mkdir()
        cp = os.pathsep.join(map(str, [args.jar_dir/'lwjgl.jar', origin, annotations]))
        subprocess.run([javac, '--release', '8', '-proc:none', '-encoding', 'UTF-8',
                        '-g:source,lines', '-classpath', cp, '-d', out, *sorted(generated.glob('*.java'))], check=True)
        compiled = {p.relative_to(out).as_posix():p.read_bytes() for p in out.rglob('*.class')}
        expected = {PACKAGE + n + suffix + '.class' for n in CLASSES for suffix in ('', '$Buffer')}
        if set(compiled) != expected:
            raise ValueError('生成类集合出现变化')
        # 源码没有 AMCL 原有的旧版 Stack 入口，复用与现代槽相同的 ASM 回填器。
        # 只处理重编的类，原 JAR 中的其它模块和类保持逐项一致。
        compat = Path(__file__).resolve().parents[1] / 'lwjgl-stack-backfill'
        asm = os.pathsep.join(map(str, sorted((compat / 'lib').glob('*.jar'))))
        tool_classes = tmp / 'backfill'
        tool_classes.mkdir()
        subprocess.run([javac, '-encoding', 'UTF-8', '-cp', asm, '-d', tool_classes,
                        compat / 'StackBackfill.java'], check=True)
        thin, restored = tmp / 'thin.jar', tmp / 'restored.jar'
        with zipfile.ZipFile(thin, 'w') as z:
            for name, bytecode in compiled.items():
                z.writestr(name, bytecode)
        subprocess.run([java, '-cp', str(tool_classes) + os.pathsep + asm, 'StackBackfill', thin, restored], check=True)
        with zipfile.ZipFile(restored) as z:
            compiled = {name: z.read(name) for name in expected}
        dest = tmp / 'lwjgl-sdl.jar'
        with zipfile.ZipFile(origin) as original, zipfile.ZipFile(dest, 'w') as adapted:
            if not expected.issubset(original.namelist()):
                raise ValueError('基线类集合不完整')
            for entry in original.infolist():
                data = compiled.get(entry.filename)
                if data is None:
                    data = original.read(entry)
                adapted.writestr(entry, data)
        dest.replace(args.output)

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, required=True)
    parser.add_argument('--jar-dir', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--javac', help='显式指定同一 JDK 的编译器路径')
    parser.add_argument('--annotations', type=Path)
    build(parser.parse_args())
