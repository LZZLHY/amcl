"""逐字编译现役SDL同窗采纳与资格函数，覆盖真实几何重发布序列和撤回修正的负对照。"""
from pathlib import Path
import importlib.util
import os
import subprocess
from lib.host_cpp import compile_cpp
from lib.workspace_paths import temporary_directory

root=Path(__file__).resolve().parents[1]
spec=importlib.util.spec_from_file_location('sdl_resume_extract',root/'scripts/generate-desktop-review-tests.py')
extract=importlib.util.module_from_spec(spec)
spec.loader.exec_module(extract)
def verify_logical_window():
    """在 SDL 正式事件泵交付尺寸，窗口必须在实际显示之后才能派发。"""
    sources=extract.patch_sources(('SDL_openharmonyamcl.c','SDL_openharmonywindow.c','SDL_openharmonywindow.h'))
    source=sources['SDL_openharmonyamcl.c']
    window=sources['SDL_openharmonywindow.c']
    start=window.index('    if (!data->native_xcomponent && (window->w != win_w')
    adopt=window[start:window.index('    OPENHARMONY_AMCL_RefreshPresentedGeometry(win_w, win_h);',start)]
    header=sources['SDL_openharmonywindow.h']
    fields=header[header.index('    int amcl_sync_width;'):header.index('    bool amcl_sync_dispatching;')+len('    bool amcl_sync_dispatching;')]
    functions=[extract.function(window,'OPENHARMONY_SetWindowSize'),extract.function(source,'OPENHARMONY_AMCL_DeliverLogicalSize'),
               extract.function(source,'OPENHARMONY_AMCL_PumpEvents')]
    template=(root/'entry/src/main/cpp/tests/host/sdl_logical_size.cpp.in').read_text(encoding='utf8')
    with temporary_directory(prefix='sdl-window-') as output:
        source_file=Path(output)/'logical.cpp'
        binary=Path(output)/('logical.exe' if os.name=='nt' else 'logical')
        def build(pump):
            source_file.write_text(template.replace('@CREATE@',adopt).replace('@PRODUCTION@','\n'.join([*functions[:-1],pump]))
                .replace('@SYNC_FIELDS@',fields),encoding='utf8')
            compile_cpp(source_file,binary,includes=[root/'entry/src/main/cpp'],defines=['AMCL_WINDOW_HOST_STATIC'])
        build(functions[-1])
        subprocess.run([str(binary)],check=True,timeout=30)
        # 保留真实的发布代次并只撤去漏通知修正，必须在参数写好到实际建窗之间复现偏差。
        wire='if (!OPENHARMONY_AMCL_DeliverLogicalSize(presented)) return;'
        assert functions[-1].count(wire)==1
        build(functions[-1].replace(wire,'presented->internal->amcl_sync_width=0; '+wire))
        bad=subprocess.run([str(binary)],capture_output=True,text=True,timeout=30)
        assert bad.returncode!=0 and 'clientW==window.w' in bad.stderr, bad.stderr
        print('PASS 干预对照：撤回同值逻辑通知会恢复 #52 的启动中窗口错位')

verify_logical_window()
files=extract.patch_sources(('SDL_openharmonyamcl.c','SDL_amclpresentation.h'))
source=files['SDL_openharmonyamcl.c']
names=['OPENHARMONY_AMCL_PublishTouchInputTarget','OPENHARMONY_AMCL_SyncVulkanWindow','OPENHARMONY_AMCL_SyncLiveWindow',
       'OPENHARMONY_AMCL_HostIsForeground','OPENHARMONY_AMCL_UpdatePresentedForeground']
production='\n\n'.join(extract.function(source,name) for name in names)
template=(root/'entry/src/main/cpp/tests/host/sdl_vulkan_input_resume.cpp.in').read_text(encoding='utf8')
with temporary_directory(prefix='sdl-vulkan-resume-') as output:
    (Path(output)/'SDL_amclpresentation.h').write_text(files['SDL_amclpresentation.h'],encoding='utf8')
    path=Path(output)/'resume.cpp';binary=Path(output)/('resume.exe' if os.name=='nt' else 'resume')
    path.write_text(template.replace('@PRODUCTION@',production),encoding='utf8')
    compile_cpp(path,binary,includes=[root/'entry/src/main/cpp/glfw'])
    subprocess.run([str(binary)],check=True,timeout=30)
    # 移除Vulkan分支后重现旧P1；不能靠一个永远通过的边界替身掩盖生产函数未参与。
    old='(void)OPENHARMONY_AMCL_SyncVulkanWindow(window, data);'
    assert production.count(old)==1
    wrong=production.replace(old,'(void)window; /* 撤回采纳，保留原资格检查。 */',1)
    path.write_text(template.replace('@PRODUCTION@',wrong),encoding='utf8')
    compile_cpp(path,binary,includes=[root/'entry/src/main/cpp/glfw'])
    result=subprocess.run([str(binary)],capture_output=True,text=True,timeout=30)
    assert result.returncode!=0 and 'CHECK line' in result.stderr
    print('PASS negative control: removing Vulkan metadata adoption reproduces input loss')
