# SDL3：OHOS 窗口、输入与宿主运行时适配

窗口库和手柄库使用同一份 [SDL 官方源码](https://github.com/libsdl-org/SDL/tree/d4593c2c1fe695b23d30c7302b6c55ee7003913f)，分别维护补丁和构建记录。普通 HAP 构建使用公开快照内的两份锁定库。版本、来源和产物摘要见 [deps.lock](../../deps.lock) 中的 sdl3-native 和 sdl3-controller 两节。

## 当前配方

| 用途 | 补丁顺序 | 构建来源 | HAP 输入 |
| --- | --- | --- | --- |
| 游戏窗口、输入和 Vulkan 窗口恢复 | [upstream/series](upstream/series) | [窗口构建记录](build-provenance.json) | [libSDL3.so](../../entry/libs/arm64-v8a/libSDL3.so) |
| 游戏模组独立访问手柄 | [upstream/series-controller](upstream/series-controller) | [手柄构建记录](controller-build-provenance.json) | [libamcl_sdl_controller.so](../../entry/libs/arm64-v8a/libamcl_sdl_controller.so) |

运行时的组合校验见 [runtime-manifest.json](runtime-manifest.json)。[历史测试样本](tests/fixtures/e293db30d/) 只用于对应宿主测试。

## 准备与独立重建

以下命令在 MyApplication/ 执行：

```powershell
node scripts/prepare-public-deps.mjs
pwsh -File scripts/build-sdl3-ohos.ps1
pwsh -File scripts/build-sdl3-ohos.ps1 -Controller
node scripts/check-sdl3-artifact.mjs
```

普通 HAP 构建只需要第一步准备所需输入，并使用快照中的 SDL3 库；其余命令用于单独重编和核验。Windows 配方 [scripts/build-sdl3-ohos.ps1](../../scripts/build-sdl3-ohos.ps1) 使用本机 SDK，在独立构建 worktree 按顺序先 git apply --check 再应用补丁，核对补丁摘要、来源和最终产物。Docker 配方另见 [docker/build_sdl3_ohos.sh](../../docker/build_sdl3_ohos.sh)，需要相应容器环境。

scripts/check-sdl3-artifact.mjs 校验补丁/产物身份；scripts/check-sdl3-launch-contract.mjs、test-sdl3-host-runtime.mjs 等检查宿主契约。补丁摘要会进入 SDL revision，因此只改 series 而继续使用旧 SO 应被拒绝。

编译、ABI/符号、HAP 包内身份与实际设备运行是不同层次的验证。公开快照没有附带内部设备原始日志，也不声明所有游戏、加载器、窗口恢复和性能组合都已通过。

## 来源与署名

当前配方使用 [SDL 官方的 OpenHarmony 适配](https://github.com/libsdl-org/SDL/pull/16281)。历史分支和历史补丁的产物摘要只用于对应版本的复核。

保留 SDL 上游许可证、版权与提交作者信息；具体文本见准备后的上游 LICENSE.txt，fixture 的许可证仅针对其对应材料。工程构建总入口见 [BUILD_SNAPSHOT.md](../../docs/BUILD_SNAPSHOT.md)，组件来源见 [CREDITS.md](../../docs/CREDITS.md)。
