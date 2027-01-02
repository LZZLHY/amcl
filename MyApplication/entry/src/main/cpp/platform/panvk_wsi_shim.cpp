// libpanvk_wsi_shim.so — 给 Mesa panvk (kbase 后端, headless WSI) 补一套 OHOS 可用的
// surface / swapchain 仿真层，对外呈现为“类 ICD”的 vkGetInstanceProcAddr。
//
// 背景：
//   * panvk 当前在 HarmonyOS 上只能以 headless WSI 运行（没有 VK_KHR_surface /
//     VK_OHOS_surface / VK_KHR_swapchain），而 AMCL 的 libamcl_vulkan_wsi 以及
//     GLFW/LWJGL/Minecraft 都按标准 WSI 流程调用。
//   * 本 shim 截获 instance / device 级的 WSI 入口，自己维护 VkSurfaceKHR /
//     VkSwapchainKHR，交换链图像是普通的 panvk VkImage（设备本地、tiled、可渲染），
//     vkQueuePresentKHR 时用内部命令缓冲把图像 copy 到 host-visible buffer，
//     再写进 OHNativeWindow（XComponent surface）并 FlushBuffer。
//
// 对外导出：vk_icdGetInstanceProcAddr / vkGetInstanceProcAddr /
//           vk_icdNegotiateLoaderICDInterfaceVersion / vk_icdGetPhysicalDeviceProcAddr
//
// 不提供：时间线 present fence、swapchain maintenance1、色彩空间扩展等。

#define VK_NO_PROTOTYPES 1
#include <vulkan/vulkan.h>

#include <native_buffer/native_buffer.h>
#include <native_window/buffer_handle.h>
#include <native_window/external_window.h>

#include <dlfcn.h>
#include <fcntl.h>
#include <poll.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <map>
#include <mutex>
#include <string>
#include <vector>

namespace {

constexpr VkStructureType kSurfaceCreateInfoOhosType = static_cast<VkStructureType>(1000685000);

inline double NowMs() {
  using namespace std::chrono;
  return duration<double, std::milli>(steady_clock::now().time_since_epoch()).count();
}

double Pct(std::vector<double> v, double p) {
  if (v.empty()) return -1.0;
  std::sort(v.begin(), v.end());
  const double idx = p * static_cast<double>(v.size() - 1);
  const size_t lo = static_cast<size_t>(idx);
  const size_t hi = lo + 1 < v.size() ? lo + 1 : lo;
  const double frac = idx - static_cast<double>(lo);
  return v[lo] * (1.0 - frac) + v[hi] * frac;
}

std::string StatLine(const char* name, const std::vector<double>& v) {
  if (v.empty()) return std::string(name) + ": n=0";
  char buf[160];
  std::snprintf(buf, sizeof(buf), "%s: n=%zu p50=%.2f p95=%.2f max=%.2f", name, v.size(), Pct(v, 0.5), Pct(v, 0.95),
                Pct(v, 1.0));
  return std::string(buf);
}
constexpr char kSurfaceExtName[] = "VK_KHR_surface";
constexpr char kOhosSurfaceExtName[] = "VK_OHOS_surface";
constexpr char kSwapchainExtName[] = "VK_KHR_swapchain";

struct OhosSurfaceCreateInfo {
  VkStructureType sType;
  const void* pNext;
  VkFlags flags;
  OHNativeWindow* window;
};

struct DeviceState {
  VkInstance instance = VK_NULL_HANDLE;
  VkPhysicalDevice phys = VK_NULL_HANDLE;
  VkQueue queue = VK_NULL_HANDLE;
  uint32_t queueFamily = 0;
  VkCommandPool pool = VK_NULL_HANDLE;
  VkFence fence = VK_NULL_HANDLE;  // 兼容保留（不再用于同步等待）
  bool ready = false;
  // acquire 用：预先录制好的空命令缓冲环形表（提交只 signal 信号量/应用 fence，不做 CPU 等待）
  std::vector<VkCommandBuffer> emptyCbs;
  size_t emptyNext = 0;
  // 零拷贝 present 用：16 深环形命令缓冲 + 可导出 sync_file 的 fence（不等待 CPU）
  std::vector<VkCommandBuffer> gpuCbs;
  size_t gpuNext = 0;
  std::vector<VkFence> displayFences;
  size_t displayNext = 0;
  bool displayFenceExportable = false;
  PFN_vkGetFenceFdKHR getFenceFd = nullptr;
  // CPU 回退路径用：8 深环形命令缓冲 + fence（需要等待 GPU 完成读回）
  std::vector<VkCommandBuffer> cpuCbs;
  std::vector<VkFence> cpuFences;
  std::vector<uint8_t> cpuFenceUsed;
  size_t cpuNext = 0;
  // 零拷贝 present 时序诊断：RequestBuffer 阻塞 / 录制提交 / fence 导出 / FlushBuffer / 帧间隔 / GPU fence 延迟
  struct PresentProfile {
    std::vector<double> reqWaitMs;
    std::vector<double> recordSubmitMs;
    std::vector<double> exportMs;
    std::vector<double> flushMs;
    std::vector<double> intervalMs;
    std::vector<double> gpuMs;
    std::vector<std::pair<int, double>> fenceProbes;  // dup 的 sync_file fd + CPU 提交时刻
    double lastFlushMs = -1.0;
    uint32_t frames = 0;
    uint32_t alreadySignaled = 0;
  } prof;
};

struct OhosSurface {
  OHNativeWindow* window = nullptr;
  uint32_t width = 0;
  uint32_t height = 0;
  uint32_t queryCount = 0;
};

struct WindowImage {
  VkImage image = VK_NULL_HANDLE;
  VkDeviceMemory memory = VK_NULL_HANDLE;
  int fd = -1;  // dup 后的 dma-buf fd（销毁时关闭）
  uint32_t width = 0;
  uint32_t height = 0;
  uint32_t stride = 0;
  VkFormat format = VK_FORMAT_UNDEFINED;
  VkImageLayout layout = VK_IMAGE_LAYOUT_UNDEFINED;
  int32_t ohosFormat = 0;
  uint64_t lastUsed = 0;
};

struct OhosSwapchain {
  VkDevice device = VK_NULL_HANDLE;
  VkSurfaceKHR surface = VK_NULL_HANDLE;
  VkFormat format = VK_FORMAT_R8G8B8A8_UNORM;
  VkColorSpaceKHR colorSpace = VK_COLOR_SPACE_SRGB_NONLINEAR_KHR;
  VkExtent2D extent{0, 0};
  uint32_t imageCount = 0;
  std::vector<VkImage> images;
  std::vector<VkDeviceMemory> memories;
  VkBuffer readback = VK_NULL_HANDLE;
  VkDeviceMemory readbackMem = VK_NULL_HANDLE;
  void* readbackPtr = nullptr;
  VkFence presentFence = VK_NULL_HANDLE;
  uint32_t nextIndex = 0;
  uint64_t acquired = 0;
  uint64_t presented = 0;
  // 零拷贝呈现：OHNativeWindow buffer fd -> 导入的线性 VkImage（按 fd 缓存）
  std::map<int32_t, WindowImage> windowImages;
  uint64_t windowImageUse = 0;
  bool gpuPresentLogged = false;
  bool cpuFallbackLogged = false;
  bool exportFailLogged = false;
};

std::recursive_mutex gMutex;
void* gPanvkLib = nullptr;
PFN_vkGetInstanceProcAddr gPanvkGipa = nullptr;
std::map<uintptr_t, OhosSurface*> gSurfaces;
std::map<uintptr_t, DeviceState> gDevices;
std::map<uintptr_t, uintptr_t> gQueueToDevice;
std::map<uintptr_t, VkInstance> gPhysToInstance;
VkInstance gLastInstance = VK_NULL_HANDLE;

template <typename T>
inline uintptr_t Bits(T handle) {
  return static_cast<uintptr_t>(reinterpret_cast<uintptr_t>(handle));
}

template <typename T>
inline T Handle(uintptr_t v) {
  return reinterpret_cast<T>(static_cast<uintptr_t>(v));
}

void Log(const char* fmt, ...) {
  char buf[512];
  va_list args;
  va_start(args, fmt);
  std::vsnprintf(buf, sizeof(buf), fmt, args);
  va_end(args);
  std::fprintf(stderr, "[panvk-wsi] %s\n", buf);
  std::fflush(stderr);
}

// 非阻塞检查之前 dup 出来的 sync_file fence：一旦可读就认为 GPU 已完成该帧 copy
void PollFenceProbes(DeviceState& ds) {
  const double now = NowMs();
  auto& p = ds.prof;
  for (auto it = p.fenceProbes.begin(); it != p.fenceProbes.end();) {
    struct pollfd pfd{};
    pfd.fd = it->first;
    pfd.events = POLLIN;
    const int r = poll(&pfd, 1, 0);
    if (r > 0 && (pfd.revents & POLLIN)) {
      p.gpuMs.push_back(now - it->second);
      close(it->first);
      it = p.fenceProbes.erase(it);
    } else {
      ++it;
    }
  }
}

void PrintPresentProfile(DeviceState& ds) {
  auto& p = ds.prof;
  PollFenceProbes(ds);
  Log("present profile: frames=%u interval[%s]", p.frames, StatLine("", p.intervalMs).c_str() + 2);
  Log("  cpu: %s", StatLine("requestWait", p.reqWaitMs).c_str());
  Log("  cpu: %s", StatLine("record+submit", p.recordSubmitMs).c_str());
  Log("  cpu: %s", StatLine("fenceExport", p.exportMs).c_str());
  Log("  cpu: %s", StatLine("flushBuffer", p.flushMs).c_str());
  Log("  gpu: %s alreadySignaledAtExport=%u unresolved=%zu", StatLine("fenceLatency", p.gpuMs).c_str(),
      p.alreadySignaled, p.fenceProbes.size());
  for (auto& fp : p.fenceProbes) close(fp.first);
  p.fenceProbes.clear();
  p = DeviceState::PresentProfile{};
}

// ---- 帧节拍器：把 present 锁到显示 vsync 上（仿真 FIFO 的“一次 vsync 至多送显一帧”） ----
// 背景：自由跑 + 依赖 OHNativeWindow 缓冲队列反压时，启动阶段会先突发放行数帧（interval 2~12ms），
// 之后才被反压到 8.3ms；在 120Hz 下这段“预热”肉眼可见。这里用 OH_DisplaySoloist（系统给自绘应用的
// vsync 节拍）限制每个 vsync 至多提交一次 present：
//   * 距上次 present 已经过了一个新 vsync → 立即放行（帧本身比 8.3ms 慢时不额外拖慢）；
//   * 还在同一个 vsync 周期内 → 等到下一个 vsync 再放行（消除突发、对齐显示节拍）。
// 独立线程投递回调，wait 在自己的条件变量上，不占 gMutex；可用 PANVK_WSI_PACE=0 关闭。
struct FramePacer {
  struct Range {
    int32_t min;
    int32_t max;
    int32_t expected;
  };
  using CreateFn = void* (*)(bool);
  using DestroyFn = int32_t (*)(void*);
  using StartFn = int32_t (*)(void*, void (*)(long long, long long, void*), void*);
  using StopFn = int32_t (*)(void*);
  using SetRangeFn = int32_t (*)(void*, Range*);

  std::once_flag once;
  bool enabled = false;
  bool started = false;
  void* lib = nullptr;
  void* handle = nullptr;
  CreateFn create = nullptr;
  DestroyFn destroy = nullptr;
  StartFn start = nullptr;
  StopFn stop = nullptr;
  SetRangeFn setRange = nullptr;

  std::mutex m;
  std::condition_variable cv;
  uint64_t ticks = 0;
  uint64_t lastPresentTick = 0;
  bool hasLast = false;
  uint64_t waits = 0;
  uint64_t waitTimeouts = 0;
  uint64_t waitTotalUs = 0;

