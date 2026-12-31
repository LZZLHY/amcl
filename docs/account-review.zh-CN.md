# AMCL Launcher · 微软登录与 Java 版许可核验

> 本说明仅供核对公开分支源码。另行构建的安装包可能采用不同的登录方式及客户端注册，不能依据本说明认定其通过审核或具备同样的功能。

**简体中文** · [English](account-review.md) · [AMCL 官网](https://amcl.lovedhy.cn/) · [隐私政策](https://amcl.lovedhy.cn/privacy)

**1.0.10 公开源码** AMCL 是面向 HarmonyOS NEXT 的独立第三方启动器，未经 Mojang 或 Microsoft 批准，与其无关联。本分支仅支持微软登录，使用独立注册的 AMCL Launcher。本次检查未验证真实账号登录或 Minecraft 服务的访问许可。

[1.0.9 官方侧载包](https://github.com/LZZLHY/amcl/releases/tag/v1.0.9) 支持离线玩家、第三方账号和本地外观。[对应的公开源码](https://github.com/LZZLHY/amcl/tree/v1.0.9) 已只支持微软登录。本版在启动前增加了对所选玩家和授权状态的复核。

| 玩家操作 | 当前分支的实际行为 |
| --- | --- |
| 添加账户 | [登录面板](../MyApplication/entry/src/main/ets/components/AddAccountSheet.ets)显示一次性登录码和微软官方网址。确认由自己发起后，在浏览器里的微软页面输入登录码。不要分享登录码或把密码交给启动器。[设备授权处理](../MyApplication/account/src/main/ets/microsoft/MicrosoftOAuth.ets) |
| 启动游戏 | [Minecraft 服务](../MyApplication/account/src/main/ets/microsoft/MinecraftProfileApi.ets)必须返回 Java 版游戏资格和有效档案。[账户管理](../MyApplication/account/src/main/ets/AccountManager.ets)只接受明确选中的微软身份。单人和多人都要联网验证。游戏启动前会[再次核对玩家身份并用掉本次验证结果](../MyApplication/entry/src/main/ets/pages/McGamePage.ets#L2732)。网络失败、身份变化、许可不符或重复使用验证结果时，启动会中止。 |
| 使用电脑或独立进程 | [父进程](../MyApplication/entry/src/main/ets/runtime/DesktopLaunchSnapshot.ets#L83)在准备完成时确认账号仍然存在、仍被选中且玩家 UUID 未变，[游戏进程](../MyApplication/entry/src/main/ets/pages/McGamePage.ets#L2536)在派发前再次确认。旧的默认玩家、第三方认证和认证代理已移除。 |
| 使用披风 | 仅可查看和操作[微软玩家官方档案中的披风](../MyApplication/account/src/main/ets/MicrosoftAccount.ets#L416)。不再提供自定义披风导入或第三方披风。 |
| 从旧版升级 | 游戏、存档和旧账号记录原位保留。旧凭据不能用于新应用，请重新授权。不同玩家 UUID 可能对应不同的背包、经验和位置，换号前请先备份世界。 |

[客户端 ID 与服务地址](../MyApplication/commons/src/main/ets/common/Constants.ets#L206) · [验证命令和证据范围](account-review.md#reproduce-the-checks)

[导出清单](../MyApplication/SOURCE_SNAPSHOT.json)记录本次微软专用源码的来源。复核时请同时记录公开仓的 Git 提交。宿主测试使用模拟服务响应。包内的更新日志描述官方安装包，其中提到的 Axe Launcher 与本分支使用的微软应用注册不同。
