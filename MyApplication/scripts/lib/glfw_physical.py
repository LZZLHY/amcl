"""编译本次真实 GLFW 前端和完整 BackendSession，测试延迟退休及同址换面。

计数器位于模拟驱动而非生产判断中。故意删掉两处交接后，交换和轮询的同址错误必须都被击穿。
"""
import os
import runpy
import subprocess

from lib.host_cpp import compile_cpp


def run_physical_handoff(root, work):
    cpp = root / 'entry/src/main/cpp'
    fixtures = cpp / 'tests/host/desktop_review'
    extract = runpy.run_path(str(root / 'scripts/generate-desktop-review-tests.py'))
    source = (cpp / 'glfw/glfw_compat.cpp').read_text(encoding='utf-8')
    # 与现有 EGL 测试共用同一套系统调用边界。物理测试直接链接 BackendSession，
    # 替身不能替生产代码决定是原地改尺寸、换面还是仍需等待。
    driver = (fixtures / 'glfw_context.cpp.in').read_text(encoding='utf-8')
    assert driver.count('@PRODUCTION@') == 1
    methods = [
        'glfwGraphicsRestartRequired', 'recordGlfwEglFailure', 'clearEglContextOwnershipAfterDetach',
        'clearEglTlsAfterPartialDetach', 'recordGraphicsBackendSessionPresent', 'suspendGraphicsBackendSession',
        'resumeGraphicsBackendSession', 'resizeGraphicsBackendSession', 'markEglSurfaceDetachPending',
        'isBackendSurfaceReady', 'consumePublishedSurfaceState', 'glfwSwapBuffers', 'glfwSwapInterval',
    ]
    signature = 'static long long scheduleSurfaceRecovery(GLFWwindow* window) {'
    assert source.count(signature) == 1
    functions = [extract['block'](source, source.index(signature))]
    functions.extend(extract['function'](source, method) for method in methods)
    template = (fixtures / 'glfw_physical.cpp.in').read_text(encoding='utf-8')
    assert template.count('@STOCK_FIXTURE@') == template.count('@PRODUCTION@') == 1
    src = template.replace('@STOCK_FIXTURE@', driver.split('@PRODUCTION@')[0])
    src = src.replace('@PRODUCTION@', '\n\n'.join(functions))

    # 生成物使用宿主项目的临时目录，在同一个生命周期内编译、运行并回收。
    suffix = '.exe' if os.name == 'nt' else ''

    def check(name, body, case=None):
        path = work / (name + '.cpp')
        binary = work / (name + suffix)
        path.write_text(body, encoding='utf-8', newline='\n')
        compile_cpp(path, binary, includes=[cpp / 'platform', cpp])
        command = [str(binary)] if case is None else [str(binary), str(case)]
        result = subprocess.run(command, capture_output=True, text=True, timeout=30)
        if case is None:
            assert result.returncode == 0 and 'release conservation PASS' in result.stdout, result
        else:
            assert result.returncode != 0 and 'acceptedStale' in result.stderr, result

    check('physical', src)
    for key, original, weaker, number in [
        ('address', 'if (replacedInSwap || replacedDuringPoll ||', 'if (replacedDuringPoll ||', 3),
        ('poll', 'window->redrawAfterPoll = !presentationCheckpoint;', 'window->redrawAfterPoll = false;', 9),
    ]:
        assert src.count(original) == 1, key
        check('withdraw-' + key, src.replace(original, weaker), number)
    print('PASS GLFW physical handoff: 10 cases and two same-address negative controls')
