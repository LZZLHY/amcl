# MobileGL：OHOS 独立图形 DSO

源码以 Git 子模块形式锁定在 `src/`。完整的 fork 身份、第三方依赖和制品指纹见 [deps.lock](../../deps.lock) 的 `[mobilegl]` 节。

<!-- mobilegl-source:begin -->
当前公开快照的源码提交和基线见上述依赖锁。
<!-- mobilegl-source:end -->

## 普通 HAP 使用随仓的锁定输入

[dist/](dist/) 随公开快照保留 libmobilegl.so、libmobilegl.unstripped.so 和 build-provenance.json。普通 HAP 构建使用这三份输入，无需先运行源码重编配方。

在 MyApplication/ 执行，工具配置见 [BUILD_SNAPSHOT.md](../../docs/BUILD_SNAPSHOT.md)：

```powershell
node scripts/prepare-public-deps.mjs
node scripts/prepare-public-deps.mjs --check
```

默认准备入口会校验 MobileGL 来源与 dist 指纹，并准备 HAP 所需的 entry/libs/arm64-v8a/libmobilegl.so。现役 default/store/sideload/desktop 四产品都要求这份图形输入；不能把它仅当作 default 的可选验证库。

带独立源码准备入口的快照只需检出 MobileGL 顶层 fork 来校验锁定制品。旧快照继续按原配方初始化嵌套源码。准备入口跳过可选 trace_replay 工具的 LFS 回放夹具。

## 可选：独立源码重编

完成依赖准备和 SDK 配置后可执行：

```powershell
node scripts/prepare-public-deps.mjs --mobilegl-source
pwsh -File prebuilt/mobilegl/build-mobilegl.ps1
```

[build-mobilegl.ps1](build-mobilegl.ps1) 使用 DEVECO_SDK_HOME 下的 Windows Native SDK、CMake、Ninja、LLVM 和 PATH 中的 Python。构建设置包括 OHOS arm64、c++_static、Release 和 LTO=OFF，具体参数以脚本为准。命令会覆盖随仓 dist 的两份库和 build-provenance.json，因此这一步用于独立重建研究，不是普通 HAP 的必需步骤。

2026-09-24 的公开源码独立目录验证已完成编译，但新生成 stripped/unstripped 库的 SHA-256 与 deps.lock 中锁定产物不同，无法通过严格的包输入门禁。每次重编均可用 `node scripts/check-mobilegl-build-contract.mjs --product default` 将两份 ELF 与当前版本锁独立比对。

需要保留研究结果时，先另存新库、provenance 和日志。**仅在确认放弃本工作区的 dist 重编结果后**，可在 MyApplication/ 恢复当前公开提交的锁定输入：

```powershell
git restore -- prebuilt/mobilegl/dist
node scripts/check-mobilegl-build-contract.mjs --prepare --product default
```

## 运行与验证范围

MobileGL 提供独立 GL/EGL provider。游戏能否选择它由实际包内库、设备能力、游戏请求和窗口 provider 的准入决定，携带库并不保证所有组合可运行。宿主和 SDL3/GLFW 通过共享的图形生命周期契约接入，见 [architecture.md](../../docs/architecture.md)。

scripts/check-mobilegl-build-contract.mjs 检查来源、两份 dist 的 SHA-256 和运行时 ELF 内容；HAP 二次 strip 的检查比较已分配 ELF section。源码、单库编译、完整 HAP、安装与设备运行是不同验证范围，本说明不把其中一项通过视为其他项已通过。

该公开说明不复制内部设备施工记录。来源与许可索引见 [CREDITS.md](../../docs/CREDITS.md)。
