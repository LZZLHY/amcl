"""编译现役 SDL MakeCurrent 及致命边界，验证辅助/呈现/释放同一终局语义。

正文经既有严格 patch-series 抽取器生成；驱动替身只注入 EGL 错误，不重写被测分支。
输出沿用宿主测试的外置目录，Windows 与 POSIX 都使用仓库现有编译入口。
"""
from pathlib import Path
import importlib.util
import os
import subprocess
from lib.host_cpp import compile_cpp
from lib.workspace_paths import temporary_directory

root = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location('extract', root/'scripts/generate-desktop-review-tests.py')
extract = importlib.util.module_from_spec(spec)
spec.loader.exec_module(extract)
sources = extract.patch_sources()
source = sources['SDL_openharmonyopengl.c']
names = ['OPENHARMONY_GLES_MarkRendererRestartRequired', 'OPENHARMONY_GLES_MarkRendererFatalWithError',
         'OPENHARMONY_GLES_MarkRendererFatal', 'OPENHARMONY_GLES_SetCurrentCache',
         'OPENHARMONY_GLES_RestorePreviousBinding', 'OPENHARMONY_GLES_IsRecoverableSurfaceError',
         'OPENHARMONY_GLES_IsFatalContextError', 'OPENHARMONY_GLES_IsRecoveryDeferred',
         'OPENHARMONY_GLES_ContextBindingAllowed',
         'OPENHARMONY_GLES_ReplaySwapIntervalWithError', 'OPENHARMONY_GLES_ReplaySwapInterval',
         'OPENHARMONY_GLES_CurrentMatches', 'OPENHARMONY_GLES_ConfirmCachedBinding',
         'OPENHARMONY_GLES_DeferredBind',
         'OPENHARMONY_GLES_ClearDeferredBind', 'OPENHARMONY_GLES_RetryDeferredBind',
         'OPENHARMONY_GLES_RequireRedraw', 'OPENHARMONY_GLES_MakeCurrent',
         'SDLCALL OPENHARMONY_GLES_FrameSample', 'OPENHARMONY_GLES_LoadLibrary',
         'OPENHARMONY_AMCL_ObservedSwap', 'OPENHARMONY_GLES_SetSwapInterval',
         'OPENHARMONY_GLES_GetSwapInterval','OPENHARMONY_GLES_SwapWindow']
production = '\n\n'.join(extract.function(source, name) for name in names)
production += '\n\n' + extract.function(sources['SDL_video.c'], 'SDL_GL_MakeCurrent')
production += '\n\n' + extract.function(sources['SDL_video.c'], 'SDL_GL_SwapWindow')
template = (root/'entry/src/main/cpp/tests/host/sdl_context_loss.cpp.in').read_text(encoding='utf-8')
# 使用产品同一份 C 表。测试不会另造一套布局或缩短原生产接口。
template = template.replace('@REVIEW_HEADER@', (root/'entry/src/main/cpp/platform/drawable_review_abi.h').as_posix())
# 在换面替身中运行窗口模块实际提交逻辑，覆盖相同地址、相同发布代次的真换面。
window_owner = (root/'prebuilt/sdl3/upstream/window/SDL_openharmonyamcl.c').read_text(encoding='utf-8')
template = template.replace('@COMMIT_DRAWABLE@', extract.function(window_owner, 'OPENHARMONY_AMCL_CommitRecoveredDrawable'))
template = template.replace('@FRAME_TESTS@', (root/'entry/src/main/cpp/tests/host/sdl_frame_delivery.cpp.in').read_text(encoding='utf-8'))
with temporary_directory(prefix='sdl-context-loss-') as output:
    path = Path(output)/'test.cpp'
    path.write_text(template.replace('@PRODUCTION@', production), encoding='utf-8')
    binary = Path(output)/('test.exe' if os.name == 'nt' else 'test')
    compile_cpp(path, binary)
    subprocess.run([str(binary)], check=True, timeout=30)
    # 独立撤销每道保护，让释放、辅助面、公共缓存和主面换代的回归各自触发行为断言。
    mutations = [
        ('release', 'if (!result && OPENHARMONY_GLES_IsFatalContextError(release_error))',
         'if (false && OPENHARMONY_GLES_IsFatalContextError(release_error))'),
        ('auxiliary', 'if (OPENHARMONY_GLES_IsFatalContextError(makecurrent_error)) {',
         'if (false && OPENHARMONY_GLES_IsFatalContextError(makecurrent_error)) {'),
        ('public-cache', 'if (context && _this->GL_MakeCurrent == OPENHARMONY_GLES_MakeCurrent &&',
         'if (false && _this->GL_MakeCurrent == OPENHARMONY_GLES_MakeCurrent &&'),
    ]
    mutations.extend([
        ('new-drawable', 'if (data->amcl_drawable_revision != drawn_revision || data->amcl_unconfirmed_drawable || !drawn_ready) {', 'if (false) {'),
        ('stale-draw', 'if (videodata->amcl_nativegl_context && !OPENHARMONY_GLES_CurrentMatches(_this, window, context)) {',
         'if (false && !OPENHARMONY_GLES_CurrentMatches(_this, window, context)) {')
    ])
    for label, before, after in mutations:
        wrong = production.replace(before, after, 1)
        assert wrong != production, label
        path.write_text(template.replace('@PRODUCTION@', wrong), encoding='utf-8')
        compile_cpp(path, binary)
        rejected = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
        assert rejected.returncode != 0 and 'line ' in rejected.stderr, (label, rejected)
        print('PASS: SDL context-lost negative control rejected: ' + label)
