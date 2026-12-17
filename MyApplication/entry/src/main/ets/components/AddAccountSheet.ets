/** 微软设备授权面板。只显示本次微软提供的验证码，绝不读取用户密码、Cookie 或浏览器页面。 */
import { ImmersiveTitleScaffold } from './ImmersiveTitleScaffold';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { AppIconName, ThemeColors, DistributionPolicy } from 'commons';
import { getTaskActivityOwner, reserveTaskActivityId, ActivityCategory, ActivityStatus } from 'feature_core';
import { getAccountManager, MicrosoftAccount, completeMicrosoftLogin, MicrosoftOAuth, RealHttpClient,
  OAuthError, MinecraftAuthError } from 'account';
import { AddAccountActions } from '../runtime/AccountSheetActions';
import { LauncherSkillBus, SkillFields } from '../launcherskill/LauncherSkillBus';
import { AppIcon } from './AppIcon';

@Component
export struct AddAccountSheet {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop bottomSafeHeight: number = 0;
  onSuccess: () => void = () => {};
  onClose: () => void = () => {};
  onActionsReady?: (actions: AddAccountActions) => void;
  onPlayerLoginOutcome?: (ref: string, state: string, accountId: string) => void;
  onPlayerLoginPhase?: (ref: string, phase: string) => void;
  @State private busy: boolean = false;
  @State private address: string = '';
  @State private userCode: string = '';
  @State private statusMsg: string = '';
  @State private errorMsg: string = '';
  private loginIntent_: string = '';
  private epoch_: number = 0;
  private live_: boolean = false;
  @State private saving_: boolean = false;
  private started_: number = 0;
  private wake_: (() => void) | undefined = undefined;

  aboutToAppear(): void {
    this.live_ = true;
    const actions: AddAccountActions = {
      login: async (provider: string): Promise<boolean> => provider === 'microsoft' && this.startMicrosoftLogin()
    };
    this.onActionsReady?.(actions);
    LauncherSkillBus.bind('playerForm', this, async (method: string, args: SkillFields): Promise<SkillFields> => {
      if (method !== 'beginPlayerLogin' || args['provider'] !== 'microsoft' || typeof args['loginRef'] !== 'string') {
        return { 'state': 'unavailable' };
      }
      if (!this.live_ || this.busy || this.loginIntent_) return { 'state': 'busy' };
      this.loginIntent_ = String(args['loginRef']);
      if (!(await actions.login('microsoft'))) { this.loginIntent_ = ''; return { 'state': 'failed' }; }
      this.onPlayerLoginPhase?.(this.loginIntent_, 'webAuthorization');
      return { 'state': 'needsUser' };
    });
  }

  aboutToDisappear(): void {
    LauncherSkillBus.unbind('playerForm', this);
    this.live_ = false;
    if (!this.saving_) this.cancel_();
  }

  /** 所有入口共用本次登录，退出后主动唤醒等待并废弃在途结果。 */
  private startMicrosoftLogin(): boolean {
    if (this.busy || !this.live_) return false;
    this.busy = true;
    this.started_ = reserveTaskActivityId();
    this.errorMsg = '';
    this.statusMsg = '正在向 Microsoft 请求登录码…';
    this.runLogin_(++this.epoch_);
    return true;
  }

  private cancel_(): void {
    if (this.saving_) return;
    this.epoch_++;
    this.wake_?.();
    if (this.busy) this.finish_('cancelled', '已取消登录');
  }

  private requestAccountClose_(): void {
    if (this.saving_) return;
    this.cancel_();
    this.onClose();
  }