  static void OnFrame(long long, long long, void* data) {
    auto* p = static_cast<FramePacer*>(data);
    {
      std::lock_guard<std::mutex> lk(p->m);
      p->ticks++;
    }
    p->cv.notify_all();
  }

  void Init() {
    const char* env = std::getenv("PANVK_WSI_PACE");
    if (env && (std::strcmp(env, "0") == 0 || std::strcmp(env, "off") == 0)) {
      Log("pacer: disabled by PANVK_WSI_PACE=%s", env);
      return;
    }
    lib = dlopen("libnative_display_soloist.so", RTLD_NOW);
    if (!lib) {
      Log("pacer: unavailable (dlopen libnative_display_soloist.so failed: %s)", dlerror());
      return;
    }
    create = reinterpret_cast<CreateFn>(dlsym(lib, "OH_DisplaySoloist_Create"));
    destroy = reinterpret_cast<DestroyFn>(dlsym(lib, "OH_DisplaySoloist_Destroy"));
    start = reinterpret_cast<StartFn>(dlsym(lib, "OH_DisplaySoloist_Start"));
    stop = reinterpret_cast<StopFn>(dlsym(lib, "OH_DisplaySoloist_Stop"));
    setRange = reinterpret_cast<SetRangeFn>(dlsym(lib, "OH_DisplaySoloist_SetExpectedFrameRateRange"));
    if (!create || !destroy || !start || !stop || !setRange) {
      Log("pacer: unavailable (dlsym failed)");
      return;
    }
    handle = create(true);
    if (!handle) {
      Log("pacer: OH_DisplaySoloist_Create failed");
      return;
    }
    // 期望帧率跟随当前显示刷新率（性能模式 120Hz / 普通 60Hz）
    int32_t rate = 60;
    void* dmlib = dlopen("libnative_display_manager.so", RTLD_NOW);
    if (dmlib) {
      using GetRateFn = int32_t (*)(uint32_t*);
      auto getRate = reinterpret_cast<GetRateFn>(dlsym(dmlib, "OH_NativeDisplayManager_GetDefaultDisplayRefreshRate"));
      uint32_t r = 0;
      if (getRate && getRate(&r) == 0 && r >= 30 && r <= 240) rate = static_cast<int32_t>(r);
    }
    Range rng{rate > 60 ? 60 : rate, rate, rate};
    const int32_t sr = setRange(handle, &rng);
    const int32_t st = start(handle, &FramePacer::OnFrame, this);
    if (st != 0) {
      Log("pacer: OH_DisplaySoloist_Start failed ret=%d", st);
      return;
    }
    started = true;
    enabled = true;
    Log("pacer: ready rate=%dHz range=[%d,%d,%d] setRangeRet=%d (one present per vsync)", rate, rng.min, rng.max,
        rng.expected, sr);
  }

  void Ensure() {
    std::call_once(once, [this] { Init(); });
  }

  // present 入口调用：保证距上次 present 至少经过一个新 vsync（首帧不等待）
  void PaceOnePresent() {
    if (!started) return;
    const double t0 = NowMs();
    std::unique_lock<std::mutex> lk(m);
    if (!hasLast) {
      // 首帧也等到下一个 vsync 再送：避免第一帧落在任意相位、第 2 帧出现 4ms 级短间隔（相位对齐 snap）
      const uint64_t startTick = ticks;
      const bool ok = cv.wait_for(lk, std::chrono::milliseconds(50), [this, startTick] { return ticks > startTick; });
      hasLast = true;
      lastPresentTick = ticks;
      if (!ok) {
        waitTimeouts++;
        return;
      }
      waits++;
      waitTotalUs += static_cast<uint64_t>((NowMs() - t0) * 1000.0);
      return;
    }
    if (ticks > lastPresentTick) {
      lastPresentTick = ticks;
      return;
    }
    // 还没到下一个 vsync：等到 tick 前进（或超时保护）
    const bool ok = cv.wait_for(lk, std::chrono::milliseconds(50), [this] { return ticks > lastPresentTick; });
    if (!ok) {
      waitTimeouts++;
      lastPresentTick = ticks;
      return;
    }
    lastPresentTick = ticks;
    waits++;
    waitTotalUs += static_cast<uint64_t>((NowMs() - t0) * 1000.0);
  }

  void PrintStats() {
    if (!started) return;
    std::lock_guard<std::mutex> lk(m);
    Log("pacer stats: waits=%llu avgWait=%.2fms timeouts=%llu ticks=%llu", (unsigned long long)waits,
        waits ? static_cast<double>(waitTotalUs) / 1000.0 / static_cast<double>(waits) : 0.0,
        (unsigned long long)waitTimeouts, (unsigned long long)ticks);
  }

