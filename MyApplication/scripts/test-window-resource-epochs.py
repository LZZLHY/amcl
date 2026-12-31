"""执行 WindowHost、BackendSession 和真实 SDL 补丁头的资源/几何代际及清理反例。"""
# 宿主测试临时目录统一外置，继续使用上下文退出时仅清理自身目录的语义。
from lib.workspace_paths import temporary_directory as workspace_temporary_directory
from pathlib import Path
import os
import subprocess
import tempfile
from lib.host_cpp import compile_cpp

root = Path(__file__).resolve().parent.parent
host = root / 'entry/src/main/cpp/tests/host'
with workspace_temporary_directory(prefix='amcl-window-epochs-') as temporary:
    output = Path(temporary)
    cases = [('window_host_core.cpp', 'window_host_core_test.cpp'),
             ('graphics_backend_session.cpp', 'graphics_backend_session_host_test.cpp')]
    for production, test in cases:
        source = output / test
        source.write_text('#include "' + (root / 'entry/src/main/cpp/platform' / production).as_posix() + '"\n'
            + '#include "' + (host / test).as_posix() + '"\n', encoding='utf-8')
        binary = output / (test + ('.exe' if os.name == 'nt' else '.out'))
        compile_cpp(source, binary)
        subprocess.run([str(binary)], check=True, timeout=30)
    subprocess.run(['node', str(root / 'scripts/extract-sdl3-presentation-header.mjs'),
        '--series', str(root / 'prebuilt/sdl3/upstream/series'),
        '--output', str(output / 'SDL_amclpresentation.h')], check=True, timeout=30)
    binary = output / ('sdl.exe' if os.name == 'nt' else 'sdl')
    compile_cpp(host / 'sdl_presentation_host_test.cpp', binary,
        includes=[output, root / 'entry/src/main/cpp/glfw'])
    subprocess.run([str(binary)], check=True, timeout=30)


# 沿用同一宿主窗口和真实几何客户端，额外验证系统覆写与只读重复通知的区别。
def check_buffer_override():
    import importlib.util
    spec=importlib.util.spec_from_file_location("extract",root/"scripts/generate-desktop-review-tests.py")
    extract=importlib.util.module_from_spec(spec)
    spec.loader.exec_module(extract)
    cpp=root/'entry/src/main/cpp'
    actual=(cpp/'platform/xcomponent.cpp').read_text(encoding='utf-8')
    def block(s,a):
        assert s.count(a)==1,a
        return extract.block(s,s.index(a))
    def section(s,a,b):
        k=s.index(a)
        return s[k:s.index(b,k+len(a))]
    body=[section(actual,'static OHNativeWindow* g_window = nullptr;','namespace {'),
      section(actual,'struct SurfacePublicationMutationContext {','static uint64_t PublishSurfaceMutation'),
      block(actual,'static uint64_t UpdateSurfaceMutation('),block(actual,'static int CheckedSurfaceDimension('),block(actual,'static bool ApplyRenderScaleGeometry('),
      block(actual,'static bool FirstOrPowerOfTwo('),section(actual,'enum class SurfaceRefreshCause','// 启动时机补偿入口'),
      block(actual,'static int ResolutionCheckpoint(void* window,'),
      block(actual,'static void ResolutionDrawableObserved(void*, uint64_t, uint64_t, int, int, uint32_t) {'),
      block(actual,'static int ResolutionPresented(void* window,'),block(actual,'static bool AllowsManualResolutionChange()'),
      block(actual,'extern "C" bool amclResolutionRequestPercent('),block(actual,'static void MaintainResolutionLocked() {'),
      block(actual,'extern "C" void amclResolutionMaintain(void) {'),block(actual,'extern "C" bool amclResolutionRecheck(void) {'),
      block(actual,'extern "C" void amclMaintainClientWindow(uint32_t scope) {'),
      block(actual,'extern "C" const char* amclResolutionStatusJson(void) {')]
    content=(host/'surface_buffer_review.cpp.in').read_text(encoding='utf8')
    text=content.replace('@PRODUCTION@','\n'.join(body))
    with workspace_temporary_directory(prefix='buffer-review-')as d:
        path=Path(d)/'check.cpp'
        exe=Path(d)/('check.exe' if os.name=='nt' else 'check')
        def build(data):
            path.write_text(data,encoding='utf8',newline='\n')
            compile_cpp(path,exe,includes=[cpp,cpp/'platform',cpp/'glfw'])
        build(text)
        for mode in ['repeat','overwrite','manual','resume','echo','mismatch','unknown','resize','zero',
                     'superseded-read','superseded-write','partial','failed-remedy',
                     'failed-ref','held-change','interleaved-review','client-queued','client-rejected','client-unsupported',
                     'client-superseded','client-identity','client-retry']:
            subprocess.run([str(exe),mode],check=True,timeout=12)
        # 仅撤销 Changed 的复查，确认真实旧配置一定会被同一测试识破。
        start=text.index('static void OnSurfaceChanged(')
        assert 'ReviewScaledBuffer();' in text[start:]
        build(text[:start]+text[start:].replace('ReviewScaledBuffer();','',1))
        bad=subprocess.run([str(exe),'overwrite'],capture_output=True,text=True,timeout=12)
        assert bad.returncode==40 and 'getCalls==1' in bad.stderr,bad
        print('PASS actual callback rejects the stale-buffer negative control')
check_buffer_override()
