<div align="center">
  <img src="./assets/agc-icon-216.png" width="112" height="112" alt="AMCL 图标">
  <h1>AMCL Launcher</h1>
  <p>在 HarmonyOS NEXT 设备上运行 Minecraft Java Edition</p>
  <p><strong>简体中文</strong> · <a href="README.en.md" lang="en">English</a></p>
  <p><a href="https://amcl.lovedhy.cn/download">官网下载</a> · <a href="https://github.com/LZZLHY/amcl/releases/latest">GitHub 稳定版</a> · <a href="https://amcl.lovedhy.cn/docs/getting-started">快速开始</a> · <a href="docs/compatibility-and-feedback.md">兼容性与故障反馈</a></p>
</div>

AMCL 是面向 HarmonyOS NEXT 手机、平板和电脑的独立第三方 Minecraft Java Edition 启动器。它使用本机 OpenJDK 准备游戏、模组、存档和输入配置。

**AMCL Launcher 是独立第三方项目，未经 Mojang 或 Microsoft 批准，也不代表 Mojang、Microsoft、Xbox、网易或华为。**

## 公开源码与安装包的账号范围

**[AMCL 1.0.10](https://github.com/LZZLHY/amcl/releases/tag/v1.0.10)** 修复了 26.4.1 使用系统 OpenGL 时画面回跳、局部不刷新和恢复后的部分触控问题，新增鸿蒙电脑直装包。[完整更新日志](https://amcl.lovedhy.cn/changelog/v1.0.10)

- **手机、平板和原有侧载用户**请选通用 HAP。1.0.9 的应用内更新仍可能失败，请沿用原签名手动侧载，切勿先卸载。
- **鸿蒙电脑首次安装**可选择已签名的直装 APP，打开文件后按系统提示确认。已有自签 HAP 的用户请继续沿用原方式更新。

官方包保留离线玩家、第三方皮肤站账号和本地外观。微软账户改用设备授权，授权页显示 **Axe Launcher**，原微软玩家需重新登录。[本仓公开源码](MyApplication/SOURCE_SNAPSHOT.json)只支持微软登录，使用独立的 **AMCL Launcher** 注册，启动新游戏前会联网核实 Java 版游戏资格和玩家档案。

技术流程与核验范围见[微软登录审查说明](docs/account-review.zh-CN.md)和 [English review guide](docs/account-review.md)。审查说明仅适用于公开源码。

构建公开版本前请阅读[构建说明](MyApplication/docs/BUILD_SNAPSHOT.md)。源码清单中的来源提交指微软专用导出源。

更换游戏账号前请备份世界。玩家 UUID 变化可能影响背包、位置和服务器进度的关联。不要分享密码、登录码、令牌或完整授权链接。

## 安装与首次使用

**只用鸿蒙手机或平板**也可以安装 AMCL。按 [DSHM 与 haplink 图文教程](https://amcl.lovedhy.cn/docs/install-haplink) 连接本机无线调试，可以手动签装，也可以让 DeepSeek 处理。首次使用的完整提示词见教程。

已启用 [haplink](https://github.com/LZZLHY/haplink) 0.13.0 或以上版本时，打开 DSHM「设置 → haplink → DeepSeek」，保留默认的 AMCL 仓库地址，点「打开聊天」。核对自动填好的草稿后点「发送」。需要信任时，确认是自己发起的 HapLink 请求，点本次「信任」后等待回执即可。

1. **安装通用侧载包。** 从 [官网下载页](https://amcl.lovedhy.cn/download) 或 [GitHub 正式版](https://github.com/LZZLHY/amcl/releases/latest) 获取未签名的通用侧载 `.hap`。使用 haplink 时也可直接获取 AMCL 最新版。确认来源为 `LZZLHY/amcl`、包名为 `com.amcl.launcher`。Windows 电脑配合 USB 安装可看 [HoKit 图文教程](https://amcl.lovedhy.cn/docs/install-hokit)。[全部正式版和预览版](https://github.com/LZZLHY/amcl/releases)
2. **选择游戏账号。** 在首页点击头像，使用拥有 Minecraft Java 版资格的微软账户登录。
3. **下载一个游戏版本。** 在「下载 → 版本」选一个 Minecraft 正式版。第一次可以保留「原版」，点「开始下载」。想玩模组时，再按模组要求为实例选择游戏版本和加载器。
4. **启动并准备 Java。** 回首页选中刚装好的版本，点「启动游戏」。如果启动前检查提示缺少 Java，就点它推荐的下载按钮，例如「一同下载 JDK 21」。也可以提前在「下载 → JDK」安装。AMCL 提供适配鸿蒙的 OpenJDK 8、17、21、25，按实例需要下载，独立于启动器更新。[Java 运行时目录](https://amcl.lovedhy.cn/runtimes)

## 模组、整合包与操控

- **搭配自己的模组。** 可以安装 Fabric、Forge 或 NeoForge，再从 Modrinth、CurseForge 浏览匹配的模组、光影和资源包。已有整合包也可以导入为游戏实例，之后单独管理其中的模组和配置。
- **在触屏上安排按键。** 手机和平板可以编辑虚拟按键布局，调整摇杆、视角和按键组，也可以导入其他玩家分享的方案。通用包在鸿蒙电脑上提供键鼠交互。[按键方案与导入说明](https://amcl.lovedhy.cn/docs/controls-market)
- **查自己的组合能否运行。** 游戏版本、Java、加载器、模组和图形后端都会影响结果。指南列出了在具体设备上完成建档和读档的组合，也说明了启动检查失败、进世界黑屏或闪退时该看哪一次日志。[兼容性与故障反馈指南](docs/compatibility-and-feedback.md)

## 源码与贡献

启动器界面使用 ArkTS 和 ArkUI。启动游戏时，AMCL 准备游戏及依赖并创建 JVM，Java 启动层加载 Minecraft。窗口和输入通过 GLFW 或 SDL 等适配接入鸿蒙，图形层按设备和游戏选择后端，游戏声音通过 OpenAL Soft 接入 OHAudio。[应用架构](MyApplication/docs/architecture.md)

公开应用工程位于 `MyApplication/`。维护者随版本发布同步源码和构建输入，每次快照的应用版本及来源提交可在清单中核对。欢迎提交复现步骤、文档改进和代码修复。[快照清单](MyApplication/SOURCE_SNAPSHOT.json) · [从源码构建](MyApplication/docs/BUILD_SNAPSHOT.md) · [贡献指南](CONTRIBUTING.md) · [GitHub Issues](https://github.com/LZZLHY/amcl/issues)

AMCL 自有代码采用 GPL-3.0-only，第三方组件保留各自的许可与版权。AMCL 与 Mojang、Microsoft、网易及华为无关联或背书。[许可证](LICENSE) · [第三方来源与许可](MyApplication/docs/CREDITS.md) · [NOTICE](MyApplication/NOTICE)

本 README 由 AI 编写。