  void Shutdown() {
    if (handle && started && stop) stop(handle);
    started = false;
    if (handle && destroy) destroy(handle);
    handle = nullptr;
  }
};

FramePacer gPacer;

bool EnsurePanvk() {
  if (gPanvkGipa) return true;
  if (!gPanvkLib) {
    gPanvkLib = dlopen("libvulkan_panfrost.so", RTLD_NOW | RTLD_LOCAL);
    if (!gPanvkLib) {
      Log("dlopen(libvulkan_panfrost.so) failed: %s", dlerror());
      return false;
    }
  }
  gPanvkGipa = reinterpret_cast<PFN_vkGetInstanceProcAddr>(dlsym(gPanvkLib, "vk_icdGetInstanceProcAddr"));
  if (!gPanvkGipa) {
    gPanvkGipa = reinterpret_cast<PFN_vkGetInstanceProcAddr>(dlsym(gPanvkLib, "vkGetInstanceProcAddr"));
  }
  if (!gPanvkGipa) {
    Log("dlsym(vk_icdGetInstanceProcAddr/vkGetInstanceProcAddr) failed");
    return false;
  }
  return true;
}

template <typename T>
T PInst(VkInstance instance, const char* name) {
  if (!EnsurePanvk()) return nullptr;
  return reinterpret_cast<T>(gPanvkGipa(instance, name));
}

template <typename T>
T PDev(VkDevice device, const char* name) {
  auto it = gDevices.find(Bits(device));
  if (it == gDevices.end()) return nullptr;
  auto getDevProc = reinterpret_cast<PFN_vkGetDeviceProcAddr>(
      gPanvkGipa(it->second.instance, "vkGetDeviceProcAddr"));
  if (!getDevProc) return nullptr;
  return reinterpret_cast<T>(getDevProc(device, name));
}

bool IsEmulatedInstanceExt(const char* name) {
  return std::strcmp(name, kSurfaceExtName) == 0 || std::strcmp(name, kOhosSurfaceExtName) == 0 ||
         std::strcmp(name, "VK_KHR_get_surface_capabilities2") == 0 ||
         std::strcmp(name, "VK_EXT_swapchain_colorspace") == 0 ||
         std::strcmp(name, "VK_KHR_surface_maintenance1") == 0 ||
         std::strcmp(name, "VK_EXT_surface_maintenance1") == 0 ||
         std::strcmp(name, "VK_KHR_portability_enumeration") == 0;
}

bool IsEmulatedDeviceExt(const char* name) {
  return std::strcmp(name, kSwapchainExtName) == 0 ||
         std::strcmp(name, "VK_KHR_swapchain_mutable_format") == 0 ||
         std::strcmp(name, "VK_KHR_swapchain_maintenance1") == 0 ||
         std::strcmp(name, "VK_EXT_swapchain_maintenance1") == 0 ||
         std::strcmp(name, "VK_KHR_incremental_present") == 0 ||
         std::strcmp(name, "VK_KHR_present_id") == 0 ||
         std::strcmp(name, "VK_KHR_present_id2") == 0 ||
         std::strcmp(name, "VK_KHR_present_wait") == 0 ||
         std::strcmp(name, "VK_KHR_present_wait2") == 0 ||
         std::strcmp(name, "VK_EXT_hdr_metadata") == 0 ||
         std::strcmp(name, "VK_EXT_present_timing") == 0;
}

// ---------------------------------------------------------------------------
// 设备内部资源（用于 acquire 的信号量提交与 present 的 copy 提交）
// ---------------------------------------------------------------------------

bool EnsureDeviceInternal(VkDevice device, DeviceState& state) {
  if (state.ready) return true;
  if (state.instance == VK_NULL_HANDLE) return false;
  if (state.queue == VK_NULL_HANDLE) {
    auto getQueue = PInst<PFN_vkGetDeviceQueue>(state.instance, "vkGetDeviceQueue");
    if (getQueue) {
      getQueue(device, state.queueFamily, 0, &state.queue);
    }
    if (state.queue != VK_NULL_HANDLE) {
      gQueueToDevice[Bits(state.queue)] = Bits(device);
    }
  }
  if (state.queue == VK_NULL_HANDLE) {
    Log("EnsureDeviceInternal: no queue recorded for device %p", reinterpret_cast<void*>(device));
    return false;
  }
  auto createPool = PDev<PFN_vkCreateCommandPool>(device, "vkCreateCommandPool");
  VkCommandPoolCreateInfo pci{};
  pci.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
  pci.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
  pci.queueFamilyIndex = state.queueFamily;
  VkResult r = createPool ? createPool(device, &pci, nullptr, &state.pool) : VK_ERROR_INITIALIZATION_FAILED;
  if (r != VK_SUCCESS) {
    Log("EnsureDeviceInternal: vkCreateCommandPool ret=%d", r);
    return false;
  }
  auto createFence = PDev<PFN_vkCreateFence>(device, "vkCreateFence");
  auto allocCbs = PDev<PFN_vkAllocateCommandBuffers>(device, "vkAllocateCommandBuffers");
  auto beginCb = PDev<PFN_vkBeginCommandBuffer>(device, "vkBeginCommandBuffer");
  auto endCb = PDev<PFN_vkEndCommandBuffer>(device, "vkEndCommandBuffer");
  VkFenceCreateInfo fci{};
  fci.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
  r = createFence ? createFence(device, &fci, nullptr, &state.fence) : VK_ERROR_INITIALIZATION_FAILED;
  if (r != VK_SUCCESS) {
    Log("EnsureDeviceInternal: vkCreateFence ret=%d", r);
    return false;
  }
  if (!allocCbs || !beginCb || !endCb) {
    Log("EnsureDeviceInternal: missing command buffer procs");
    return false;
  }
  auto allocRing = [&](size_t count, std::vector<VkCommandBuffer>& out) -> bool {
    out.assign(count, VK_NULL_HANDLE);
    VkCommandBufferAllocateInfo cbai{};
    cbai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
    cbai.commandPool = state.pool;
    cbai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
    cbai.commandBufferCount = static_cast<uint32_t>(count);
    return allocCbs(device, &cbai, out.data()) == VK_SUCCESS;
  };
  if (!allocRing(8, state.emptyCbs) || !allocRing(16, state.gpuCbs) || !allocRing(8, state.cpuCbs)) {
    Log("EnsureDeviceInternal: allocate ring command buffers failed");
    return false;
  }
  for (VkCommandBuffer cb : state.emptyCbs) {
    VkCommandBufferBeginInfo bi{};
    bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
    bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
    beginCb(cb, &bi);
    endCb(cb);
  }
  // display fence：优先创建支持 SYNC_FD 导出的 exportable fence，用于 FlushBuffer(fenceFd) 异步呈现
  state.getFenceFd = PDev<PFN_vkGetFenceFdKHR>(device, "vkGetFenceFdKHR");
  state.displayFenceExportable = false;
  state.displayFences.assign(16, VK_NULL_HANDLE);
  if (state.getFenceFd) {
    VkExportFenceCreateInfo efc{};
    efc.sType = VK_STRUCTURE_TYPE_EXPORT_FENCE_CREATE_INFO;
    efc.handleTypes = VK_EXTERNAL_FENCE_HANDLE_TYPE_SYNC_FD_BIT;
    VkFenceCreateInfo efci{};
    efci.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
    efci.pNext = &efc;
    bool ok = true;
    for (size_t i = 0; i < state.displayFences.size(); ++i) {
      if (createFence(device, &efci, nullptr, &state.displayFences[i]) != VK_SUCCESS) {
        ok = false;
        break;
      }
    }
    if (ok) {
      state.displayFenceExportable = true;
    } else {
      for (VkFence& f : state.displayFences) {
        if (f) {
          auto destroyFence = PDev<PFN_vkDestroyFence>(device, "vkDestroyFence");
          if (destroyFence) destroyFence(device, f, nullptr);
          f = VK_NULL_HANDLE;
        }
      }
    }
  }
  if (!state.displayFenceExportable) {
    for (size_t i = 0; i < state.displayFences.size(); ++i) {
      if (createFence(device, &fci, nullptr, &state.displayFences[i]) != VK_SUCCESS) {
        Log("EnsureDeviceInternal: create display fence failed");
        return false;
      }
    }
  }
  state.cpuFences.assign(8, VK_NULL_HANDLE);
  state.cpuFenceUsed.assign(8, 0);
  for (size_t i = 0; i < state.cpuFences.size(); ++i) {
    if (createFence(device, &fci, nullptr, &state.cpuFences[i]) != VK_SUCCESS) {
      Log("EnsureDeviceInternal: create cpu fence failed");
      return false;
    }
  }
  Log("device internal ready: emptyCbs=%zu gpuCbs=%zu cpuCbs=%zu fenceExport=%s", state.emptyCbs.size(),
      state.gpuCbs.size(), state.cpuCbs.size(), state.displayFenceExportable ? "SYNC_FD" : "none(wait)");
  state.ready = true;
  return true;
}

uint32_t PickMemoryType(const VkPhysicalDeviceMemoryProperties& mp, uint32_t bits, VkMemoryPropertyFlags want) {
  for (uint32_t i = 0; i < mp.memoryTypeCount; ++i) {
    if (!(bits & (1u << i))) continue;
    if ((mp.memoryTypes[i].propertyFlags & want) == want) return i;
  }
  for (uint32_t i = 0; i < mp.memoryTypeCount; ++i) {
    if (bits & (1u << i)) return i;
  }
  return 0xFFFFFFFFu;
}

VkPhysicalDeviceMemoryProperties MemoryProperties(VkInstance instance, VkPhysicalDevice phys) {
  VkPhysicalDeviceMemoryProperties mp{};
  auto fn = PInst<PFN_vkGetPhysicalDeviceMemoryProperties>(instance, "vkGetPhysicalDeviceMemoryProperties");
  if (fn) fn(phys, &mp);
  return mp;
}

void QuerySurfaceSize(OhosSurface* surface) {
  int32_t gh = 0, gw = 0;
  const int32_t rc = OH_NativeWindow_NativeWindowHandleOpt(surface->window, GET_BUFFER_GEOMETRY, &gh, &gw);
  // 文档：GET_BUFFER_GEOMETRY 的可变参数顺序是 [out] height, [out] width
  if (rc == 0 && gh > 0 && gw > 0) {
    surface->height = static_cast<uint32_t>(gh);
    surface->width = static_cast<uint32_t>(gw);
  } else if (surface->width == 0 || surface->height == 0) {
    surface->width = 320;
    surface->height = 240;
    Log("GET_BUFFER_GEOMETRY failed rc=%d, fallback %ux%u", rc, surface->width, surface->height);
  }
  if (surface->queryCount++ < 4) {
    Log("surface %p geometry raw=(h=%d,w=%d) -> %ux%u", reinterpret_cast<void*>(surface->window), gh, gw,
        surface->width, surface->height);
  }
}

// ---------------------------------------------------------------------------
// OHNativeWindow 写帧
// ---------------------------------------------------------------------------

bool IsBgraFormat(VkFormat format) {
  return format == VK_FORMAT_B8G8R8A8_UNORM || format == VK_FORMAT_B8G8R8A8_SRGB;
}

void CopyPixelsToAddress(const uint8_t* src, VkFormat format, uint32_t width, uint32_t height, void* dst, int32_t cfgWidth,
                         int32_t cfgHeight, int32_t stride, int32_t cfgFormat) {
  const uint32_t dstW = static_cast<uint32_t>(cfgWidth > 0 ? cfgWidth : static_cast<int32_t>(width));
  const uint32_t dstH = static_cast<uint32_t>(cfgHeight > 0 ? cfgHeight : static_cast<int32_t>(height));
  const uint32_t copyW = width < dstW ? width : dstW;
  const uint32_t copyH = height < dstH ? height : dstH;
  const uint32_t dstStride = static_cast<uint32_t>(stride > 0 ? stride : static_cast<int32_t>(copyW * 4));
  const bool srcBgra = IsBgraFormat(format);
  const bool dstBgra = (cfgFormat == NATIVEBUFFER_PIXEL_FMT_BGRA_8888 || cfgFormat == NATIVEBUFFER_PIXEL_FMT_BGRX_8888);
  const bool dstX = (cfgFormat == NATIVEBUFFER_PIXEL_FMT_RGBX_8888 || cfgFormat == NATIVEBUFFER_PIXEL_FMT_BGRX_8888);
  if (srcBgra == dstBgra) {
    for (uint32_t y = 0; y < copyH; ++y) {
      std::memcpy(static_cast<uint8_t*>(dst) + static_cast<size_t>(y) * dstStride,
                  src + static_cast<size_t>(y) * width * 4, static_cast<size_t>(copyW) * 4);
    }
    return;
  }
  for (uint32_t y = 0; y < copyH; ++y) {
    uint8_t* d = static_cast<uint8_t*>(dst) + static_cast<size_t>(y) * dstStride;
    const uint8_t* s = src + static_cast<size_t>(y) * width * 4;
    for (uint32_t x = 0; x < copyW; ++x) {
      const uint8_t c0 = s[x * 4 + 0], c1 = s[x * 4 + 1], c2 = s[x * 4 + 2], c3 = s[x * 4 + 3];
      const uint8_t r = srcBgra ? c2 : c0;
      const uint8_t g = c1;
      const uint8_t b = srcBgra ? c0 : c2;
      const uint8_t a = dstX ? 255 : c3;
      if (dstBgra) {
        d[x * 4 + 0] = b;
        d[x * 4 + 1] = g;
        d[x * 4 + 2] = r;
        d[x * 4 + 3] = a;
      } else {
        d[x * 4 + 0] = r;
        d[x * 4 + 1] = g;
        d[x * 4 + 2] = b;
        d[x * 4 + 3] = a;
      }
    }
  }
}

VkFormat OhosFormatToVk(int32_t fmt) {
  switch (fmt) {
    case NATIVEBUFFER_PIXEL_FMT_RGBA_8888:
    case NATIVEBUFFER_PIXEL_FMT_RGBX_8888:
      return VK_FORMAT_R8G8B8A8_UNORM;
    case NATIVEBUFFER_PIXEL_FMT_BGRA_8888:
    case NATIVEBUFFER_PIXEL_FMT_BGRX_8888:
      return VK_FORMAT_B8G8R8A8_UNORM;
    default:
      return VK_FORMAT_UNDEFINED;
  }
}

// requestFenceFd：RequestBuffer 返回的 acquire fence（由调用方关闭）；
// flushFenceFd：随 FlushBuffer 交给系统的 GPU 完成 fence（系统负责关闭，-1 表示已由 CPU 等待完成）。
bool FlushWindowBuffer(OhosSurface* surface, OHNativeWindowBuffer* nbuf, int requestFenceFd, int flushFenceFd,
                       int32_t width, int32_t height, int32_t cfgWidth, int32_t cfgHeight, uint64_t frameIndex) {
  const uint32_t rw = (cfgWidth > 0 && static_cast<uint32_t>(cfgWidth) < static_cast<uint32_t>(width))
                          ? static_cast<uint32_t>(cfgWidth)
                          : static_cast<uint32_t>(width);
  const uint32_t rh = (cfgHeight > 0 && static_cast<uint32_t>(cfgHeight) < static_cast<uint32_t>(height))
                          ? static_cast<uint32_t>(cfgHeight)
                          : static_cast<uint32_t>(height);
  Region region{};
  Region::Rect rect{0, 0, rw, rh};
  region.rects = &rect;
  region.rectNumber = 1;
  const int32_t flr = OH_NativeWindow_NativeWindowFlushBuffer(surface->window, nbuf, flushFenceFd, region);
  if (frameIndex < 3 || flr != 0) {
    Log("frame%llu flush ret=%d (fenceFd=%d)", (unsigned long long)frameIndex, flr, flushFenceFd);
  }
  if (requestFenceFd >= 0) close(requestFenceFd);
  return flr == 0;
}

// CPU 读回路径：把已读回的像素经 OHNativeBuffer_Map 写进已 RequestBuffer 的窗口缓冲并 Flush。
bool BlitPixelsToWindowBuffer(OhosSurface* surface, OHNativeWindowBuffer* nbuf, int fenceFd, const uint8_t* pixels,
                              VkFormat format, uint32_t width, uint32_t height, uint64_t frameIndex) {
  OH_NativeBuffer* hb = nullptr;
  const int32_t br = OH_NativeBuffer_FromNativeWindowBuffer(nbuf, &hb);
  if (br != 0 || !hb) {
    Log("FromNativeWindowBuffer ret=%d", br);
    OH_NativeWindow_NativeWindowAbortBuffer(surface->window, nbuf);
    if (fenceFd >= 0) close(fenceFd);
    return false;
  }
  OH_NativeBuffer_Config cfg{};
  OH_NativeBuffer_GetConfig(hb, &cfg);
  void* addr = nullptr;
  const int32_t mr = OH_NativeBuffer_Map(hb, &addr);
  if (frameIndex < 3) {
    Log("frame%llu window buffer(existing): %dx%d fmt=%d usage=0x%llx stride=%d mapRet=%d", (unsigned long long)frameIndex,
        cfg.width, cfg.height, cfg.format, (unsigned long long)cfg.usage, cfg.stride, mr);
  }
  if (mr == 0 && addr) {
    CopyPixelsToAddress(pixels, format, width, height, addr, cfg.width, cfg.height, cfg.stride, cfg.format);
    OH_NativeBuffer_Unmap(hb);
  }
  return FlushWindowBuffer(surface, nbuf, fenceFd, -1, static_cast<int32_t>(width), static_cast<int32_t>(height),
                           cfg.width, cfg.height, frameIndex);
}

bool BlitToWindow(OhosSurface* surface, const uint8_t* pixels, VkFormat format, uint32_t width, uint32_t height,
                  uint64_t frameIndex) {
  OHNativeWindowBuffer* nbuf = nullptr;
  int fenceFd = -1;
  const int32_t rr = OH_NativeWindow_NativeWindowRequestBuffer(surface->window, &nbuf, &fenceFd);
  if (rr != 0 || !nbuf) {
    Log("RequestBuffer ret=%d nbuf=%p", rr, static_cast<void*>(nbuf));
    if (fenceFd >= 0) close(fenceFd);
    return false;
  }
  return BlitPixelsToWindowBuffer(surface, nbuf, fenceFd, pixels, format, width, height, frameIndex);
}

// ---- 零拷贝路径：把窗口缓冲的 dma-buf fd 导入成线性 VkImage ----

void DestroyWindowImage(VkDevice device, WindowImage& wi) {
  auto destroyImage = PDev<PFN_vkDestroyImage>(device, "vkDestroyImage");
  auto freeMem = PDev<PFN_vkFreeMemory>(device, "vkFreeMemory");
  if (wi.image && destroyImage) destroyImage(device, wi.image, nullptr);
  if (wi.memory && freeMem) freeMem(device, wi.memory, nullptr);
  if (wi.fd >= 0) close(wi.fd);
  wi = WindowImage{};
}

WindowImage* GetOrCreateWindowImage(OhosSwapchain* chain, VkDevice device, DeviceState& ds, OHNativeWindowBuffer* nbuf) {
  BufferHandle* bh = OH_NativeWindow_GetBufferHandleFromNative(nbuf);
  if (!bh || bh->fd < 0) {
    if (!chain->cpuFallbackLogged) {
      chain->cpuFallbackLogged = true;
      Log("zero-copy unavailable: buffer handle=%p fd=%d (fallback CPU readback)", static_cast<void*>(bh),
          bh ? bh->fd : -1);
    }
    return nullptr;
  }
  const VkFormat vfmt = OhosFormatToVk(bh->format);
  if (vfmt == VK_FORMAT_UNDEFINED) {
    if (!chain->cpuFallbackLogged) {
      chain->cpuFallbackLogged = true;
      Log("zero-copy unavailable: unsupported window format=%d (fallback CPU readback)", bh->format);
    }
    return nullptr;
  }
  const uint32_t w = static_cast<uint32_t>(bh->width);
  const uint32_t h = static_cast<uint32_t>(bh->height);
  const uint32_t stride = static_cast<uint32_t>(bh->stride);
  if (w == 0 || h == 0 || stride == 0) return nullptr;

  auto it = chain->windowImages.find(bh->fd);
  if (it != chain->windowImages.end()) {
    WindowImage& existing = it->second;
    if (existing.width == w && existing.height == h && existing.stride == stride && existing.format == vfmt) {
      existing.lastUsed = ++chain->windowImageUse;
      return &existing;
    }
    DestroyWindowImage(device, existing);
    chain->windowImages.erase(it);
  }

  auto createImage = PDev<PFN_vkCreateImage>(device, "vkCreateImage");
  auto destroyImage = PDev<PFN_vkDestroyImage>(device, "vkDestroyImage");
  auto getImageReq = PDev<PFN_vkGetImageMemoryRequirements>(device, "vkGetImageMemoryRequirements");
  auto allocMem = PDev<PFN_vkAllocateMemory>(device, "vkAllocateMemory");
  auto bindImage = PDev<PFN_vkBindImageMemory>(device, "vkBindImageMemory");
  if (!createImage || !destroyImage || !getImageReq || !allocMem || !bindImage) return nullptr;

  VkSubresourceLayout plane{};
  plane.offset = 0;
  plane.size = 0;
  plane.rowPitch = stride;
  plane.arrayPitch = 0;
  plane.depthPitch = 0;
  VkImageDrmFormatModifierExplicitCreateInfoEXT modInfo{};
  modInfo.sType = VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT;
  modInfo.drmFormatModifier = 0;  // DRM_FORMAT_MOD_LINEAR
  modInfo.drmFormatModifierPlaneCount = 1;
  modInfo.pPlaneLayouts = &plane;
  VkExternalMemoryImageCreateInfo extInfo{};
  extInfo.sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO;
  extInfo.pNext = &modInfo;
  extInfo.handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;

  VkImageCreateInfo ici{};
  ici.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
  ici.pNext = &extInfo;
  ici.imageType = VK_IMAGE_TYPE_2D;
  ici.format = vfmt;
  ici.extent = {w, h, 1};
  ici.mipLevels = 1;
  ici.arrayLayers = 1;
  ici.samples = VK_SAMPLE_COUNT_1_BIT;
  ici.tiling = VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT;
  ici.usage = VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
  ici.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
  ici.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
  VkImage img = VK_NULL_HANDLE;
  VkResult r = createImage(device, &ici, nullptr, &img);
  if (r != VK_SUCCESS) {
    if (!chain->cpuFallbackLogged) {
      chain->cpuFallbackLogged = true;
      Log("zero-copy import image failed ret=%d (%ux%u stride=%u vkFmt=%d) (fallback CPU readback)", r, w, h, stride,
          static_cast<int>(vfmt));
    }
    return nullptr;
  }
  VkMemoryRequirements req{};
  getImageReq(device, img, &req);
  const VkPhysicalDeviceMemoryProperties mp = MemoryProperties(ds.instance, ds.phys);
  uint32_t bits = req.memoryTypeBits;
  auto getFdProps = PDev<PFN_vkGetMemoryFdPropertiesKHR>(device, "vkGetMemoryFdPropertiesKHR");
  if (getFdProps) {
    VkMemoryFdPropertiesKHR fdp{};
    fdp.sType = VK_STRUCTURE_TYPE_MEMORY_FD_PROPERTIES_KHR;
    const int probeFd = dup(bh->fd);
    const VkResult fr = getFdProps(device, VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT, probeFd, &fdp);
    close(probeFd);
    if (fr == VK_SUCCESS) bits &= fdp.memoryTypeBits;
  }
  const uint32_t mt = PickMemoryType(mp, bits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
  if (mt == 0xFFFFFFFFu) {
    destroyImage(device, img, nullptr);
    if (!chain->cpuFallbackLogged) {
      chain->cpuFallbackLogged = true;
      Log("zero-copy import: no compatible memory type (req bits=0x%x) (fallback CPU readback)", req.memoryTypeBits);
    }
    return nullptr;
  }
  const int importedFd = dup(bh->fd);
  VkMemoryDedicatedAllocateInfo ded{};
  ded.sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO;
  ded.image = img;
  VkImportMemoryFdInfoKHR import{};
  import.sType = VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR;
  import.pNext = &ded;
  import.handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;
  import.fd = importedFd;
  VkMemoryAllocateInfo mai{};
  mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
  mai.pNext = &import;
  mai.allocationSize = req.size;
  mai.memoryTypeIndex = mt;
  VkDeviceMemory mem = VK_NULL_HANDLE;
  r = allocMem(device, &mai, nullptr, &mem);
  if (r != VK_SUCCESS) {
    close(importedFd);
    destroyImage(device, img, nullptr);
    if (!chain->cpuFallbackLogged) {
      chain->cpuFallbackLogged = true;
      Log("zero-copy import memory fd failed ret=%d fd=%d size=%llu mt=%u (fallback CPU readback)", r, bh->fd,
          (unsigned long long)req.size, mt);
    }
    return nullptr;
  }
  r = bindImage(device, img, mem, 0);
  if (r != VK_SUCCESS) {
    Log("zero-copy bindImage failed ret=%d", r);
    close(importedFd);
    destroyImage(device, img, nullptr);
    auto freeMem = PDev<PFN_vkFreeMemory>(device, "vkFreeMemory");
    if (freeMem) freeMem(device, mem, nullptr);
    return nullptr;
  }
  WindowImage wi{};
  wi.image = img;
  wi.memory = mem;
  wi.fd = importedFd;
  wi.width = w;
  wi.height = h;
  wi.stride = stride;
  wi.format = vfmt;
  wi.ohosFormat = bh->format;
  wi.lastUsed = ++chain->windowImageUse;
  auto inserted = chain->windowImages.emplace(bh->fd, wi);
  if (!chain->gpuPresentLogged) {
    chain->gpuPresentLogged = true;
    Log("zero-copy import ok: fd=%d %ux%u stride=%u ohosFmt=%d vkFmt=%d handleSize=%d reqSize=%llu memType=%u", bh->fd, w,
        h, stride, bh->format, static_cast<int>(vfmt), bh->size, (unsigned long long)req.size, mt);
  }
  return &inserted.first->second;
}

// ---------------------------------------------------------------------------
// WSI 入口实现
// ---------------------------------------------------------------------------

VkResult ShimEnumerateInstanceExtensionProperties(const char* layerName, uint32_t* count, VkExtensionProperties* props) {
  if (layerName) {
    auto fn = PInst<PFN_vkEnumerateInstanceExtensionProperties>(nullptr, "vkEnumerateInstanceExtensionProperties");
    return fn ? fn(layerName, count, props) : VK_ERROR_LAYER_NOT_PRESENT;
  }
  auto fn = PInst<PFN_vkEnumerateInstanceExtensionProperties>(nullptr, "vkEnumerateInstanceExtensionProperties");
  if (!fn) return VK_ERROR_INITIALIZATION_FAILED;
  uint32_t baseCount = 0;
  VkResult r = fn(nullptr, &baseCount, nullptr);
  if (r != VK_SUCCESS && r != VK_INCOMPLETE) return r;
  std::vector<VkExtensionProperties> all(baseCount);
  if (baseCount) {
    r = fn(nullptr, &baseCount, all.data());
    if (r != VK_SUCCESS && r != VK_INCOMPLETE) return r;
    all.resize(baseCount);
  }
  auto append = [&](const char* name, uint32_t version) {
    for (const auto& e : all) {
      if (std::strcmp(e.extensionName, name) == 0) return;
    }
    VkExtensionProperties p{};
    std::strncpy(p.extensionName, name, VK_MAX_EXTENSION_NAME_SIZE - 1);
    p.specVersion = version;
    all.push_back(p);
  };
  append(kSurfaceExtName, 25);
  append(kOhosSurfaceExtName, 1);
  append("VK_KHR_get_surface_capabilities2", 2);
  append("VK_EXT_swapchain_colorspace", 4);
  if (!count) return VK_ERROR_INITIALIZATION_FAILED;
  if (!props) {
    *count = static_cast<uint32_t>(all.size());
    return VK_SUCCESS;
  }
  const uint32_t n = *count < all.size() ? *count : static_cast<uint32_t>(all.size());
  for (uint32_t i = 0; i < n; ++i) props[i] = all[i];
  return n < all.size() ? VK_INCOMPLETE : VK_SUCCESS;
}

VkResult ShimCreateInstance(const VkInstanceCreateInfo* info, const VkAllocationCallbacks* alloc, VkInstance* instance) {
  if (!info || !instance) return VK_ERROR_INITIALIZATION_FAILED;
  std::lock_guard<std::recursive_mutex> lock(gMutex);
  if (!EnsurePanvk()) return VK_ERROR_INITIALIZATION_FAILED;
  std::vector<const char*> exts;
  exts.reserve(info->enabledExtensionCount);
  for (uint32_t i = 0; i < info->enabledExtensionCount; ++i) {
    const char* name = info->ppEnabledExtensionNames ? info->ppEnabledExtensionNames[i] : nullptr;
    if (!name) continue;
    if (IsEmulatedInstanceExt(name)) continue;
    exts.push_back(name);
  }
  VkInstanceCreateInfo copy = *info;
  copy.enabledExtensionCount = static_cast<uint32_t>(exts.size());
  copy.ppEnabledExtensionNames = exts.empty() ? nullptr : exts.data();
  auto fn = PInst<PFN_vkCreateInstance>(nullptr, "vkCreateInstance");
  if (!fn) return VK_ERROR_INITIALIZATION_FAILED;
  const VkResult r = fn(&copy, alloc, instance);
  Log("vkCreateInstance ret=%d (filtered %u emulated ext, kept %u)", r, info->enabledExtensionCount,
      copy.enabledExtensionCount);
  if (r == VK_SUCCESS) gLastInstance = *instance;
  return r;
}

VkResult ShimEnumeratePhysicalDevices(VkInstance instance, uint32_t* count, VkPhysicalDevice* devices) {
  auto fn = PInst<PFN_vkEnumeratePhysicalDevices>(instance, "vkEnumeratePhysicalDevices");
  if (!fn) return VK_ERROR_INITIALIZATION_FAILED;
  const VkResult r = fn(instance, count, devices);
  if (devices && count) {
    for (uint32_t i = 0; i < *count; ++i) gPhysToInstance[Bits(devices[i])] = instance;
  }
  return r;
}

VkResult ShimEnumerateDeviceExtensionProperties(VkPhysicalDevice phys, const char* layerName, uint32_t* count,
                                                VkExtensionProperties* props) {
  VkInstance instance = gPhysToInstance.count(Bits(phys)) ? gPhysToInstance[Bits(phys)] : gLastInstance;
  auto fn = PInst<PFN_vkEnumerateDeviceExtensionProperties>(instance, "vkEnumerateDeviceExtensionProperties");
  if (!fn) return VK_ERROR_INITIALIZATION_FAILED;
  uint32_t baseCount = 0;
  VkResult r = fn(phys, layerName, &baseCount, nullptr);
  if (r != VK_SUCCESS && r != VK_INCOMPLETE) return r;
  std::vector<VkExtensionProperties> all(baseCount);
  if (baseCount) {
    r = fn(phys, layerName, &baseCount, all.data());
    if (r != VK_SUCCESS && r != VK_INCOMPLETE) return r;
    all.resize(baseCount);
  }
  if (!layerName) {
    bool has = false;
    for (const auto& e : all) {
      if (std::strcmp(e.extensionName, kSwapchainExtName) == 0) has = true;
    }
    if (!has) {
      VkExtensionProperties p{};
      std::strncpy(p.extensionName, kSwapchainExtName, VK_MAX_EXTENSION_NAME_SIZE - 1);
      p.specVersion = 70;
      all.push_back(p);
    }
  }
  if (!count) return VK_ERROR_INITIALIZATION_FAILED;
  if (!props) {
    *count = static_cast<uint32_t>(all.size());
    return VK_SUCCESS;
  }
  const uint32_t n = *count < all.size() ? *count : static_cast<uint32_t>(all.size());
  for (uint32_t i = 0; i < n; ++i) props[i] = all[i];
  return n < all.size() ? VK_INCOMPLETE : VK_SUCCESS;
}

bool PanvkHasDeviceExtension(VkInstance instance, VkPhysicalDevice phys, const char* wanted) {
  auto fn = PInst<PFN_vkEnumerateDeviceExtensionProperties>(instance, "vkEnumerateDeviceExtensionProperties");
  if (!fn) return false;
  uint32_t count = 0;
  if (fn(phys, nullptr, &count, nullptr) != VK_SUCCESS) return false;
  std::vector<VkExtensionProperties> props(count);
  if (count && fn(phys, nullptr, &count, props.data()) != VK_SUCCESS) return false;
  for (const auto& e : props) {
    if (std::strcmp(e.extensionName, wanted) == 0) return true;
  }
  return false;
}

VkResult ShimCreateDevice(VkPhysicalDevice phys, const VkDeviceCreateInfo* info, const VkAllocationCallbacks* alloc,
                          VkDevice* device) {
  if (!info || !device) return VK_ERROR_INITIALIZATION_FAILED;
  std::lock_guard<std::recursive_mutex> lock(gMutex);
  const VkInstance instance = gPhysToInstance.count(Bits(phys)) ? gPhysToInstance[Bits(phys)] : gLastInstance;
  if (instance == VK_NULL_HANDLE) return VK_ERROR_INITIALIZATION_FAILED;
  std::vector<const char*> exts;
  exts.reserve(info->enabledExtensionCount);
  for (uint32_t i = 0; i < info->enabledExtensionCount; ++i) {
    const char* name = info->ppEnabledExtensionNames ? info->ppEnabledExtensionNames[i] : nullptr;
    if (!name) continue;
    if (IsEmulatedDeviceExt(name)) continue;
    exts.push_back(name);
  }
  // 应用一般不启用 VK_KHR_external_fence_fd；shim 需要它来把 GPU fence 导出成 sync_file fd
  // 交给 OHNativeWindow FlushBuffer 异步等待。设备支持时自动追加到启用列表。
  bool hasFenceFd = false;
  for (const char* e : exts) {
    if (std::strcmp(e, "VK_KHR_external_fence_fd") == 0) hasFenceFd = true;
  }
  if (!hasFenceFd && PanvkHasDeviceExtension(instance, phys, "VK_KHR_external_fence_fd")) {
    exts.push_back("VK_KHR_external_fence_fd");
  }
  VkDeviceCreateInfo copy = *info;
  copy.enabledExtensionCount = static_cast<uint32_t>(exts.size());
  copy.ppEnabledExtensionNames = exts.empty() ? nullptr : exts.data();
  auto fn = PInst<PFN_vkCreateDevice>(instance, "vkCreateDevice");
  if (!fn) return VK_ERROR_INITIALIZATION_FAILED;
  const VkResult r = fn(phys, &copy, alloc, device);
  Log("vkCreateDevice ret=%d (filtered %u -> %u ext)", r, info->enabledExtensionCount, copy.enabledExtensionCount);
  if (r == VK_SUCCESS) {
    DeviceState state{};
    state.instance = instance;
    state.phys = phys;
    gDevices[Bits(*device)] = state;
  }
  return r;
}

VkResult ShimCreateSurfaceOHOS(VkInstance instance, const OhosSurfaceCreateInfo* info, const VkAllocationCallbacks*,
                               VkSurfaceKHR* surface) {
  std::lock_guard<std::recursive_mutex> lock(gMutex);
  (void)instance;
  if (!info || !info->window || !surface) return VK_ERROR_INITIALIZATION_FAILED;
  auto* s = new OhosSurface();
  s->window = info->window;
  QuerySurfaceSize(s);
  *surface = Handle<VkSurfaceKHR>(reinterpret_cast<uintptr_t>(s));
  gSurfaces[Bits(*surface)] = s;
  Log("vkCreateSurfaceOHOS window=%p -> surface=%p %ux%u", static_cast<void*>(info->window),
      static_cast<void*>(s), s->width, s->height);
  return VK_SUCCESS;
}

void ShimDestroySurfaceKHR(VkInstance, VkSurfaceKHR surface, const VkAllocationCallbacks*) {
  std::lock_guard<std::recursive_mutex> lock(gMutex);
  auto it = gSurfaces.find(Bits(surface));
  if (it == gSurfaces.end()) return;
  delete it->second;
  gSurfaces.erase(it);
}

VkResult ShimGetPhysicalDeviceSurfaceSupportKHR(VkPhysicalDevice, uint32_t, VkSurfaceKHR surface, VkBool32* supported) {
  std::lock_guard<std::recursive_mutex> lock(gMutex);
  if (supported) *supported = gSurfaces.count(Bits(surface)) ? VK_TRUE : VK_FALSE;
  return VK_SUCCESS;
}

VkResult ShimGetPhysicalDeviceSurfaceCapabilitiesKHR(VkPhysicalDevice, VkSurfaceKHR surface,
                                                     VkSurfaceCapabilitiesKHR* caps) {
  std::lock_guard<std::recursive_mutex> lock(gMutex);
  if (!caps) return VK_ERROR_INITIALIZATION_FAILED;
  auto it = gSurfaces.find(Bits(surface));
  if (it == gSurfaces.end()) return VK_ERROR_SURFACE_LOST_KHR;
  QuerySurfaceSize(it->second);
  *caps = VkSurfaceCapabilitiesKHR{};
  caps->minImageCount = 2;
  caps->maxImageCount = 0;
  caps->currentExtent = {it->second->width, it->second->height};
  caps->minImageExtent = {1, 1};
  caps->maxImageExtent = {4096, 4096};
  caps->maxImageArrayLayers = 1;
  caps->supportedTransforms = VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR;
  caps->currentTransform = VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR;
  caps->supportedCompositeAlpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR | VK_COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR |
                                  VK_COMPOSITE_ALPHA_POST_MULTIPLIED_BIT_KHR | VK_COMPOSITE_ALPHA_INHERIT_BIT_KHR;
  caps->supportedUsageFlags = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT |
                              VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
  return VK_SUCCESS;
}

VkResult ShimGetPhysicalDeviceSurfaceCapabilities2KHR(VkPhysicalDevice phys, const VkPhysicalDeviceSurfaceInfo2KHR* info,
                                                      VkSurfaceCapabilities2KHR* caps2) {
  if (!info || !caps2) return VK_ERROR_INITIALIZATION_FAILED;
  return ShimGetPhysicalDeviceSurfaceCapabilitiesKHR(phys, info->surface, &caps2->surfaceCapabilities);
}

const VkFormat kSurfaceFormats[] = {VK_FORMAT_R8G8B8A8_UNORM, VK_FORMAT_B8G8R8A8_UNORM,
                                    VK_FORMAT_R8G8B8A8_SRGB, VK_FORMAT_B8G8R8A8_SRGB};

VkResult ShimGetPhysicalDeviceSurfaceFormatsKHR(VkPhysicalDevice, VkSurfaceKHR surface, uint32_t* count,
                                                VkSurfaceFormatKHR* formats) {
  std::lock_guard<std::recursive_mutex> lock(gMutex);
  if (!count) return VK_ERROR_INITIALIZATION_FAILED;
  if (!gSurfaces.count(Bits(surface))) return VK_ERROR_SURFACE_LOST_KHR;
  const uint32_t total = static_cast<uint32_t>(sizeof(kSurfaceFormats) / sizeof(kSurfaceFormats[0]));
  if (!formats) {
    *count = total;
    return VK_SUCCESS;
  }
  const uint32_t n = *count < total ? *count : total;
  for (uint32_t i = 0; i < n; ++i) {
    formats[i].format = kSurfaceFormats[i];
    formats[i].colorSpace = VK_COLOR_SPACE_SRGB_NONLINEAR_KHR;
  }
  return n < total ? VK_INCOMPLETE : VK_SUCCESS;
}

VkResult ShimGetPhysicalDeviceSurfaceFormats2KHR(VkPhysicalDevice phys, const VkPhysicalDeviceSurfaceInfo2KHR* info,
                                                 uint32_t* count, VkSurfaceFormat2KHR* formats) {
  if (!info || !count) return VK_ERROR_INITIALIZATION_FAILED;
  if (!formats) {
    VkSurfaceFormatKHR dummy[8]{};
    uint32_t c = 8;
    const VkResult r = ShimGetPhysicalDeviceSurfaceFormatsKHR(phys, info->surface, &c, dummy);
    *count = c;
    return r;
  }
  const uint32_t total = static_cast<uint32_t>(sizeof(kSurfaceFormats) / sizeof(kSurfaceFormats[0]));
  const uint32_t n = *count < total ? *count : total;
  for (uint32_t i = 0; i < n; ++i) {
    formats[i] = VkSurfaceFormat2KHR{};
    formats[i].sType = VK_STRUCTURE_TYPE_SURFACE_FORMAT_2_KHR;
    formats[i].surfaceFormat.format = kSurfaceFormats[i];
    formats[i].surfaceFormat.colorSpace = VK_COLOR_SPACE_SRGB_NONLINEAR_KHR;
  }
  if (*count < total) return VK_INCOMPLETE;
  *count = n;
  return VK_SUCCESS;
}

VkResult ShimGetPhysicalDeviceSurfacePresentModesKHR(VkPhysicalDevice, VkSurfaceKHR surface, uint32_t* count,
                                                     VkPresentModeKHR* modes) {
  std::lock_guard<std::recursive_mutex> lock(gMutex);
  if (!count) return VK_ERROR_INITIALIZATION_FAILED;
  if (!gSurfaces.count(Bits(surface))) return VK_ERROR_SURFACE_LOST_KHR;
  const VkPresentModeKHR list[] = {VK_PRESENT_MODE_FIFO_KHR, VK_PRESENT_MODE_MAILBOX_KHR};
  const uint32_t total = 2;
  if (!modes) {
    *count = total;
    return VK_SUCCESS;
  }
  const uint32_t n = *count < total ? *count : total;
  for (uint32_t i = 0; i < n; ++i) modes[i] = list[i];
  return n < total ? VK_INCOMPLETE : VK_SUCCESS;
}

VkResult ShimGetPhysicalDevicePresentRectanglesKHR(VkPhysicalDevice, VkSurfaceKHR surface, uint32_t* count,
                                                   VkRect2D* rects) {
  std::lock_guard<std::recursive_mutex> lock(gMutex);
  if (!count) return VK_ERROR_INITIALIZATION_FAILED;
  auto it = gSurfaces.find(Bits(surface));
  if (it == gSurfaces.end()) return VK_ERROR_SURFACE_LOST_KHR;
  if (!rects) {
    *count = 1;
    return VK_SUCCESS;
  }
  if (*count == 0) return VK_INCOMPLETE;
  rects[0].offset = {0, 0};
  rects[0].extent = {it->second->width, it->second->height};
  *count = 1;
  return VK_SUCCESS;
}

VkResult ShimGetDeviceGroupSurfacePresentModesKHR(VkDevice, VkSurfaceKHR, VkDeviceGroupPresentModeFlagsKHR* flags) {
  if (flags) *flags = 0;
  return VK_SUCCESS;
}

VkResult ShimCreateSwapchainKHR(VkDevice device, const VkSwapchainCreateInfoKHR* info, const VkAllocationCallbacks*,
                                VkSwapchainKHR* out) {
  std::lock_guard<std::recursive_mutex> lock(gMutex);
  if (!info || !out) return VK_ERROR_INITIALIZATION_FAILED;
  auto sit = gSurfaces.find(Bits(info->surface));
  if (sit == gSurfaces.end()) return VK_ERROR_SURFACE_LOST_KHR;
  OhosSurface* surface = sit->second;
  auto dit = gDevices.find(Bits(device));
  if (dit == gDevices.end()) return VK_ERROR_INITIALIZATION_FAILED;
  DeviceState& ds = dit->second;
  if (!EnsureDeviceInternal(device, ds)) return VK_ERROR_INITIALIZATION_FAILED;
  // 尽早启动节拍器（在首次 present 之前），让回调线程与系统 vsync 先对齐，避免启动阶段节拍漂移
  gPacer.Ensure();

  bool formatOk = false;
  for (VkFormat f : kSurfaceFormats) {
    if (f == info->imageFormat) formatOk = true;
  }
  if (!formatOk) {
    Log("vkCreateSwapchainKHR unsupported format=%d", static_cast<int>(info->imageFormat));
    return VK_ERROR_FORMAT_NOT_SUPPORTED;
  }

  uint32_t width = info->imageExtent.width;
  uint32_t height = info->imageExtent.height;
  if (width == 0 || height == 0) {
    QuerySurfaceSize(surface);
    width = surface->width;
    height = surface->height;
  }
  if (width == 0 || height == 0 || width > 4096 || height > 4096) return VK_ERROR_INITIALIZATION_FAILED;

  const uint32_t imageCount = info->minImageCount < 2 ? 2 : (info->minImageCount > 4 ? 4 : info->minImageCount);

  auto createImage = PDev<PFN_vkCreateImage>(device, "vkCreateImage");
  auto destroyImage = PDev<PFN_vkDestroyImage>(device, "vkDestroyImage");
  auto getImageReq = PDev<PFN_vkGetImageMemoryRequirements>(device, "vkGetImageMemoryRequirements");
  auto allocMem = PDev<PFN_vkAllocateMemory>(device, "vkAllocateMemory");
  auto freeMem = PDev<PFN_vkFreeMemory>(device, "vkFreeMemory");
  auto bindImage = PDev<PFN_vkBindImageMemory>(device, "vkBindImageMemory");
  auto createBuffer = PDev<PFN_vkCreateBuffer>(device, "vkCreateBuffer");
  auto getBufReq = PDev<PFN_vkGetBufferMemoryRequirements>(device, "vkGetBufferMemoryRequirements");
  auto bindBuffer = PDev<PFN_vkBindBufferMemory>(device, "vkBindBufferMemory");
  auto mapMem = PDev<PFN_vkMapMemory>(device, "vkMapMemory");
  auto createFence = PDev<PFN_vkCreateFence>(device, "vkCreateFence");
  if (!createImage || !destroyImage || !getImageReq || !allocMem || !freeMem || !bindImage || !createBuffer ||
      !getBufReq || !bindBuffer || !mapMem || !createFence) {
    Log("vkCreateSwapchainKHR missing device procs");
    return VK_ERROR_INITIALIZATION_FAILED;
  }

  const VkPhysicalDeviceMemoryProperties mp = MemoryProperties(ds.instance, ds.phys);
  auto* chain = new OhosSwapchain();
  chain->device = device;
  chain->surface = info->surface;
  chain->format = info->imageFormat;
  chain->colorSpace = info->imageColorSpace;
  chain->extent = {width, height};
  chain->imageCount = imageCount;

  VkImageUsageFlags usage = info->imageUsage | VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
  for (uint32_t i = 0; i < imageCount; ++i) {
    VkImageCreateInfo ici{};
    ici.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
    ici.imageType = VK_IMAGE_TYPE_2D;
    ici.format = info->imageFormat;
    ici.extent = {width, height, 1};
    ici.mipLevels = 1;
    ici.arrayLayers = 1;
    ici.samples = VK_SAMPLE_COUNT_1_BIT;
    ici.tiling = VK_IMAGE_TILING_OPTIMAL;
    ici.usage = usage;
    ici.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    ici.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    VkImage image = VK_NULL_HANDLE;
    VkResult r = createImage(device, &ici, nullptr, &image);
    if (r != VK_SUCCESS) {
      Log("vkCreateSwapchainKHR createImage[%u] ret=%d", i, r);
      return r;
    }
    VkMemoryRequirements req{};
    getImageReq(device, image, &req);
    const uint32_t mt = PickMemoryType(mp, req.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    VkMemoryAllocateInfo mai{};
    mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    mai.allocationSize = req.size;
    mai.memoryTypeIndex = mt;
    VkDeviceMemory mem = VK_NULL_HANDLE;
    r = allocMem(device, &mai, nullptr, &mem);
    if (r == VK_SUCCESS) r = bindImage(device, image, mem, 0);
    if (r != VK_SUCCESS) {
      Log("vkCreateSwapchainKHR image alloc/bind[%u] ret=%d", i, r);
      return r;
    }
    chain->images.push_back(image);
    chain->memories.push_back(mem);
  }

  // 读回缓冲：host visible + coherent
  VkBufferCreateInfo bci{};
  bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
  bci.size = static_cast<VkDeviceSize>(width) * height * 4;
  bci.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT;
  bci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
  VkResult r = createBuffer(device, &bci, nullptr, &chain->readback);
  if (r != VK_SUCCESS) {
    Log("vkCreateSwapchainKHR createBuffer ret=%d", r);
    return r;
  }
  VkMemoryRequirements breq{};
  getBufReq(device, chain->readback, &breq);
  const uint32_t bmt =
      PickMemoryType(mp, breq.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
  VkMemoryAllocateInfo bmai{};
  bmai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
  bmai.allocationSize = breq.size;
  bmai.memoryTypeIndex = bmt;
  r = allocMem(device, &bmai, nullptr, &chain->readbackMem);
  if (r == VK_SUCCESS) r = bindBuffer(device, chain->readback, chain->readbackMem, 0);
  if (r == VK_SUCCESS) r = mapMem(device, chain->readbackMem, 0, VK_WHOLE_SIZE, 0, &chain->readbackPtr);
  if (r != VK_SUCCESS) {
    Log("vkCreateSwapchainKHR readback alloc/bind/map ret=%d", r);
    return r;
  }

  VkFenceCreateInfo fci{};
  fci.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
  r = createFence(device, &fci, nullptr, &chain->presentFence);
  if (r != VK_SUCCESS) {
    Log("vkCreateSwapchainKHR createFence ret=%d", r);
    return r;
  }

  *out = Handle<VkSwapchainKHR>(reinterpret_cast<uintptr_t>(chain));
  Log("vkCreateSwapchainKHR ok %ux%u fmt=%d images=%u usage=0x%x", width, height, static_cast<int>(info->imageFormat),
      imageCount, static_cast<unsigned>(usage));
  return VK_SUCCESS;
}

void ShimDestroySwapchainKHR(VkDevice device, VkSwapchainKHR swapchain, const VkAllocationCallbacks*) {
  std::lock_guard<std::recursive_mutex> lock(gMutex);
  auto* chain = reinterpret_cast<OhosSwapchain*>(swapchain);
  if (!chain) return;
  auto dit = gDevices.find(Bits(device));
  if (dit != gDevices.end()) PrintPresentProfile(dit->second);
  gPacer.PrintStats();
  for (auto& kv : chain->windowImages) DestroyWindowImage(device, kv.second);
  chain->windowImages.clear();
  auto destroyImage = PDev<PFN_vkDestroyImage>(device, "vkDestroyImage");
  auto freeMem = PDev<PFN_vkFreeMemory>(device, "vkFreeMemory");
  auto destroyBuffer = PDev<PFN_vkDestroyBuffer>(device, "vkDestroyBuffer");
  auto unmapMem = PDev<PFN_vkUnmapMemory>(device, "vkUnmapMemory");
  auto destroyFence = PDev<PFN_vkDestroyFence>(device, "vkDestroyFence");
  if (chain->readbackMem && unmapMem) unmapMem(device, chain->readbackMem);
  if (chain->readback && destroyBuffer) destroyBuffer(device, chain->readback, nullptr);
  if (chain->readbackMem && freeMem) freeMem(device, chain->readbackMem, nullptr);
  for (size_t i = 0; i < chain->images.size(); ++i) {
    if (destroyImage) destroyImage(device, chain->images[i], nullptr);
    if (freeMem) freeMem(device, chain->memories[i], nullptr);
  }
  if (chain->presentFence && destroyFence) destroyFence(device, chain->presentFence, nullptr);
  delete chain;
}

VkResult ShimGetSwapchainImagesKHR(VkDevice, VkSwapchainKHR swapchain, uint32_t* count, VkImage* images) {
  std::lock_guard<std::recursive_mutex> lock(gMutex);
  auto* chain = reinterpret_cast<OhosSwapchain*>(swapchain);
  if (!chain || !count) return VK_ERROR_INITIALIZATION_FAILED;
  if (!images) {
    *count = chain->imageCount;
    return VK_SUCCESS;
  }
  const uint32_t n = *count < chain->imageCount ? *count : chain->imageCount;
  for (uint32_t i = 0; i < n; ++i) images[i] = chain->images[i];
  if (*count < chain->imageCount) return VK_INCOMPLETE;
  *count = n;
  return VK_SUCCESS;
}

VkResult ShimAcquireNextImageKHR(VkDevice device, VkSwapchainKHR swapchain, uint64_t timeout, VkSemaphore semaphore,
                                 VkFence fence, uint32_t* index) {
  std::lock_guard<std::recursive_mutex> lock(gMutex);
  auto* chain = reinterpret_cast<OhosSwapchain*>(swapchain);
  if (!chain || !index) return VK_ERROR_INITIALIZATION_FAILED;
  auto dit = gDevices.find(Bits(device));
  if (dit == gDevices.end()) return VK_ERROR_DEVICE_LOST;
  DeviceState& ds = dit->second;
  if (!EnsureDeviceInternal(device, ds)) return VK_ERROR_DEVICE_LOST;
  const uint32_t idx = chain->nextIndex++ % chain->imageCount;
  *index = idx;
  chain->acquired++;

  if ((semaphore != VK_NULL_HANDLE || fence != VK_NULL_HANDLE) && !ds.emptyCbs.empty()) {
    auto submit = PDev<PFN_vkQueueSubmit>(device, "vkQueueSubmit");
    if (!submit) return VK_ERROR_INITIALIZATION_FAILED;
    // 用预录制的空命令缓冲环形表：只提交、不做 CPU 等待；信号量/应用 fence 由 GPU 按队列顺序完成。
    VkCommandBuffer cb = ds.emptyCbs[ds.emptyNext++ % ds.emptyCbs.size()];
    VkSubmitInfo si{};
    si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
    si.commandBufferCount = 1;
    si.pCommandBuffers = &cb;
    si.signalSemaphoreCount = semaphore != VK_NULL_HANDLE ? 1 : 0;
    si.pSignalSemaphores = semaphore != VK_NULL_HANDLE ? &semaphore : nullptr;
    const VkResult r = submit(ds.queue, 1, &si, fence);
    if (r != VK_SUCCESS) Log("acquire signal submit ret=%d", r);
  }
  return VK_SUCCESS;
}

VkResult ShimAcquireNextImage2KHR(VkDevice device, const VkAcquireNextImageInfoKHR* info, uint32_t* index) {
  if (!info) return VK_ERROR_INITIALIZATION_FAILED;
  return ShimAcquireNextImageKHR(device, info->swapchain, info->timeout, info->semaphore, info->fence, index);
}

VkResult ShimQueuePresentKHR(VkQueue queue, const VkPresentInfoKHR* info) {
  if (!info) return VK_ERROR_INITIALIZATION_FAILED;
  gPacer.Ensure();
  std::unique_lock<std::recursive_mutex> lock(gMutex);
  auto qit = gQueueToDevice.find(Bits(queue));
  if (qit == gQueueToDevice.end()) {
    Log("vkQueuePresentKHR unknown queue %p", reinterpret_cast<void*>(queue));
    return VK_ERROR_DEVICE_LOST;
  }
  const uintptr_t deviceBits = qit->second;
  const VkDevice device = Handle<VkDevice>(deviceBits);
  auto dit = gDevices.find(deviceBits);
  if (dit == gDevices.end()) return VK_ERROR_DEVICE_LOST;
  DeviceState& ds = dit->second;
  if (!EnsureDeviceInternal(device, ds)) return VK_ERROR_DEVICE_LOST;

  auto resetCb = PDev<PFN_vkResetCommandBuffer>(device, "vkResetCommandBuffer");
  auto begin = PDev<PFN_vkBeginCommandBuffer>(device, "vkBeginCommandBuffer");
  auto end = PDev<PFN_vkEndCommandBuffer>(device, "vkEndCommandBuffer");
  auto cmdBarrier = PDev<PFN_vkCmdPipelineBarrier>(device, "vkCmdPipelineBarrier");
  auto cmdCopyToBuf = PDev<PFN_vkCmdCopyImageToBuffer>(device, "vkCmdCopyImageToBuffer");
  auto cmdCopyImage = PDev<PFN_vkCmdCopyImage>(device, "vkCmdCopyImage");
  auto cmdBlitImage = PDev<PFN_vkCmdBlitImage>(device, "vkCmdBlitImage");
  auto submit = PDev<PFN_vkQueueSubmit>(device, "vkQueueSubmit");
  auto waitFences = PDev<PFN_vkWaitForFences>(device, "vkWaitForFences");
  auto resetFences = PDev<PFN_vkResetFences>(device, "vkResetFences");
  if (!resetCb || !begin || !end || !cmdBarrier || !cmdCopyToBuf || !submit || !waitFences || !resetFences)
    return VK_ERROR_INITIALIZATION_FAILED;

  const char* presentEnv = std::getenv("PANVK_WSI_PRESENT");
  const bool forceCpu = presentEnv && (std::strcmp(presentEnv, "cpu") == 0 || std::strcmp(presentEnv, "0") == 0);

  VkResult overall = VK_SUCCESS;
  for (uint32_t s = 0; s < info->swapchainCount; ++s) {
    auto* chain = reinterpret_cast<OhosSwapchain*>(info->pSwapchains[s]);
    const uint32_t idx = info->pImageIndices ? info->pImageIndices[s] : 0;
    VkResult itemResult = VK_SUCCESS;
    if (!chain || idx >= chain->imageCount) {
      itemResult = VK_ERROR_OUT_OF_DATE_KHR;
    } else {
      auto sit = gSurfaces.find(Bits(chain->surface));
      if (sit == gSurfaces.end()) {
        itemResult = VK_ERROR_SURFACE_LOST_KHR;
      } else {
        OhosSurface* surface = sit->second;
        OHNativeWindowBuffer* nbuf = nullptr;
        int requestFenceFd = -1;
        PollFenceProbes(ds);
        const double tReq0 = NowMs();
        const int32_t rr = OH_NativeWindow_NativeWindowRequestBuffer(surface->window, &nbuf, &requestFenceFd);
        const double tReq1 = NowMs();
        if (rr == 0 && nbuf) ds.prof.reqWaitMs.push_back(tReq1 - tReq0);
        if (rr != 0 || !nbuf) {
          Log("RequestBuffer ret=%d nbuf=%p", rr, static_cast<void*>(nbuf));
          if (requestFenceFd >= 0) close(requestFenceFd);
          itemResult = VK_ERROR_OUT_OF_DATE_KHR;
        } else {
          WindowImage* wimg = forceCpu ? nullptr : GetOrCreateWindowImage(chain, device, ds, nbuf);
          bool usedGpu = false;
          VkResult submitFailure = VK_SUCCESS;
          if (wimg && cmdCopyImage && !ds.gpuCbs.empty()) {
            const bool formatMatch = (chain->format == wimg->format);
            const bool extentMatch = (chain->extent.width == wimg->width && chain->extent.height == wimg->height);
            if (formatMatch || (cmdBlitImage && extentMatch)) {
              // ---- 零拷贝路径：GPU 内部 copy/blit 到导入的窗口 dma-buf 图像，fence fd 交给 FlushBuffer ----
              const double tRec0 = NowMs();
              VkCommandBuffer cb = ds.gpuCbs[ds.gpuNext++ % ds.gpuCbs.size()];
              resetCb(cb, 0);
              VkCommandBufferBeginInfo bi{};
              bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
              bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
              begin(cb, &bi);
              VkImageMemoryBarrier bar{};
              bar.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
              bar.srcAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT | VK_ACCESS_TRANSFER_WRITE_BIT;
              bar.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
              bar.oldLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
              bar.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
              bar.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
              bar.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
              bar.image = chain->images[idx];
              bar.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
              cmdBarrier(cb, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT | VK_PIPELINE_STAGE_TRANSFER_BIT,
                         VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, nullptr, 0, nullptr, 1, &bar);
              bar.srcAccessMask = 0;
              bar.dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
              bar.oldLayout = wimg->layout;
              bar.newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
              bar.image = wimg->image;
              wimg->layout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
              cmdBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, nullptr, 0, nullptr,
                         1, &bar);
              VkImageSubresourceLayers sub{VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
              if (formatMatch && extentMatch) {
                VkImageCopy region{};
                region.srcSubresource = sub;
                region.dstSubresource = sub;
                region.srcOffset = {0, 0, 0};
                region.dstOffset = {0, 0, 0};
                region.extent = {chain->extent.width, chain->extent.height, 1};
                cmdCopyImage(cb, chain->images[idx], VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, wimg->image,
                             VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &region);
              } else {
                VkImageBlit region{};
                region.srcSubresource = sub;
                region.dstSubresource = sub;
                region.srcOffsets[0] = {0, 0, 0};
                region.srcOffsets[1] = {static_cast<int32_t>(chain->extent.width),
                                        static_cast<int32_t>(chain->extent.height), 1};
                region.dstOffsets[0] = {0, 0, 0};
                region.dstOffsets[1] = {static_cast<int32_t>(wimg->width), static_cast<int32_t>(wimg->height), 1};
                cmdBlitImage(cb, chain->images[idx], VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, wimg->image,
                             VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &region, VK_FILTER_NEAREST);
              }
              bar.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
              bar.dstAccessMask = VK_ACCESS_HOST_READ_BIT;
              bar.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
              bar.newLayout = VK_IMAGE_LAYOUT_GENERAL;
              bar.image = wimg->image;
              wimg->layout = VK_IMAGE_LAYOUT_GENERAL;
              cmdBarrier(cb, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0, 0, nullptr, 0, nullptr, 1,
                         &bar);
              VkResult r = end(cb);
              int flushFenceFd = -1;
              if (r == VK_SUCCESS) {
                VkFence fence = ds.displayFences.empty()
                                    ? VK_NULL_HANDLE
                                    : ds.displayFences[ds.displayNext++ % ds.displayFences.size()];
                if (fence) resetFences(device, 1, &fence);
                VkSubmitInfo si{};
                si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
                si.commandBufferCount = 1;
                si.pCommandBuffers = &cb;
                std::vector<VkPipelineStageFlags> stages;
                if (s == 0 && info->waitSemaphoreCount) {
                  si.waitSemaphoreCount = info->waitSemaphoreCount;
                  si.pWaitSemaphores = info->pWaitSemaphores;
                  stages.assign(info->waitSemaphoreCount, VK_PIPELINE_STAGE_TRANSFER_BIT);
                  si.pWaitDstStageMask = stages.data();
                }
                r = submit(ds.queue, 1, &si, fence);
                const double tRecDone = NowMs();
                ds.prof.recordSubmitMs.push_back(tRecDone - tRec0);
                if (r == VK_SUCCESS) {
                  const double tExp0 = NowMs();
                  if (fence && ds.displayFenceExportable && ds.getFenceFd) {
                    // 导出 sync_file fd 交给 FlushBuffer：GPU 完成后由消费端 fence 同步，CPU 不等待。
                    VkFenceGetFdInfoKHR gi{};
                    gi.sType = VK_STRUCTURE_TYPE_FENCE_GET_FD_INFO_KHR;
                    gi.fence = fence;
                    gi.handleType = VK_EXTERNAL_FENCE_HANDLE_TYPE_SYNC_FD_BIT;
                    int fd = -1;
                    const VkResult fr = ds.getFenceFd(device, &gi, &fd);
                    if (fr == VK_SUCCESS && fd >= 0) {
                      flushFenceFd = fd;
                    } else {
                      if (!chain->exportFailLogged) {
                        chain->exportFailLogged = true;
                        Log("vkGetFenceFdKHR failed ret=%d fd=%d; fallback CPU wait", fr, fd);
                      }
                      waitFences(device, 1, &fence, VK_TRUE, 5000000000ull);
                    }
                  } else if (fence) {
                    waitFences(device, 1, &fence, VK_TRUE, 5000000000ull);
                  }
                  ds.prof.exportMs.push_back(NowMs() - tExp0);
                  usedGpu = true;
                } else {
                  submitFailure = r;
                  Log("zero-copy present submit ret=%d", r);
                }
              }
              if (usedGpu) {
                const uint32_t rw = wimg->width < chain->extent.width ? wimg->width : chain->extent.width;
                const uint32_t rh = wimg->height < chain->extent.height ? wimg->height : chain->extent.height;
                // 在把 fenceFd 交给 FlushBuffer 之前 dup 一份：用于非阻塞探测 GPU 完成时刻，并检测“导出即已 signal”的假 fence
                if (flushFenceFd >= 0) {
                  const int probeFd = dup(flushFenceFd);
                  if (probeFd >= 0) {
                    struct pollfd pfd{};
                    pfd.fd = probeFd;
                    pfd.events = POLLIN;
                    if (poll(&pfd, 1, 0) > 0 && (pfd.revents & POLLIN)) {
                      ds.prof.alreadySignaled++;
                      close(probeFd);
                    } else {
                      ds.prof.fenceProbes.emplace_back(probeFd, NowMs());
                    }
                  }
                }
                // 把 RequestBuffer / 录制 / copy 提交 / fence 导出都放在 vsync 等待之前：
                //  - 窗口缓冲在周期中段已由合成器释放，RequestBuffer 不再和“vsync 时刻释放”竞态（原先偶发等 3ms）；
                //  - 等到 vsync 后只剩一次 FlushBuffer（~0.4ms），present 返回时刻紧贴 vsync，下一帧采样相位更稳。
                // 等待期间放开 gMutex，避免阻塞其他线程对 shim 的调用。
                lock.unlock();
                gPacer.PaceOnePresent();
                lock.lock();
                const double tFl0 = NowMs();
                const bool flushed = FlushWindowBuffer(surface, nbuf, requestFenceFd, flushFenceFd,
                                                       static_cast<int32_t>(rw), static_cast<int32_t>(rh),
                                                       static_cast<int32_t>(wimg->width),
                                                       static_cast<int32_t>(wimg->height), chain->presented);
                const double tFl1 = NowMs();
                ds.prof.flushMs.push_back(tFl1 - tFl0);
                if (!flushed) {
                  if (flushFenceFd >= 0) close(flushFenceFd);
                  itemResult = VK_ERROR_OUT_OF_DATE_KHR;
                } else {
                  if (ds.prof.lastFlushMs >= 0.0) ds.prof.intervalMs.push_back(tFl1 - ds.prof.lastFlushMs);
                  ds.prof.lastFlushMs = tFl1;
                  ds.prof.frames++;
                  chain->presented++;
                  if (chain->presented <= 2 || chain->presented % 30 == 0) {
                    Log("presented frame #%llu (image %u, zero-copy %ux%u fenceFd=%d)",
                        (unsigned long long)chain->presented, idx, wimg->width, wimg->height, flushFenceFd);
                  }
                  if (ds.prof.frames == 1) {
                    Log("frame timing #1: requestWait=%.3fms record+submit=%.3fms flush=%.3fms",
                        ds.prof.reqWaitMs.empty() ? -1.0 : ds.prof.reqWaitMs.back(),
                        ds.prof.recordSubmitMs.empty() ? -1.0 : ds.prof.recordSubmitMs.back(), tFl1 - tFl0);
                  }
                }
              } else if (submitFailure != VK_SUCCESS) {
                OH_NativeWindow_NativeWindowAbortBuffer(surface->window, nbuf);
                if (requestFenceFd >= 0) close(requestFenceFd);
                itemResult = submitFailure;
              }
            } else {
              Log("zero-copy skipped: format mismatch (swap=%d win=%d) blit=%s", static_cast<int>(chain->format),
                  static_cast<int>(wimg->format), cmdBlitImage ? "yes" : "no");
            }
          }
          if (!usedGpu && itemResult == VK_SUCCESS) {
            // ---- CPU 读回回退路径 ----
            size_t slotIdx = 0;
            VkCommandBuffer cb = VK_NULL_HANDLE;
            VkFence fence = VK_NULL_HANDLE;
            if (!ds.cpuCbs.empty()) {
              slotIdx = ds.cpuNext++ % ds.cpuCbs.size();
              cb = ds.cpuCbs[slotIdx];
              fence = ds.cpuFences[slotIdx];
              if (ds.cpuFenceUsed[slotIdx]) {
                waitFences(device, 1, &fence, VK_TRUE, 5000000000ull);
              }
              resetFences(device, 1, &fence);
              resetCb(cb, 0);
            }
            VkResult r = cb ? VK_SUCCESS : VK_ERROR_INITIALIZATION_FAILED;
            if (r == VK_SUCCESS) {
              VkCommandBufferBeginInfo bi{};
              bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
              bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
              begin(cb, &bi);
              VkImageMemoryBarrier bar{};
              bar.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
              bar.srcAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT | VK_ACCESS_TRANSFER_WRITE_BIT;
              bar.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
              bar.oldLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
              bar.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
              bar.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
              bar.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
              bar.image = chain->images[idx];
              bar.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
              cmdBarrier(cb, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT | VK_PIPELINE_STAGE_TRANSFER_BIT,
                         VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, nullptr, 0, nullptr, 1, &bar);
              VkBufferImageCopy region{};
              region.bufferOffset = 0;
              region.bufferRowLength = 0;
              region.bufferImageHeight = 0;
              region.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
              region.imageOffset = {0, 0, 0};
              region.imageExtent = {chain->extent.width, chain->extent.height, 1};
              cmdCopyToBuf(cb, chain->images[idx], VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, chain->readback, 1, &region);
              bar.srcAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
              bar.dstAccessMask = 0;
              bar.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
              bar.newLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
              cmdBarrier(cb, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, nullptr, 0,
                         nullptr, 1, &bar);
              r = end(cb);
            }
            if (r == VK_SUCCESS) {
              VkSubmitInfo si{};
              si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
              si.commandBufferCount = 1;
              si.pCommandBuffers = &cb;
              std::vector<VkPipelineStageFlags> stages;
              if (s == 0 && info->waitSemaphoreCount) {
                si.waitSemaphoreCount = info->waitSemaphoreCount;
                si.pWaitSemaphores = info->pWaitSemaphores;
                stages.assign(info->waitSemaphoreCount, VK_PIPELINE_STAGE_TRANSFER_BIT);
                si.pWaitDstStageMask = stages.data();
              }
              r = submit(ds.queue, 1, &si, fence);
              if (r == VK_SUCCESS) {
                r = waitFences(device, 1, &fence, VK_TRUE, 5000000000ull);
                ds.cpuFenceUsed[slotIdx] = 1;
              }
            }
            if (r != VK_SUCCESS) {
              Log("present copy submit/wait ret=%d", r);
              OH_NativeWindow_NativeWindowAbortBuffer(surface->window, nbuf);
              if (requestFenceFd >= 0) close(requestFenceFd);
              itemResult = r == VK_TIMEOUT ? VK_ERROR_OUT_OF_DATE_KHR : r;
            } else if (!BlitPixelsToWindowBuffer(surface, nbuf, requestFenceFd,
                                                 static_cast<const uint8_t*>(chain->readbackPtr), chain->format,
                                                 chain->extent.width, chain->extent.height, chain->presented)) {
              itemResult = VK_ERROR_OUT_OF_DATE_KHR;
            } else {
              chain->presented++;
              if (chain->presented <= 2 || chain->presented % 30 == 0) {
                Log("presented frame #%llu (image %u, cpu-readback %ux%u)", (unsigned long long)chain->presented, idx,
                    chain->extent.width, chain->extent.height);
              }
            }
          }
        }
      }
    }
    if (info->pResults) info->pResults[s] = itemResult;
    if (itemResult != VK_SUCCESS) overall = itemResult;
  }
  return overall;
}

void ShimGetDeviceQueue(VkDevice device, uint32_t family, uint32_t index, VkQueue* queue) {
  std::lock_guard<std::recursive_mutex> lock(gMutex);
  auto fn = PDev<PFN_vkGetDeviceQueue>(device, "vkGetDeviceQueue");
  if (!fn) return;
  fn(device, family, index, queue);
  if (queue && *queue) {
    auto it = gDevices.find(Bits(device));
    if (it != gDevices.end()) {
      if (it->second.queue == VK_NULL_HANDLE || family == 0) {
        it->second.queue = *queue;
        it->second.queueFamily = family;
      }
      gQueueToDevice[Bits(*queue)] = Bits(device);
    }
  }
}

void ShimGetDeviceQueue2(VkDevice device, const VkDeviceQueueInfo2* info, VkQueue* queue) {
  if (!info) return;
  ShimGetDeviceQueue(device, info->queueFamilyIndex, info->queueIndex, queue);
}

// ---------------------------------------------------------------------------
// 派发
// ---------------------------------------------------------------------------

PFN_vkVoidFunction ShimGdpa(VkDevice device, const char* name);

PFN_vkVoidFunction ShimGipa(VkInstance instance, const char* name) {
  if (!name) return nullptr;
  if (!EnsurePanvk()) return nullptr;
  if (instance != VK_NULL_HANDLE) gLastInstance = instance;
#define MATCH(n, fn) if (std::strcmp(name, n) == 0) return reinterpret_cast<PFN_vkVoidFunction>(fn)
  MATCH("vkCreateInstance", ShimCreateInstance);
  MATCH("vkEnumerateInstanceExtensionProperties", ShimEnumerateInstanceExtensionProperties);
  MATCH("vkEnumeratePhysicalDevices", ShimEnumeratePhysicalDevices);
  MATCH("vkCreateDevice", ShimCreateDevice);
  MATCH("vkEnumerateDeviceExtensionProperties", ShimEnumerateDeviceExtensionProperties);
  MATCH("vkGetDeviceProcAddr", ShimGdpa);
  MATCH("vkGetDeviceQueue", ShimGetDeviceQueue);
  MATCH("vkGetDeviceQueue2", ShimGetDeviceQueue2);
  MATCH("vkCreateSurfaceOHOS", ShimCreateSurfaceOHOS);
  MATCH("vkDestroySurfaceKHR", ShimDestroySurfaceKHR);
  MATCH("vkGetPhysicalDeviceSurfaceSupportKHR", ShimGetPhysicalDeviceSurfaceSupportKHR);
  MATCH("vkGetPhysicalDeviceSurfaceCapabilitiesKHR", ShimGetPhysicalDeviceSurfaceCapabilitiesKHR);
  MATCH("vkGetPhysicalDeviceSurfaceCapabilities2KHR", ShimGetPhysicalDeviceSurfaceCapabilities2KHR);
  MATCH("vkGetPhysicalDeviceSurfaceFormatsKHR", ShimGetPhysicalDeviceSurfaceFormatsKHR);
  MATCH("vkGetPhysicalDeviceSurfaceFormats2KHR", ShimGetPhysicalDeviceSurfaceFormats2KHR);
  MATCH("vkGetPhysicalDeviceSurfacePresentModesKHR", ShimGetPhysicalDeviceSurfacePresentModesKHR);
  MATCH("vkGetPhysicalDevicePresentRectanglesKHR", ShimGetPhysicalDevicePresentRectanglesKHR);
  MATCH("vkGetDeviceGroupSurfacePresentModesKHR", ShimGetDeviceGroupSurfacePresentModesKHR);
  MATCH("vkCreateSwapchainKHR", ShimCreateSwapchainKHR);
  MATCH("vkDestroySwapchainKHR", ShimDestroySwapchainKHR);
  MATCH("vkGetSwapchainImagesKHR", ShimGetSwapchainImagesKHR);
  MATCH("vkAcquireNextImageKHR", ShimAcquireNextImageKHR);
  MATCH("vkAcquireNextImage2KHR", ShimAcquireNextImage2KHR);
  MATCH("vkQueuePresentKHR", ShimQueuePresentKHR);
#undef MATCH
  return gPanvkGipa(instance, name);
}

PFN_vkVoidFunction ShimGdpa(VkDevice device, const char* name) {
  if (!name) return nullptr;
  if (!EnsurePanvk()) return nullptr;
#define MATCH(n, fn) if (std::strcmp(name, n) == 0) return reinterpret_cast<PFN_vkVoidFunction>(fn)
  MATCH("vkGetDeviceQueue", ShimGetDeviceQueue);
  MATCH("vkGetDeviceQueue2", ShimGetDeviceQueue2);
  MATCH("vkCreateSwapchainKHR", ShimCreateSwapchainKHR);
  MATCH("vkDestroySwapchainKHR", ShimDestroySwapchainKHR);
  MATCH("vkGetSwapchainImagesKHR", ShimGetSwapchainImagesKHR);
  MATCH("vkAcquireNextImageKHR", ShimAcquireNextImageKHR);
  MATCH("vkAcquireNextImage2KHR", ShimAcquireNextImage2KHR);
  MATCH("vkQueuePresentKHR", ShimQueuePresentKHR);
  MATCH("vkGetDeviceGroupSurfacePresentModesKHR", ShimGetDeviceGroupSurfacePresentModesKHR);
#undef MATCH
  auto it = gDevices.find(Bits(device));
  if (it == gDevices.end()) return nullptr;
  auto gdpa = PInst<PFN_vkGetDeviceProcAddr>(it->second.instance, "vkGetDeviceProcAddr");
  return gdpa ? gdpa(device, name) : nullptr;
}

}  // namespace

extern "C" __attribute__((visibility("default"))) PFN_vkVoidFunction vk_icdGetInstanceProcAddr(VkInstance instance,
                                                                                             const char* name) {
  return ShimGipa(instance, name);
}

extern "C" __attribute__((visibility("default"))) PFN_vkVoidFunction vkGetInstanceProcAddr(VkInstance instance,
                                                                                          const char* name) {
  return ShimGipa(instance, name);
}

extern "C" __attribute__((visibility("default"))) PFN_vkVoidFunction vkGetDeviceProcAddr(VkDevice device,
                                                                                        const char* name) {
  return ShimGdpa(device, name);
}

extern "C" __attribute__((visibility("default"))) VkResult vk_icdNegotiateLoaderICDInterfaceVersion(uint32_t* version) {
  if (!version) return VK_ERROR_INITIALIZATION_FAILED;
  if (*version > 5) *version = 5;
  return VK_SUCCESS;
}

extern "C" __attribute__((visibility("default"))) PFN_vkVoidFunction vk_icdGetPhysicalDeviceProcAddr(VkInstance instance,
                                                                                                    const char* name) {
  return ShimGipa(instance, name);
}
