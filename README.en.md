<div align="center">
  <img src="./assets/agc-icon-216.png" width="112" height="112" alt="AMCL icon">
  <h1>AMCL Launcher</h1>
  <p>Run Minecraft: Java Edition on HarmonyOS NEXT</p>
  <p><a href="README.md" lang="zh-CN">简体中文</a> · <strong>English</strong></p>
  <p><a href="https://amcl.lovedhy.cn/download">Download AMCL</a> · <a href="https://github.com/LZZLHY/amcl/releases/latest">Stable release on GitHub</a> · <a href="https://amcl.lovedhy.cn/docs/getting-started-en">Quick start</a> · <a href="docs/en/compatibility-and-feedback.md">Compatibility and troubleshooting</a></p>
</div>

AMCL is an independent third-party Minecraft: Java Edition launcher for HarmonyOS NEXT phones, tablets and computers. It prepares the game, mods, saves and input configuration on the device using OpenJDK.

**AMCL Launcher is an independent third-party project. It is not an official Minecraft product and is not affiliated with Mojang, Microsoft, Xbox, NetEase or Huawei.**

## Sign-in options in the public source and installer

**[AMCL 1.0.10](https://github.com/LZZLHY/amcl/releases/tag/v1.0.10)** fixes frames jumping back, incomplete redraws and some touch issues after resuming 26.4.1 with system OpenGL. It also adds an installer for HarmonyOS computers. [Full changelog](https://amcl.lovedhy.cn/changelog/v1.0.10)

- **Phones, tablets and existing sideload installations** use the universal HAP. The in-app updater in 1.0.9 may fail. Sideload the HAP manually with the same signing identity and keep the existing installation.
- **First-time installations on a HarmonyOS computer** can use the signed desktop APP. Open it and follow the system prompts. If you already have a self-signed HAP, continue to update it using your original method.

Official packages retain offline profiles, third-party skin server accounts and local appearances. Microsoft accounts use device authorization under **Axe Launcher** and existing Microsoft players need to sign in again. The [public source snapshot](MyApplication/SOURCE_SNAPSHOT.json) supports Microsoft sign-in only. It uses a separate **AMCL Launcher** registration and checks Java Edition entitlement and the player profile online before a new game starts.

The [Microsoft sign-in review](docs/account-review.md) and [Chinese review guide](docs/account-review.zh-CN.md) cover the public source only.

See the [build instructions](docs/en/build.md) before compiling the public project. The source commit in its manifest identifies the Microsoft-only export source.

Back up worlds before changing game accounts. A different player UUID can affect inventory, location and server progress. Never share passwords, sign-in codes, tokens or complete authorization links.

## Installation and first launch

**You can install AMCL using only a HarmonyOS phone or tablet.** Follow the [illustrated DSHM and haplink guide](https://amcl.lovedhy.cn/docs/install-haplink-en) to connect wireless debugging on the device. You can sign manually or use DeepSeek. The guide includes a prompt for first-time setup.

With [haplink](https://github.com/LZZLHY/haplink) 0.13.0 or later enabled, go to DSHM Settings → haplink → DeepSeek. Keep the default AMCL repository and tap 打开聊天 (Open chat). Review the draft and tap Send. If the device asks you to trust HapLink, confirm that you initiated the request, tap 信任 once and wait for the response.

1. **Install the launcher.** Get the unsigned universal sideload `.hap` from the [download page](https://amcl.lovedhy.cn/download) or [latest GitHub release](https://github.com/LZZLHY/amcl/releases/latest). You can also fetch the latest AMCL release directly in haplink. Verify the repository `LZZLHY/amcl` and package ID `com.amcl.launcher`. For Windows and a USB cable, see the [HoKit guide](https://amcl.lovedhy.cn/docs/install-hokit-en). [All releases and previews](https://github.com/LZZLHY/amcl/releases)
2. **Choose a game account.** Sign in with a Microsoft account that owns Minecraft: Java Edition.
3. **Download Minecraft.** Open Downloads → Versions (下载 → 版本), choose a Minecraft release and leave the loader set to Vanilla (原版) for your first run. Tap Start download (开始下载). When adding mods later, choose the game version and loader that the mods require.
4. **Start the game.** Select the installed version on the home screen and tap Launch game (启动游戏). If the pre-launch check asks for Java, use the download button it offers, such as 一同下载 JDK 21. You can also install a runtime in advance under Downloads → JDK (下载 → JDK). AMCL offers HarmonyOS builds of OpenJDK 8, 17, 21 and 25. Download the one your instance needs. Runtimes update independently of the launcher. [Java runtime catalog](https://amcl.lovedhy.cn/runtimes)

## Mods, modpacks and controls

- **Build a modded instance.** Install Fabric, Forge or NeoForge and browse Modrinth or CurseForge for compatible mods, shaders and resource packs. You can also import an existing modpack as a game instance and manage its mods and configuration.
- **Set up touch controls.** On phones and tablets, edit virtual buttons, the joystick, camera controls and button groups, or import another player's layout. The universal package also supports keyboard and mouse controls on HarmonyOS computers. [Control layouts and import instructions (Chinese)](https://amcl.lovedhy.cn/docs/controls-market)
- **Check a particular combination.** Compatibility depends on the device, Java version, mod loader, mods and graphics backend. The guide lists combinations tested through saving and reopening a world, and shows how to find the right log for a failed launch, a black screen or a crash. [Compatibility and troubleshooting](docs/en/compatibility-and-feedback.md)

## Source and contributions

The launcher interface uses ArkTS and ArkUI. AMCL prepares the game and its dependencies, starts the JVM and loads Minecraft through its Java launch layer. GLFW and SDL adapters connect windowing and input to HarmonyOS. The graphics backend depends on the device and the game, and OpenAL Soft routes game audio to OHAudio. [Application architecture](docs/en/architecture.md)

The public application project lives in `MyApplication/`. Maintainers publish a source snapshot and its build inputs with each release. The snapshot manifest identifies the application version and the original source commit. Reproduction steps, documentation improvements and code fixes are welcome. [Snapshot manifest](MyApplication/SOURCE_SNAPSHOT.json) · [Build from source](docs/en/build.md) · [Contributing](CONTRIBUTING.en.md) · [GitHub Issues](https://github.com/LZZLHY/amcl/issues)

AMCL's own code is licensed under GPL-3.0-only. Third-party components retain their respective licenses and copyrights. AMCL is an independent project with no affiliation with or endorsement by Mojang, Microsoft, NetEase or Huawei. [License](LICENSE) · [Third-party sources and licenses](docs/en/credits.md) · [Notices](MyApplication/NOTICE)

This README was written with AI.
