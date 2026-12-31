"""编译生产 POSIX 存储器与真实文件系统回归；Windows 经 WSL 执行，不把锁替换成模拟对象。"""
# 宿主测试临时目录统一外置，继续使用上下文退出时仅清理自身目录的语义。
from lib.workspace_paths import temporary_directory as workspace_temporary_directory
from pathlib import Path
import os
import importlib.util
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parent.parent
sources = ['entry/src/main/cpp/tests/host/runtime_slot_store_test.cpp',
           'entry/src/main/cpp/platform/runtime_slot_store.cpp']
if os.name == 'nt':
    # WSL 执行同一脚本，由共享 helper 管理二进制位置；POSIX 锁/renameat 断言仍真实运行。
    script = subprocess.check_output(['wsl', '-d', 'Ubuntu', '--exec', 'wslpath', '-a', Path(__file__).resolve().as_posix()], text=True).strip()
    subprocess.run(['wsl', '-d', 'Ubuntu', '--exec', 'python3', script], check=True, timeout=150)
    sys.exit(0)
else:
    with workspace_temporary_directory(prefix='amcl-slot-test-') as directory:
        binary = str(Path(directory) / 'test')
        subprocess.run([os.getenv('CXX', 'g++'), '-std=c++17', '-Wall', '-Wextra', '-Werror', '-pthread', '-Wl,--wrap=renameat',
                        *[str(root / source) for source in sources], '-o', binary], check=True, timeout=90)
        subprocess.run([binary], check=True, timeout=30)

        # 继续使用实际槽位和真实 NAPI 函数。只替换 JS 数据搬运及 JVM 创建。
        # 已进入启动后丢失 JS 返回时，原租约必须保留同一次接受/消耗回执。
        spec=importlib.util.spec_from_file_location('extract',root/'scripts/generate-desktop-review-tests.py')
        extract=importlib.util.module_from_spec(spec)
        spec.loader.exec_module(extract)
        native=(root/'entry/src/main/cpp/napi/napi_mc.cpp').read_text(encoding='utf8')
        body=extract.block(native,native.index('napi_value McLaunchWithProfileV2('))
        fixture=root/'entry/src/main/cpp/tests/host/slot_launch_napi.cpp.in'
        trial=Path(directory)/'launch.cpp'
        trial.write_text(fixture.read_text(encoding='utf-8').replace('@ENTRY@',body),encoding='utf8')
        bridge=Path(directory)/'lease-entry'
        subprocess.run([os.getenv('CXX','g++'),'-std=c++17','-Wall','-Wextra','-Werror','-pthread',
                        '-I'+str(root/'entry/src/main/cpp'),str(trial),str(root/sources[1]),'-o',str(bridge)],
                       check=True,timeout=90)
        # Windows 共享卷不保证和 Linux 相同的锁与目录发布语义。与上方 POSIX 用例相同，
        # 槽位仅在本机临时目录存活到子进程退出。所有测试源码、二进制和收据仍留在外部工作目录。
        with tempfile.TemporaryDirectory(prefix='amcl-slot-v2-', dir='/tmp') as posix:
            subprocess.run([str(bridge),posix],check=True,timeout=30)
