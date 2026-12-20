# AMCL Launcher · 微软登录与 Java 版许可核验

> 本说明仅供核对公开分支源码。另行构建的安装包可能采用不同的登录方式及客户端注册，不能依据本说明认定其通过审核或具备同样的功能。

**简体中文** · [English](account-review.md) · [AMCL 官网](https://amcl.lovedhy.cn/) · [隐私政策](https://amcl.lovedhy.cn/privacy)

**2026 年 12 月 17 日，源码审查版。** AMCL 是面向 HarmonyOS NEXT 的独立第三方启动器，未经 Mojang 或 Microsoft 批准，与其无关联。本分支尚未发布安装包，新的客户端 ID 尚未获得 Minecraft 游戏服务访问许可。

[已发布的 1.0.8](https://github.com/LZZLHY/amcl/releases/tag/v1.0.8) 使用旧客户端，仍有离线身份、第三方账户和本地披风功能。下表说明本分支已经实现的变化。旧版发布记录和安装包没有改写。

| 玩家操作 | 当前分支的实际行为 |
| --- | --- |
| 添加账户 | [登录面板](../MyApplication/entry/src/main/ets/components/AddAccountSheet.ets)显示一次性登录码和微软官方网址。确认由自己发起后，在浏览器里的微软页面输入登录码。不要分享登录码或把密码交给启动器。[设备授权处理](../MyApplication/account/src/main/ets/microsoft/MicrosoftOAuth.ets) |
| 启动游戏 | [Minecraft 服务](../MyApplication/account/src/main/ets/microsoft/MinecraftProfileApi.ets)必须返回 Java 版游戏资格和有效档案。[账户管理](../MyApplication/account/src/main/ets/AccountManager.ets)只接受明确选中的微软身份。单人和多人都要联网验证，网络失败、身份变化、许可不符时不能启动。 |
| 使用电脑或独立进程 | [父进程](../MyApplication/entry/src/main/ets/runtime/DesktopLaunchSnapshot.ets#L51)先核对选中身份，[游戏进程](../MyApplication/entry/src/main/ets/pages/McGamePage.ets#L2506)在派发前再次确认。旧的默认玩家、第三方认证和认证代理已移除。 |
| 使用披风 | 仅可查看和操作[微软玩家官方档案中的披风](../MyApplication/account/src/main/ets/MicrosoftAccount.ets#L389)。不再提供自定义披风导入或第三方披风。 |
| 从旧版升级 | 游戏、存档和旧账号记录原位保留。旧凭据不能用于新应用，请重新授权。不同玩家 UUID 可能对应不同的背包、经验和位置，换号前请先备份世界。 |

[客户端 ID 与服务地址](../MyApplication/commons/src/main/ets/common/Constants.ets#L202) · [验证命令和证据范围](account-review.md#reproduce-the-checks)

本分支基于公开发行版源码做定向修改。沿用的 SOURCE_SNAPSHOT.json 说明发行基线，本次修改以本分支的 Git 提交为准。宿主验证使用模拟的服务响应，未用新 ID 验证真实玩家登录。
