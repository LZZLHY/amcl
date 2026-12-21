# MobileGL v26.11-alpha.2 上游与下游核对

旧包使用 AMCL fork `b8139cdd1240143e9a50410184d69635dc263d24`，其官方基线为 `0d2fceab0eb0776b8e9c10903b50572579de8cc3`。新基线来自上游预发行的附注标签对象 `3da3daf0736004c9fde2133e370dd20d4c8126be`，解引用为提交 `a54c7b49c9d89d7fe19ab6eaab1e5f0ef26c0ee1`，树为 `eb7dc6d897098c76b657ffb82a3a1f735bbf4871`。当前消费的 fork 提交由主仓 `deps.lock [mobilegl]` 和 gitlink 共同锁定。[官方预发行](https://github.com/MobileGL-Dev/MobileGL/releases/tag/v26.11-alpha.2) · [官方源码](https://github.com/MobileGL-Dev/MobileGL/tree/a54c7b49c9d89d7fe19ab6eaab1e5f0ef26c0ee1)

旧栈的 33 个提交逐个比较了实际接口与语义。按 patch-id 比较，旧栈中没有一个完整提交与官方新基线的补丁完全相同。表中的“上游承接”指检查过源代码后确认相应行为已由上游接口承担。VSync 上游提交 `c60639db` 确实是新标签的祖先。EGL 窗口与上下文登记已迁到独立对象，局部纹理上传已迁到 MGPipe 的记录和消费路径。[EGLSurfaceRegistry](https://github.com/MobileGL-Dev/MobileGL/commit/7de09a67) · [资源生命周期修正](https://github.com/MobileGL-Dev/MobileGL/commit/0059ccdd) · [上游 VSync](https://github.com/MobileGL-Dev/MobileGL/commit/c60639db1d90330ec0d9bc76c6e79107f4e2b200)

| 旧提交 | 功能 | alpha.2 的处理及原因 |
| --- | --- | --- |
| `2dfebe20` | 标准流头文件 | 保留显式 `<sstream>`，让 OHOS libc++ 直接获得所用类型。 |
| `984aa40f` | Vulkan 平台选择 | 保留 `VK_USE_PLATFORM_OHOS`，在同样定义 `__linux__` 的工具链上避免选入 X11。 |
| `2df8daa0` | 聚合构造 | 保留 Clang 15 需要的显式构造，适配实际参数；上游 GLX 已使用全局 `::Display` 的位置按原版消费。 |
| `feb0981e` | 结构化绑定与 lambda | 在仍需闭包捕获的转换器路径使用局部副本，使固定 SDK 的 Clang 15 可以编译。 |
| `24ad06d1` | `expected` | 保留对标准库特性的检测、vendored 单头及许可，新上游着色器错误分支也返回同一别名。 |
| `d1b94c83` | OHOS CMake | 将设备共享库、平台源文件和编译定义接入新的对象目标。OHOS 缺省构建单进程后端；GLX、GLVND、Wayland 与桌面静态库留给对应平台。 |
| `806f22a8` | `std::format` | 保留 SDK 所需的实验标准库编译定义与链接库。 |
| `aafa3711` | 静态库符号 | 保留 ELF 归档符号隐藏，避免应用同时加载的 glslang/SPIRV-Cross 等库互相绑定。 |
| `3fdf2763` | HiLog | 在上游日志入口使用 OHOS HiLog，保留原日志等级和可见性。 |
| `d780f7eb` | OHOS WSI | 在新的 Magma Vulkan 设备/窗口代码中建立 OHOS surface 并检查队列呈现能力。 |
| `fb8bdbbc` | 原生窗口类型 | 在上游 `EGLSurfaceRegistry` 的窗口类型表中登记 OHOS，并在 EGL 与两个本地后端传递真实 native-window 句柄。 |
| `ce800eac` | pbuffer 与切窗 | 上游登记器承接 surface 激活和退休；保留 OH_NativeImage 拥有的 pbuffer 队列，切换同设备 surface 时保留 GL 对象及 Vulkan 设备。 |
| `ac062748` | 解析器归属 | OHOS 共享库保留 `-Bsymbolic-functions`，使后端内部的 GL/EGL 函数表绑定到自己的映像。 |
| `568e54e5` | 旋转尺寸反馈 | 区分逻辑 drawable、缓冲回显与交换链图像尺寸。初次移植漏掉了无显式窗口尺寸时的重建依据。`a44c60eb` 改用同一目标被替换的实际交换链识别回显，并覆盖 90°、270°、真实缩放及跨目标隔离。 |
| `7c2c73c3` | 真实呈现序号 | 保留 `mobileglGetPresentedSequenceV1`。通信层继续使用上游函数表，当前提交线程发布真实后端结果；合法暂缓或失败不能增加成功帧。 |
| `84887f68` | 持久映射地址 | 上游 Pipe 已阻止活动指针迁移并处理 resident flush。首次映射仍优先获得可长期保持的真实存储。 |
| `920894cd` | 持久可读映射 | 上游负责 fence/flush/readback；没有 coherent 存储和读回能力时，普通与 DSA 两个入口撤销预映射并报错。 |
| `7fec1e92` | EGL 扩展声明 | 适配上游统一扩展表，移除缺完整命令的 EXT platform-base 声明和无标准依据的 KHR 名称；保留 core 入口。 |
| `9952d8f6` | 精度与失败重链接 | 保留可执行 IR 的 Float64 资格、缓存命名空间、current 旧可执行体和 TF 所有者寿命；current 所有权跟随上游移到 GLContext。采用上游已存在的失败程序 uniform 查询报错。 |
| `49460204` | Copy buffer 查询 | 继续读取当前 GL 上下文的两个真实绑定槽，校验查询宽度、待处理错误和删除解绑。回归直接进上游 BufferTest。 |
| `13c1e4e0` | VSync | 上游承接 swap interval 与每个 surface 的恢复；OHOS 复用该请求和呈现模式，不额外维护一份请求状态。 |
| `f9e33808` | EGL drawable 尺寸 | 保留由成功呈现回传的宽高，并在失败、surface 退休及切换时撤销陈旧窗口尺寸；pbuffer 使用自身分配尺寸。 |
| `baf08f41` | 空纹理定义 | 保留定义时预留地址、延后首次 CPU 物化。带数据与绑定 PBO 的上传继续走真实数据路径。 |
| `d87a7aa5` | 分配负控 | 保留显式旧提交和独立源码目录作为负控；由覆盖首次映射、局部写及 ASan/UBSan 的同一测试执行。 |
| `54937e47` | GPU 写后再局部 CPU 写 | 上游 Pipe 记录、提交与后端消费承接时序；旧后端直接读取前端对象的回调退役。 |
| `cdee2724` | 连续局部 CPU 写 | 上游精确 dirty footprint 保留每块写入的内容，旧 backend shadow 合并接缝退役。 |
| `0c4cca7d` | RGB/深度格式局部更新 | 上游依据 dirty footprint 保全区域外 GPU 像素。下游在 Wire 上传路径检查转换范围和 Vulkan staging 偏移，避免旧全 mip 转换和不适用的固定对齐。 |
| `7078c92b` | 有界 uniform 诊断 | 继续默认关闭，启用时从后端 program record 与真实绑定路径采样，保留原数量/容量上限，避免跨线程访问 GL 前端。 |
| `234a95b8` | 大纹理按需零页 | 保留大块匿名映射、移动、截断后重新扩展的零值语义，首次局部写只触及实际页面。 |
| `51462211` | WSI 预旋转 | 在新 swapchain 分层中保留按 surface capability 获取方向及不同坐标空间的 extent。 |
| `b0063cbb` | 旋转能力位 | 合并到同一个 pre-transform 选择过程，使用实际 supportedTransforms。 |
| `6d85f6ad` | 当前旋转方向 | 使用驱动报告的当前变换，避免无条件选择补偿方向，保留 resize 与代次处理。 |
| `b8139cdd` | 原件可复建 | 保留文件路径归一化和固定 SPIRV-Cross 来源信息；库与 sidecar 使用消费提交和实际 ELF 重新计算。 |

alpha.2 的 13 个一级 gitlink 全部采用标签原件。与旧基线相比，apitrace 由 `c8036190` 更新至 `1f1100e3`，glslang 由 `fa562bb9` 更新至 `892c1e3f`，新增 flatbuffers `7e163021`。glslang 的 `known_good.json` 仍固定 SPIRV-Tools `33e02568` 和 SPIRV-Headers `2a611a97`。实际构建只准备所选目标所需的输入。