  private delay_(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void): void => {
      const timer = setTimeout((): void => { this.wake_ = undefined; resolve(); }, ms);
      this.wake_ = (): void => { clearTimeout(timer); this.wake_ = undefined; resolve(); };
    });
  }

  /** 日志、活动和具名回执均为固定摘要，严禁传递验证地址、授权码或令牌原文。 */
  private finish_(state: string, message: string, id: string = ''): void {
    const ref = this.loginIntent_;
    this.loginIntent_ = '';
    this.statusMsg = '';
    this.userCode = '';
    this.address = '';
    this.busy = false;
    this.saving_ = false;
    this.errorMsg = state === 'failed' ? message : '';
    const status = state === 'ready' ? ActivityStatus.SUCCESS :
      (state === 'cancelled' ? ActivityStatus.ABORTED : ActivityStatus.FAILED);
    getTaskActivityOwner().recordSummary(ActivityCategory.ACCOUNT, '微软账户登录', status, message, this.started_);
    if (ref) this.onPlayerLoginOutcome?.(ref, state, id);
  }

  private async runLogin_(epoch: number): Promise<void> {
    const active = (): boolean => this.live_ && epoch === this.epoch_;
    try {
      const oauth = new MicrosoftOAuth(new RealHttpClient());
      const tokens = await oauth.authorizeDevice((address: string, code: string): void => {
        this.address = address;
        this.userCode = code;
        this.statusMsg = '等待你在微软页面完成授权…';
      }, active, (ms: number): Promise<void> => this.delay_(ms));
      if (!active() || tokens === null) return;
      this.userCode = '';
      this.address = '';
      this.statusMsg = '正在验证 Xbox 身份、Java 版许可和玩家档案…';
      const args = await completeMicrosoftLogin(tokens, util.generateRandomUUID());
      if (!active()) return;
      this.saving_ = true;
      await getAccountManager().acceptMicrosoftLogin(MicrosoftAccount.fromInteractiveLogin(args));
      this.finish_('ready', '已验证 Java 版许可并保存账户', args.id);
    } catch (error) {
      if (!active() && !this.saving_) return;
      let message = '未能完成官方登录，请检查网络后重试。';
      if (this.saving_) message = '正版验证已完成，但设备保存失败，请重试。';
      else if (error instanceof OAuthError && error.code === 'expired_token') message = '登录码已过期，请重新获取。';
      else if (error instanceof OAuthError && error.code === 'access_denied') message = '你已拒绝本次授权。';
      else if (error instanceof MinecraftAuthError) {
        if (error.stage === 'license' && error.code === 'not_premium') message = '此账户没有有效的 Minecraft Java 版游戏许可。';
        else if (error.stage === 'profile' && error.httpStatus === 404) message = '请在 Minecraft 官网确认 Java 版玩家档案。';
        else if (error.stage === 'bearer' && error.httpStatus === 403) message = 'Minecraft 服务拒绝了登录请求，请确认应用接入状态。';
        else message = '无法验证 Minecraft 游戏许可或档案，请稍后重试。';
      }
      this.finish_('failed', message);
      return;
    }
    if (this.live_) this.onSuccess();
  }

  /** 不将登录码拼入地址。仅允许打开授权接口校验过的微软 HTTPS 页面。 */
  private async openMicrosoft_(): Promise<void> {
    const context = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
    if (!context || !this.address || DistributionPolicy.isStore()) return;
    const epoch = this.epoch_;
    try { await context.startAbility({ action: 'ohos.want.action.viewData', uri: this.address }); }
    catch (_) {
      if (this.live_ && this.busy && epoch === this.epoch_) this.errorMsg = '请在浏览器中手动打开上方微软网址。';
    }
  }

  build() {
    Column() {
      ImmersiveTitleScaffold({ title: '登录微软账户', theme: this.theme, modal: false, showBack: false,
        showClose: true, closeEnabled: !this.saving_, surfaceColor: this.theme.bgSecondary, closeLabel: '关闭添加账户', closeId: 'add-account-close',
        onClose: (): void => { this.requestAccountClose_(); }, content: (): void => { this.LoginContent_(); } })
    }.width('100%').height('100%').backgroundColor(this.theme.bgSecondary)
  }

  @Builder
  private LoginContent_() {
    Scroll() {
      Column({ space: 18 }) {
        if (!this.busy) {
          this.MicrosoftHero()
          Text('启动游戏前需联网验证 Java 版游戏许可。旧版用户请重新授权，原存档和旧账户数据保留在设备上。')
            .fontSize(15).fontColor(this.theme.textSecondary).width('100%')
        } else {
          if (this.userCode.length > 0) {
            Column({ space: 12 }) {
              Text('在微软官网输入登录码').fontSize(18).fontWeight(FontWeight.Medium).fontColor(this.theme.textPrimary)
              Text(this.address).fontSize(15).fontColor(this.theme.actionText)
              Text(this.userCode).fontSize(30).fontWeight(FontWeight.Bold).fontColor(this.theme.textPrimary)
              Text('仅在你主动发起登录时使用，核对应用为 AMCL Launcher。请勿分享登录码或在其他网站输入。')
                .fontSize(14).fontColor(this.theme.textSecondary).width('100%')
              if (!DistributionPolicy.isStore()) {
                Button('在浏览器中打开微软登录页').width('100%').height(46)
                  .backgroundColor(this.theme.actionPrimary).fontColor(this.theme.textOnPrimary)
                  .onClick((): void => { this.openMicrosoft_(); })
              }
            }.width('100%').padding(18).borderRadius(16).backgroundColor(this.theme.bgCard)
          }
          Text(this.statusMsg).fontSize(15).fontColor(this.theme.textSecondary)
          if (!this.saving_) {
            Button('取消登录').backgroundColor(this.theme.bgCard).fontColor(this.theme.actionText)
              .onClick((): void => { this.cancel_(); })
          }
        }
        if (this.errorMsg.length > 0) {
          Text(this.errorMsg).fontSize(15).fontColor(this.theme.warningText).width('100%')
        }
        Text('AMCL 是独立的第三方启动器，未经 Mojang 或 Microsoft 批准，与其无关联。')
          .fontSize(13).fontColor(this.theme.textSecondary).width('100%')
      }.width('100%').padding({ left: 20, right: 20, top: 12, bottom: 24 + this.bottomSafeHeight })
    }.layoutWeight(1).width('100%').align(Alignment.Top)
  }

  @Builder
  MicrosoftHero() {
    Column({ space: 14 }) {
      // 上半：logo + 标题 + 描述
      Row({ space: 12 }) {
        // 4 色微软 logo
        Stack() {
          Column()
            .width(48)
            .height(48)
            .borderRadius(12)
            .backgroundColor('#FFFFFF')
          this.MicrosoftLogo();
        }
        .width(48)
        .height(48)

        Column({ space: 4 }) {
          Row({ space: 8 }) {
            Text('微软正版账户')
              .fontSize(17)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.theme.textPrimary)
            Row() {
              Text('官方授权')
                .fontSize(10)
                .fontWeight(FontWeight.Bold)
                .fontColor(this.theme.actionText)
            }
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .backgroundColor(this.theme.bgElevated)
            .borderRadius(6)
          }
          .alignItems(VerticalAlign.Center)
          Text('在微软官网授权，并验证 Java 版游戏许可')
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.theme.textSecondary)
            .maxLines(2)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // 下半：三个 chip
      Row({ space: 8 }) {
        this.HeroChip(AppIconName.ResourcePack, '皮肤同步');
        this.HeroChip(AppIconName.Shader, '披风');
        this.HeroChip(AppIconName.Game, '联机');
      }
      .width('100%')
    }
    .width('100%')
    .padding(16)
    .borderRadius(16)
    .linearGradient({
      angle: 135,
      colors: [[this.theme.primaryLight, 0.0], [this.theme.bgElevated, 1.0]],
    })
    .shadow({
      radius: 24,
      color: this.theme.cardShadowColor,
      offsetX: 0,
      offsetY: 8,
    })
    .onClick(() => { this.startMicrosoftLogin(); })
  }

  @Builder
  MicrosoftLogo() {
    Stack() {
      // 4x4 网格的 4 色块
      Column().width(10).height(10).backgroundColor('#F25022')
        .position({ x: 13, y: 13 })
      Column().width(10).height(10).backgroundColor('#7FBA00')
        .position({ x: 25, y: 13 })
      Column().width(10).height(10).backgroundColor('#00A4EF')
        .position({ x: 13, y: 25 })
      Column().width(10).height(10).backgroundColor('#FFB900')
        .position({ x: 25, y: 25 })
    }
    .width(48)
    .height(48)
  }

  @Builder
  HeroChip(icon: AppIconName, label: string) {
    Row({ space: 5 }) {
      AppIcon({ name: icon, iconSize: 12, color: this.theme.actionText })
      Text(label)
        .fontSize(11)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.theme.actionText)
    }
    .padding({ left: 10, right: 10, top: 6, bottom: 6 })
    .backgroundColor(this.theme.bgElevated)
    .borderRadius(8)
    .alignItems(VerticalAlign.Center)
  }
}
