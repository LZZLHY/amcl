"""抽取完整生产呈现函数，验证零尺寸/重建/失败与成功事实贯穿到EGL证据序列。"""
# 宿主测试临时目录统一外置，继续使用上下文退出时仅清理自身目录的语义。
from lib.workspace_paths import temporary_directory as workspace_temporary_directory
from pathlib import Path
import importlib.util
import argparse
import os
import re
import subprocess
import tempfile
from lib.host_cpp import compile_cpp

root=Path(__file__).resolve().parent.parent
spec=importlib.util.spec_from_file_location('extract', root/'scripts/generate-desktop-review-tests.py')
extract=importlib.util.module_from_spec(spec);spec.loader.exec_module(extract)
args=argparse.ArgumentParser()
args.add_argument('--source-root',type=Path,default=root/'prebuilt/mobilegl/src')
module=args.parse_args().source_root.resolve()/'MobileGL'
template=(root/'entry/src/main/cpp/tests/host/mobilegl_present_result.cpp.in').read_text(encoding='utf-8')
# 重建、最终创建和几何选择同样取自锁定提供者。驱动替身只记录传入的目标、调用次序及实际结果。
for token,path,signature in [
    ('@DROP_FRAME@','MG_Backend/DirectVulkan/Renderer/VulkanRendererPresent.cpp','    void VulkanRenderer::DropUnacquiredFrame() {'),
    ('@CHECK_RESIZE@','MG_Backend/DirectVulkan/Renderer/VulkanRendererPresent.cpp','    void VulkanRenderer::CheckSwapchainResize() {'),
    ('@REBUILD@','MG_Backend/DirectVulkan/Renderer/VulkanRendererPresent.cpp','    VkResult VulkanRenderer::RecreateSwapchain() {'),
    ('@CREATE@','MG_Backend/DirectVulkan/Renderer/VulkanRendererDevice.cpp','    void VulkanRenderer::CreateSwapchain('),
    ('@MANAGED_GEOMETRY@','MG_Backend/DirectVulkan/Renderer/SwapchainGeometry.h','    inline bool ChooseManagedGeometry('),
    ('@QUARTER@','MG_Backend/DirectVulkan/Renderer/SwapchainGeometry.h','    inline bool IsQuarterTurnSurfaceTransform('),
    ('@VULKAN_PRESENT@','MG_Backend/DirectVulkan/Renderer/VulkanRendererPresent.cpp','    PresentationResult VulkanRenderer::Present() {'),
    ('@CHOOSE_MODE@','MG_Backend/DirectVulkan/Renderer/SwapchainObject.cpp','    VkPresentModeKHR SwapchainObject::ChooseSwapchainPresentMode('),
    ('@RENDERER_INTERVAL@','MG_Backend/DirectVulkan/Renderer/VulkanRendererPresent.cpp','    void VulkanRenderer::SetSwapInterval('),
    ('@RETARGET@','MG_Backend/DirectVulkan/Renderer/VulkanRendererPresent.cpp','    Bool VulkanRenderer::ActivateSurfaceTarget('),
    ('@DIRECT_INTERVAL@','MG_Backend/DirectVulkan/DirectVulkan.cpp','    void SetSwapInterval('),
    ('@BACKEND_INTERVAL@','MG_Backend/BackendObject.cpp','    void BackendObject::SetEGLSwapInterval('),
    ('@BACKEND_SWAP@','MG_Backend/BackendObject.cpp','    Bool BackendObject::SwapEGLBuffers('),
    ('@REGISTRY_SWAP@','MG_Backend/EGLSurfaceRegistry.cpp','    Bool EGLSurfaceRegistry::Swap('),
    ('@SWAP_DAMAGE@','MG_Impl/EGLImpl/EGLImpl.cpp','    EGLBoolean SwapBuffersWithDamage('),
    ('@EGL_SWAP@','MG_Impl/EGLImpl/EGLImpl.cpp','    EGLBoolean SwapBuffers('),
    ('@SEQUENCE@','MG_Impl/EGLImpl/EGLImpl.cpp','    std::uint64_t PresentedSequence()')]:
    source=(module/path).read_text(encoding='utf-8')
    template=template.replace(token,extract.block(source,source.index(signature)))

# EGL 窗口缓存的写入和公开查询也编译生产正文；测试只替代对象容器/驱动，不复制
# “正尺寸是否可发布、pbuffer 是否可覆盖”等判据。限定类名替换仅适配宿主夹具名。
core=(module/'MG_State/EGLState/Core.cpp').read_text(encoding='utf-8')
for token,signature in [
    ('@UPDATE_DRAWABLE@','            void EGLContext::UpdateWindowDrawableExtent('),
    ('@QUERY_SURFACE@','            Bool EGLContext::QuerySurface(')]:
    template=template.replace(token,extract.block(core,core.index(signature)).replace('EGLContext::','State::').replace('const_cast<EGLContext*>','const_cast<State*>'))

