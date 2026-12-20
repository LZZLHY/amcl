# AMCL Launcher · Microsoft sign-in and Java Edition ownership

> This review covers only this public source branch. It does not describe, approve or certify separately built installers. Their sign-in features and registration may differ.

[简体中文](account-review.zh-CN.md) · **English** · [AMCL website](https://amcl.lovedhy.cn/) · [Privacy](https://amcl.lovedhy.cn/privacy)

**Source under review, 17 December 2026.** AMCL is an independent, third-party launcher for HarmonyOS NEXT. It is not an official Minecraft product. Mojang and Microsoft have not approved it and are not affiliated with it.

This branch contains the replacement client. **No installer has been published from this branch.** The [1.0.8 release](https://github.com/LZZLHY/amcl/releases/tag/v1.0.8) uses the previous registration and still has offline profiles, third-party authentication and local cape support. Its download and source snapshot remain available for release history. Those paths have been removed from this candidate. Its new client is awaiting API access and cannot be used as evidence of a successful live sign-in.

## How to review this client

Application name **AMCL Launcher** · [Client ID](../MyApplication/commons/src/main/ets/common/Constants.ets#L202) `51d114e8-f13f-4442-a4d0-f6b8a15dbd3b`

| Check | Implementation and expected result |
| --- | --- |
| Sign-in | The [account screen](../MyApplication/entry/src/main/ets/components/AddAccountSheet.ets) shows a one-time code and the Microsoft URL. The player signs in on Microsoft's site in a separate browser. The [device flow](../MyApplication/account/src/main/ets/microsoft/MicrosoftOAuth.ets) checks the URL, handles expiry, denial, cancellation and polling delays. AMCL does not ask for a Microsoft password. |
| Ownership and identity | [Sign-in](../MyApplication/account/src/main/ets/MicrosoftAccount.ets#L522) uses Xbox Live and XSTS to obtain a Minecraft token. [License and profile checks](../MyApplication/account/src/main/ets/microsoft/MinecraftProfileApi.ets) require a Java play entitlement (`game_minecraft`) and a valid Java profile. An empty list, Bedrock-only entitlement, subscription name alone or unavailable service cannot authorize play. |
| Before gameplay | The [account manager](../MyApplication/account/src/main/ets/AccountManager.ets) requires an explicitly selected Microsoft player. Every [new game](../MyApplication/entry/src/main/ets/pages/McGamePage.ets#L2506) requires online verification, including single-player and connections to servers that do not verify players themselves. A [one-use check before JVM dispatch](../MyApplication/entry/src/main/ets/pages/McGamePage.ets#L2708) rejects expired or superseded authorization. [Isolated launch](../MyApplication/entry/src/main/ets/runtime/DesktopLaunchSnapshot.ets#L51) also verifies the selected account before handoff. |
| No alternate sign-in | No local username fallback, third-party identity provider or bundled authentication injector. The [launch builder](../MyApplication/launch/src/main/ets/LaunchProfileBuilder.ets#L176) rejects known authentication overrides and conflicting player arguments. The QA and [assistant action catalog](../MyApplication/config/launcher-skill/account-layout.json) expose only Microsoft sign-in. |
| Capes | The [cape operation](../MyApplication/account/src/main/ets/MicrosoftAccount.ets#L389) checks the selected cape against the current player's live official profile. The [texture loader](../MyApplication/entry/src/main/ets/components/AccountTextureLoader.ets) limits previews to official texture URLs. No local cape import, third-party cape service, or cape trading. |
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

These checks cover sign-in, refusal paths, responses arriving after cancellation, entitlement and player mismatches, legacy records, official capes and launcher inputs. The device authorization and license responses in the tests are fixtures. Live Minecraft Services access still requires approval. The original `SOURCE_SNAPSHOT.json` identifies the released baseline only. For this source review, use the Git commit and the tests above. No update feed or binary is being released.
