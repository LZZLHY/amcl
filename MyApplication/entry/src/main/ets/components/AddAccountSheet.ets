/** 微软设备授权面板。只显示本次微软提供的验证码，绝不读取用户密码、Cookie 或浏览器页面。 */
import { ImmersiveTitleScaffold } from './ImmersiveTitleScaffold';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { pasteboard } from '@kit.BasicServicesKit';
import { AppIconName, ThemeColors, DistributionPolicy, MSA_DISPLAY_NAME } from 'commons';
import { getTaskActivityOwner, reserveTaskActivityId, ActivityCategory, ActivityStatus } from 'feature_core';
import { getAccountManager, MicrosoftAccount, completeMicrosoftLogin, MicrosoftOAuth, RealHttpClient,
  OAuthError, MinecraftAuthError, MicrosoftLoginTarget, AccountError } from 'account';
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
  // 仅用户刚点过“重新登录”时直接请求设备码。来自动作目录的请求仍由同一登录操作接管。
  loginTarget?: MicrosoftLoginTarget;
  startOnOpen: boolean = false;
  @State private remaining_: number = 0;
  @State private copied_: boolean = false;
  @State private copying_: boolean = false;
  @State private opening_: boolean = false;
  @State private codeExpired_: boolean = false;
  @State private contentWidth_: number = 0;
  @State private compactHeight_: boolean = false;
  private expires_: number = 0;
  private clock_: number = -1;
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
    if (this.startOnOpen) {
      const generation = this.epoch_;
      setTimeout((): void => {
        if (this.live_ && generation === this.epoch_ && !this.busy) this.startMicrosoftLogin();
      }, 0);
    }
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
    this.clearCode_();
    if (!this.saving_) this.cancel_();
  }

  /** 所有入口共用本次登录，退出后主动唤醒等待并废弃在途结果。 */
  private startMicrosoftLogin(): boolean {
    if (this.busy || !this.live_) return false;
    this.busy = true;
    this.codeExpired_ = false;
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
    this.clearCode_();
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
      const tokens = await oauth.authorizeDevice((address: string, code: string, expiresAt: number): void => {
        if (!active()) return;
        this.expires_ = expiresAt;
        this.address = address;
        this.userCode = code;
        this.statusMsg = '授权后返回 AMCL';
        this.tickCode_(epoch);
      }, active, (ms: number): Promise<void> => this.delay_(ms));
      if (!active() || tokens === null) return;
      this.clearCode_();
      this.statusMsg = '正在验证游戏许可和玩家档案…';
      const args = await completeMicrosoftLogin(tokens, util.generateRandomUUID());
      if (!active()) return;
      this.saving_ = true;
      const id = await getAccountManager().acceptMicrosoftLogin(MicrosoftAccount.fromInteractiveLogin(args),
        this.loginTarget, active);
      this.finish_('ready', '已验证游戏许可并保存账号', id);
    } catch (error) {
      if (!active() && !this.saving_) return;
      let message = '未能完成官方登录，请检查网络后重试。';
      // 失败原因只映射为固定文案。姓名、设备码及网络原文不会进入活动历史。
      if (error instanceof AccountError && error.code === 'PLAYER_MISMATCH') {
        message = '登录的不是原玩家，请换回原微软账号。原记录已保留。';
      } else if (error instanceof AccountError && error.code === 'ACCOUNT_CHANGED') {
        message = '账号已变化，请关闭后重新选择。';
      } else if (error instanceof AccountError && error.code === 'DUPLICATE_PLAYER') {
        message = '有多条同玩家记录，请先选中要更新的账号。';
      } else if (error instanceof AccountError && error.code === 'LOGIN_CANCELLED') {
        this.finish_('cancelled', '已取消登录'); return;
      } else if (this.saving_) message = '保存失败，原账号已保留，请重试。';
      else if (error instanceof OAuthError && error.code === 'expired_token') {
        this.codeExpired_ = true; message = '登录码已过期，重新获取即可。';
      }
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

  /** 切号、取消、返回、换码和校验阶段均立即撤下旧码，绝不读取或清空用户原有的剪贴板。 */
  private clearCode_(): void {
    if (this.clock_ >= 0) clearTimeout(this.clock_);
    this.clock_ = -1;
    this.userCode = '';
    this.address = '';
    this.remaining_ = 0;
    this.expires_ = 0;
    this.copied_ = false;
    this.copying_ = false;
    this.opening_ = false;
  }

  private tickCode_(epoch: number): void {
    if (!this.live_ || !this.busy || epoch !== this.epoch_ || !this.userCode) return;
    const left = this.expires_ - Date.now();
    if (left <= 0 || !Number.isFinite(left)) {
      this.epoch_++;
      this.wake_?.();
      this.codeExpired_ = true;
      this.finish_('failed', '登录码已过期，重新获取即可。');
      return;
    }
    this.remaining_ = Math.ceil(left / 1000);
    this.clock_ = setTimeout((): void => { this.tickCode_(epoch); }, Math.min(1000, left));
  }

  private clockText_(): string {
    const seconds = this.remaining_ % 60;
    return Math.floor(this.remaining_ / 60).toString() + ':' + (seconds < 10 ? '0' : '') + seconds.toString();
  }

  /** 仅此页面的本人点按可复制。原样写入，禁止跨设备共享，不向日志、技能或历史暴露实际内容。 */
  private async copyCode_(open: boolean): Promise<void> {
    const epoch = this.epoch_;
    if (!this.live_ || !this.busy || this.copying_ || this.opening_ || !this.userCode || this.saving_) return;
    if (Date.now() >= this.expires_) { this.tickCode_(epoch); return; }
    this.copying_ = true;
    this.errorMsg = '';
    const code = this.userCode;
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, code);
      const property = data.getProperty();
      property.shareOption = pasteboard.ShareOption.LOCALDEVICE;
      data.setProperty(property);
      await pasteboard.getSystemPasteboard().setData(data);
      if (!this.live_ || epoch !== this.epoch_ || this.userCode !== code) return;
      if (Date.now() >= this.expires_) { this.tickCode_(epoch); return; }
      this.copied_ = true;
      if (open) await this.openMicrosoft_();
    } catch (_) {
      if (this.live_ && epoch === this.epoch_ && this.userCode === code) {
        this.copied_ = false;
        this.errorMsg = '复制失败，请在微软页面手动输入上方登录码。';
      }
    } finally {
      if (epoch === this.epoch_) this.copying_ = false;
    }
  }

  /** 只打开微软原始 HTTPS 地址，不携带登录码、令牌或远程消息参数。商店产品保留手动输入。 */
  private async openMicrosoft_(): Promise<void> {
    if (!this.live_ || !this.busy || !this.userCode || !this.address || this.opening_ || DistributionPolicy.isStore() ||
        !/^https:\/\/(www\.)?microsoft\.com\/(link|devicelogin)\/?$/i.test(this.address) ||
        Date.now() >= this.expires_) return;
    const context = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
    if (!context) { this.errorMsg = '请在浏览器中手动打开上方微软网址。'; return; }
    const epoch = this.epoch_;
    this.opening_ = true;
    try {
      await context.startAbility({ action: 'ohos.want.action.viewData', entities: ['entity.system.browsable'], uri: this.address });
    }
    catch (_) {
      if (this.live_ && this.busy && epoch === this.epoch_ && this.userCode) this.errorMsg = '请在浏览器中手动打开上方微软网址。';
    } finally {
      if (epoch === this.epoch_) this.opening_ = false;
    }
  }

  /** 以面板实际可用宽度为准。中号居中窗口和矮横屏给登录码与操作各留一列。 */
  private twoColumns_(): boolean {
    return this.contentWidth_ >= 510 || (this.compactHeight_ && this.contentWidth_ >= 448);
  }

  private loginTitle_(): string {
    if (!this.loginTarget) return '微软登录';
    if (this.userCode && this.compactHeight_ && this.contentWidth_ >= 400) return '重新登录 · ' + this.loginTarget.username;
    return '重新登录';
  }

  build() {
    Column() {
      ImmersiveTitleScaffold({ title: this.loginTitle_(), theme: this.theme, modal: false, showBack: false,
        showClose: true, closeEnabled: !this.saving_, surfaceColor: this.theme.bgSecondary, closeLabel: '关闭微软登录', closeId: 'add-account-close',
        onClose: (): void => { this.requestAccountClose_(); }, content: (): void => { this.LoginContent_(); } })
    }.width('100%').height('100%').backgroundColor(this.theme.bgSecondary)
    .onAreaChange((_old: Area, area: Area): void => {
      this.contentWidth_ = Number(area.width);
      this.compactHeight_ = Number(area.height) < 410;
    })
  }

  @Builder
  private MicrosoftMark_() {
    Column({ space: 2 }) {
      Row({ space: 2 }) {
        Column().width(13).height(13).backgroundColor('#F25022')
        Column().width(13).height(13).backgroundColor('#7FBA00')
      }
      Row({ space: 2 }) {
        Column().width(13).height(13).backgroundColor('#00A4EF')
        Column().width(13).height(13).backgroundColor('#FFB900')
      }
    }.width(44).height(44).justifyContent(FlexAlign.Center).borderRadius(12).backgroundColor('#FFFFFF')
  }

  @Builder
  private TitleBlock_() {
    Row({ space: 12 }) {
      this.MicrosoftMark_()
      Column({ space: 3 }) {
        Text(this.loginTarget ? this.loginTarget.username : 'Microsoft')
          .fontWeight(FontWeight.Bold).fontSize(19).fontColor(this.theme.textPrimary)
          .width('100%').maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text('授权应用 · ' + MSA_DISPLAY_NAME).fontSize(13).fontColor(this.theme.textSecondary)
          .width('100%')
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
    }.width('100%')
  }

  /** 整块登录码均可点，短码单行自适应。异常长的合法码允许换行，复制内容不插入空格。 */
  @Builder
  private CodeBlock_() {
    Button({ type: ButtonType.Normal }) {
      Column({ space: 7 }) {
        Row({ space: 6 }) {
          Text('一次性登录码').fontSize(13).fontColor(this.theme.textSecondary).layoutWeight(1)
          AppIcon({ name: AppIconName.Time, iconSize: 14, color: this.theme.textSecondary })
          Text(this.clockText_()).fontSize(14).fontWeight(FontWeight.Medium)
            .fontColor(this.remaining_ < 60 ? this.theme.warningText : this.theme.textSecondary)
        }.width('100%')
        Text(this.userCode).fontFamily('monospace').fontSize(34).fontWeight(FontWeight.Bold)
          .letterSpacing(1).fontColor(this.theme.textPrimary).width('100%')
          .textAlign(TextAlign.Center).maxLines(this.userCode.length <= 10 && this.contentWidth_ >= 250 ? 1 : 3)
          .minFontSize(15).maxFontSize(34).wordBreak(WordBreak.BREAK_ALL)
        Row({ space: 5 }) {
          AppIcon({ name: this.copied_ ? AppIconName.Check : AppIconName.Copy, iconSize: 16,
            color: this.copied_ ? this.theme.successText : this.theme.actionText })
          Text(this.copied_ ? '已复制，点按可再复制' : '点按复制登录码')
            .fontSize(14).fontColor(this.copied_ ? this.theme.successText : this.theme.actionText)
        }
      }.width('100%').padding({ left: 16, right: 16, top: 13, bottom: 13 })
    }.width('100%').padding(0).backgroundColor(this.theme.primaryLight).borderRadius(18)
      .id('msa-copy-code').enabled(!this.copying_ && !this.opening_)
      .accessibilityText(this.copied_ ? '已复制，再次复制登录码' : '复制登录码')
      .onClick((): void => { this.copyCode_(false); })
  }

  @Builder
  private CodeActions_() {
    Column({ space: 10 }) {
      if (!DistributionPolicy.isStore()) {
        Button() {
          Text(this.copied_ ? '打开微软登录页' : '复制并打开微软登录页')
            .fontSize(16).fontWeight(FontWeight.Medium).fontColor(this.theme.textOnPrimary)
            .maxLines(1).minFontSize(13).maxFontSize(16).textAlign(TextAlign.Center)
        }.width('100%').height(48).padding({ left: 10, right: 10 })
          .backgroundColor(this.theme.actionPrimary)
          .enabled(!this.copying_ && !this.opening_).id('msa-copy-open')
          .onClick((): void => { if (this.copied_) this.openMicrosoft_(); else this.copyCode_(true); })
      }
      Text(this.address).fontSize(14).fontColor(this.theme.actionText).width('100%')
        .textAlign(TextAlign.Center).copyOption(CopyOptions.LocalDevice)
        .onClick((): void => { this.openMicrosoft_(); })
      Text('请核对 ' + MSA_DISPLAY_NAME + '，勿分享登录码。')
        .fontSize(13).fontColor(this.theme.textSecondary).width('100%').textAlign(TextAlign.Center)
    }.width('100%')
  }

  @Builder
  private LoginContent_() {
    Scroll() {
      Column({ space: 15 }) {
        if (!this.compactHeight_ || !this.userCode.length) {
          this.TitleBlock_()
        }
        if (this.userCode.length > 0) {
          if (this.twoColumns_()) {
            Row({ space: 18 }) {
              Column() { this.CodeBlock_() }.layoutWeight(1)
              Column() { this.CodeActions_() }.layoutWeight(1)
            }.width('100%').alignItems(VerticalAlign.Center)
          } else {
            this.CodeBlock_()
            this.CodeActions_()
          }
        } else if (!this.busy) {
          Text(this.loginTarget ? '使用原微软账号，存档和设置会保留。' : '使用拥有 Minecraft Java 版的微软账号。')
            .fontSize(15).fontColor(this.theme.textPrimary).width('100%')
          Button(this.codeExpired_ ? '重新获取登录码' : (this.errorMsg ? '重试' : '获取登录码'))
            .width('100%').height(48).fontSize(16).fontWeight(FontWeight.Medium)
            .backgroundColor(this.theme.actionPrimary).fontColor(this.theme.textOnPrimary)
            .onClick((): void => { this.startMicrosoftLogin(); }).id('msa-get-code')
        }
        if (this.errorMsg.length > 0) {
          Text(this.errorMsg).fontSize(14).fontColor(this.theme.warningText).width('100%')
        }
        if (this.busy) {
          Row({ space: 8 }) {
            LoadingProgress().width(18).height(18).color(this.theme.actionText)
            Text(this.statusMsg).fontSize(14).fontColor(this.theme.textSecondary).layoutWeight(1)
            if (!this.saving_) {
              Button('取消').height(44).constraintSize({ minWidth: 64 }).fontSize(14).fontColor(this.theme.textPrimary)
                .backgroundColor(this.theme.bgCard).onClick((): void => { this.cancel_(); }).id('msa-cancel')
            }
          }.width('100%')
        }
        if (!this.busy) {
          Text('AMCL 为独立第三方启动器，未经 Mojang 或 Microsoft 批准。')
            .fontSize(12).fontColor(this.theme.textHint).width('100%')
        }
      }.width('100%').constraintSize({ maxWidth: 710 })
        .padding({ left: 18, right: 18, top: this.compactHeight_ ? 6 : 16, bottom: 16 + this.bottomSafeHeight })
    }.layoutWeight(1).width('100%').align(Alignment.Top)
  }
}