# 默认排序同样从真实头文件取，不能用夹具自行重写的排名掩盖上游行为变化。
header=(module/'MG_Backend/DirectVulkan/Renderer/SwapchainObject.h').read_text(encoding='utf-8')
ranking=re.search(r'static constexpr VkPresentModeKHR s_desiredPresentModes\[\]\s*\{[^}]+\};',header).group()
template=template.replace('@RANKING@',ranking)
backend=(module/'MG_Backend/DirectVulkan/BackendObject_DirectVulkan.cpp').read_text(encoding='utf-8')
# 真实函数表的 void 回调负责把驱动返回值交给调用线程，测试不可自行模拟这一步成功。
wire=re.search(r'funcsTable\.Present\s*=\s*(\[\]\s*\{[^}]+\});',backend)
template=template.replace('@DIRECT_PRESENT_CALLBACK@',wire.group(1)).replace('@MODULE@',module.as_posix())
with workspace_temporary_directory(prefix='amcl-mobilegl-present-') as temporary:
    source=Path(temporary)/'test.cpp';source.write_text(template,encoding='utf-8')
    binary=Path(temporary)/('test.exe' if os.name=='nt' else 'test')
    compile_cpp(source,binary,standard='c++20');subprocess.run([str(binary)],check=True,timeout=30)
    # 恢复“调用完即成功”的旧语义必须被相同跨层用例击穿，不用另一份模型当反控。
    needle='PublishPresentationResult(Present());'
    assert template.count(needle)==1
    source.write_text(template.replace(needle,'(void)Present(); PublishPresentationResult({PresentationStatus::Presented,true,0});'),encoding='utf-8')
    compile_cpp(source,binary,standard='c++20')
    rejected=subprocess.run([str(binary)],capture_output=True,text=True,timeout=30)
    # 新增尺寸检查可能先于呈现序列检查击穿该反控；两者都必须来自同一生产链。
    assert rejected.returncode!=0 and any(marker in rejected.stderr for marker in ('PresentedSequence()', 'width ==')),rejected
    print('PASS: unconditional-success backend negative control rejected')
    # 撤回OHOS切换资格更新后，pbuffer会错误沿用窗口VSync；必须由相同真实retarget用例拒绝。
    needle='m_presentsToAppWindow = window != NativeWindowType{};'
    assert template.count(needle)==1
    source.write_text(template.replace(needle,'/* negative: retain old window classification */'),encoding='utf-8')
    compile_cpp(source,binary,standard='c++20')
    rejected=subprocess.run([str(binary)],capture_output=True,text=True,timeout=30)
    assert rejected.returncode!=0 and 'm_presentsToAppWindow' in rejected.stderr,rejected
    print('PASS: stale OHOS window/pbuffer classification negative control rejected')
    # 撤回实际尺寸回传，旧“呈现成功但 query 永远为零”必须由同一跨层用例拒绝。
    needle='publish ? result.drawableWidth : 0'
    assert template.count(needle)==1
    source.write_text(template.replace(needle,'0 /* negative: omit actual drawable width */'),encoding='utf-8')
    compile_cpp(source,binary,standard='c++20')
    rejected=subprocess.run([str(binary)],capture_output=True,text=True,timeout=30)
    assert rejected.returncode!=0 and 'width ==' in rejected.stderr,rejected
    print('PASS: missing actual drawable publication negative control rejected')
    # 预旋转后的图像宽高不能冒充 GL 应用坐标域；两个域刻意采用相反宽高。
    needle='presentedDrawableExtent = m_swapchainObject.GetSurfaceExtent();'
    assert template.count(needle)==1
    source.write_text(template.replace(needle,'presentedDrawableExtent = m_swapchainObject.GetExtent();'),encoding='utf-8')
    compile_cpp(source,binary,standard='c++20')
    rejected=subprocess.run([str(binary)],capture_output=True,text=True,timeout=30)
    assert rejected.returncode!=0 and 'width ==' in rejected.stderr,rejected
    print('PASS: pre-rotated image extent negative control rejected')

    # 拒绝、等待和退休分别注入。过期登记必须在进入驱动前停止，已退休的旧链不能冒领新代目标。
    # 替换所有资格复核重现漏判，保证不是下一处重复判断碰巧兜底。
    assert 'change.Current()' in template
    negative = template.replace('!change.Current()', 'false /* negative: accept stale rebuild */')
    source.write_text(negative, encoding='utf-8')
    compile_cpp(source,binary,standard='c++20')
    rejected=subprocess.run([str(binary)],capture_output=True,text=True,timeout=30)
    assert rejected.returncode!=0 and 'driver::waits' in rejected.stderr,rejected
    print('PASS: refused change cannot reach the driver wait')
    # 等待期间换代时不能销毁原交换链。仅删除等待后的复核，前置判断仍然有效。
    at=template.index('const VkResult idle = vkDeviceWaitIdle(m_device);')
    guard='if (!change.Current()) return VK_NOT_READY;'
    assert guard in template[at:]
    source.write_text(template[:at]+template[at:].replace(guard,'',1),encoding='utf-8')
    compile_cpp(source,binary,standard='c++20')
    rejected=subprocess.run([str(binary)],capture_output=True,text=True,timeout=30)
    assert rejected.returncode!=0 and 'driver::retires' in rejected.stderr,rejected
    print('PASS: generation lost during wait cannot retire the old chain')
