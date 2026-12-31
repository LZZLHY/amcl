# AMCL Launcher · Microsoft sign-in and Java Edition ownership

> This review covers only this public source branch. It does not describe, approve or certify separately built installers. Their sign-in features and registration may differ.

[简体中文](account-review.zh-CN.md) · **English** · [AMCL website](https://amcl.lovedhy.cn/) · [Privacy](https://amcl.lovedhy.cn/privacy)

**1.0.10 public source** AMCL is an independent, third-party launcher for HarmonyOS NEXT. It is not an official Minecraft product. Mojang and Microsoft have not approved it and are not affiliated with it.

The [official 1.0.9 sideload package](https://github.com/LZZLHY/amcl/releases/tag/v1.0.9) supports offline profiles, third-party accounts and local appearances. The [public 1.0.9 source](https://github.com/LZZLHY/amcl/tree/v1.0.9) already uses Microsoft sign-in exclusively. This version retains the separate AMCL Launcher registration and adds checks for the selected player and the authorization result immediately before launch.

## How to review this client

Application name **AMCL Launcher** · [Client ID](../MyApplication/commons/src/main/ets/common/Constants.ets#L206) `51d114e8-f13f-4442-a4d0-f6b8a15dbd3b`

| Check | Implementation and expected result |
| --- | --- |
| Sign-in | The [account screen](../MyApplication/entry/src/main/ets/components/AddAccountSheet.ets) shows a one-time code and the Microsoft URL. The player signs in on Microsoft's site in a separate browser. The [device flow](../MyApplication/account/src/main/ets/microsoft/MicrosoftOAuth.ets) checks the URL, handles expiry, denial, cancellation and polling delays. AMCL does not ask for a Microsoft password. |
| Ownership and identity | [Sign-in](../MyApplication/account/src/main/ets/MicrosoftAccount.ets#L549) uses Xbox Live and XSTS to obtain a Minecraft token. [License and profile checks](../MyApplication/account/src/main/ets/microsoft/MinecraftProfileApi.ets) require a Java play entitlement (`game_minecraft`) and a valid Java profile. An empty list, Bedrock-only entitlement, subscription name alone or unavailable service cannot authorize play. |
| Before gameplay | The [account manager](../MyApplication/account/src/main/ets/AccountManager.ets) requires an explicitly selected Microsoft player. Every [new game](../MyApplication/entry/src/main/ets/pages/McGamePage.ets#L2536) requires online verification, including single-player and connections to servers that do not verify players themselves. A [one-use check before JVM dispatch](../MyApplication/entry/src/main/ets/pages/McGamePage.ets#L2732) rejects a changed player, an expired result or a result already used for another launch. [Isolated launch](../MyApplication/entry/src/main/ets/runtime/DesktopLaunchSnapshot.ets#L83) confirms that the same account is still present and selected and that its player UUID has not changed before handoff. |
| No alternate sign-in | No local username fallback, third-party identity provider or bundled authentication injector. The [launch builder](../MyApplication/launch/src/main/ets/LaunchProfileBuilder.ets#L184) rejects known authentication overrides and conflicting player arguments. The QA and [assistant action catalog](../MyApplication/config/launcher-skill/account-layout.json) expose only Microsoft sign-in. |
| Capes | The [cape operation](../MyApplication/account/src/main/ets/MicrosoftAccount.ets#L416) checks the selected cape against the current player's live official profile. The [texture loader](../MyApplication/entry/src/main/ets/components/AccountTextureLoader.ets) limits previews to official texture URLs. No local cape import, third-party cape service, or cape trading. |
| Existing players | [Account storage](../MyApplication/account/src/main/ets/AccountStorage.ets) uses HarmonyOS HUKS. Old credentials cannot be refreshed under a different client ID. Old files and worlds stay on the device. Players must sign in again. Back up worlds before changing identities because player inventories and positions can depend on the UUID. |

## Reproduce the checks

With Node.js 22 and TypeScript available to the [host test loader](../MyApplication/scripts/lib/ets-compiler.mjs), run these commands from the repository root. They use simulated service responses and do not require a player account.

```sh
cd MyApplication
node scripts/test-msa-ownership.mjs
node scripts/test-msa-arkts.mjs
node scripts/test-account-activity-summary.mjs
node scripts/test-appearance-library.mjs
node scripts/test-offline-appearance-runtime.mjs
node scripts/test-offline-appearance-real-authlib.mjs
node qa/device/test-accounts.mjs
node scripts/generate-launcher-skill.mjs --check
```

These checks cover sign-in, refusal paths, responses arriving after cancellation, entitlement and player mismatches, legacy records, official capes and launcher inputs. The device authorization and license responses in the tests are fixtures. The checks do not establish permission to access Minecraft Services or a successful live sign-in. Record both the [export manifest](../MyApplication/SOURCE_SNAPSHOT.json) and the Git commit of this public checkout. The bundled release notes describe official packages. The Axe Launcher registration mentioned there is separate from the AMCL Launcher registration in this source.
