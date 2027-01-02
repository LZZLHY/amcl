# panvk（Mesa PanVK kbase 后端）：OHOS 交叉构建配方

本目录记录 AMCL 可选图形后端 `panvk` 所用驱动库的来源、补丁与构建步骤。

## 来源与许可（使用的开源项目）

| 项目 | 仓库 / 地址 | 版本 / 提交 | 许可 | 用途 |
|---|---|---|---|---|
| Mesa（PanVK / Panfrost / NIR / CLC） | <https://gitlab.freedesktop.org/mesa/mesa> | 上游主干（本配方不直接克隆） | MIT | 驱动本体 |
| Alhkxsj/mesa | <https://github.com/Alhkxsj/mesa> | 固定提交 `cf5d55b6f4c7cb38a7ba1c179568f5728896c7fc`（`Mesa 26.3.0-devel`，`main` 与 `termux` 同提交，2026-12-29） | MIT | 实际构建的 Mesa fork（带 `mali_kbase` 后端） |
| libdrm | <https://gitlab.freedesktop.org/mesa/drm> | 参考产物用 `92e145ce8f6aa0d22ed52e29e81845008d53c3d3`（2026-11-03）；`build-ohos.sh` 默认浅克隆默认分支 | MIT | 交叉编译为运行时依赖 `libdrm.so.2` |
| libexpat | <https://github.com/libexpat/libexpat> | 2.5.0（经 Mesa `subprojects/expat.wrap` 下载 tarball） | MIT | 运行时依赖 `libexpat.so.1` |
| OpenHarmony SDK | <https://gitee.com/openharmony>（发行版 SDK，API 20） | clang 15 / API 20 sysroot（musl + libc++） | Apache-2.0 等 | 交叉工具链与 sysroot；`libc++_shared.so`（仓库已有） |

`build-ohos.sh` 只克隆两个仓库：Alhkxsj/mesa（固定提交）与 gitlab.freedesktop.org/mesa/drm（libdrm）；libexpat 2.5.0 由 Mesa 的 wrap 在 `meson setup` 阶段下载；宿主工具由同一份 Mesa 源码原生编译。

## 补丁（按顺序应用）

1. `patches/0001-skip-display-wsi-when-platforms-empty.patch`
   `-Dplatforms=` 空时跳过 `wsi_common_display.c`（OHOS musl 无 `pthread_cancel`）；
2. `patches/0002-kbase-mem-import-32-byte-shape.patch`
   `MEM_IMPORT` 的 32 字节请求形状（HarmonyOS 7 / kbase CSF uAPI 1.38；24/40 字节返回 `ENOIOCTLCMD=515`）。

## 构建

使用 OpenHarmony SDK（API 20 clang 15.0.4，目标 `aarch64-linux-ohos`，musl + libc++）交叉编译：

```
meson setup build-ohos <mesa> --cross-file ohos-cross.ini \
  -Doptimization=3 -Ddebug=false -Db_ndebug=true \
  -Dplatforms= -Dvulkan-drivers=panfrost -Dpanfrost-kmds=kbase -Dpanfrost-rust=false \
  -Dgallium-drivers= -Dopengl=false -Dgles1=disabled -Dgles2=disabled -Degl=disabled -Dglx=disabled \
  -Dllvm=disabled -Dmesa-clc=system -Dprecomp-compiler=system -Dbuild-tests=false -Dvalgrind=disabled
ninja -C build-ohos src/panfrost/vulkan/libvulkan_panfrost.so
```

`build-ohos.sh` 封装了上述步骤（含宿主工具、libdrm、rpath 处理）；脚本中的容器路径需按本机环境修改。

## 产物

- `MyApplication/entry/libs/arm64-v8a/libvulkan_panfrost.so`
  - 20,328,168 字节，SHA-256 `0477035174b7211201dd235c4ae48d274e8759b7bd507936653d5eaae05184e2`
  - HAP 打包时由 hvigor strip 为 18,953,256 字节（`e708b831…`）
- 运行依赖：`libdrm.so.2`、`libexpat.so.1`（同目录）；`libc++_shared.so` 已有。

## 运行方式（简述）

- 仅当用户在「设置 → 图形后端」显式选择 `panvk (Mesa Vulkan)` 时启用；未选择时走原有路径，行为不变。
- 进程内 `dlopen("libamcl_panvk_wsi.so")`，由 WSI shim 仿真 `VK_OHOS_surface`/swapchain，
  再加载 `libvulkan_panfrost.so` 并通过 `/dev/mali0` 提交 GPU。
- 相关环境变量：`PANVK_KBASE_DEVICE=/dev/mali0`、`PAN_KMOD_RESTRICT_TO_BACKENDS=kbase`、
  `PANVK_KBASE_EXPERIMENT=vertexPipelineStoresAndAtomics`（`AMCL_PANVK_VERTEX_ATOMICS=0` 可关）。
