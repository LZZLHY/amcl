import { applyNativeTheme } from '../components/AppTheme';
import { LauncherSkillBus } from '../launcherskill/LauncherSkillBus';
import { UpdatePackageSelection } from '../launcherskill/UpdatePackageSelection';
import { SettingsSkillData, settingFailure, settingKeys, settingText } from '../launcherskill/SettingsSkillValues';
/**
 * 软件更新的持久入口：选择 App 通道、检查推荐、下载与导入官方原始 HAP。
 * 本页持展示、文件选择和常驻账号入口的可见性；更新任务仍由既有Coordinator执行。
 */
import { common, ConfigurationConstant, Want } from '@kit.AbilityKit';
import { ImmersiveTitleScaffold } from '../components/ImmersiveTitleScaffold';
import { picker } from '@kit.CoreFileKit';
import { AppIconName, DistributionPolicy, ThemeColors, ThemeMode, resolveTheme, resolveIsDark, formatBytes } from 'commons';
import { SettingsGroup, SettingsToggleRow, SettingsValueRow, SettingsDivider, SettingsHint } from '../components/SettingsPrimitives';
import { DeveloperAccountPanel } from '../components/DeveloperAccountPanel';
import { PreferenceManager } from 'feature_system';
import { UpdateChecker, UpdateManifest } from 'update';
import { ProductBuildProfile } from 'entry/ProductBuildProfile';
import { SideloadUpdateService } from '../sideload/SideloadUpdateService';
import { PrivateUpdateTrial } from '../sideload/PrivateUpdateTrial';
import { SideloadUpdatePageParams } from '../sideload/SideloadUpdateViewModel';
import { getDownloadTaskRegistry, TaskCategory } from 'feature_core';

@Entry
@Component
struct SoftwareUpdatePage {
  /** 只虚化卡片背后的页面，系统弹层中的标题、正文和操作保持清晰。 */
  @StorageProp('launcherLandscapeSheetBlur') private landscapeSheetBlur_: number = 0;
  @State private theme: ThemeColors = resolveTheme(ThemeMode.SYSTEM,false);
  @StorageProp('topRectHeight') private topSafe: number = 0;
  @StorageProp('bottomRectHeight') private bottomSafe: number = 0;
  @StorageProp('currentColorMode') @Watch('applyTheme') private colorMode: number = 0;
  /** 同进程主题确认后重建本页快照；不触发业务重载、偏好写入或新的窗口订阅。 */
  @StorageProp('appThemeRevision') @Watch('applyTheme') private appThemeRevision: number = 0;
  @State private channel: string = 'stable';
  @State private checking: boolean = false;
  @State private importing: boolean = false;
  // 只在当前页面存活的输入，不进入偏好、账本、QA 参数或恢复路由。
  @State private trialCode_: string = '';
  @State private trialStatus_: string = '';
  @State private trialBusy_: boolean = false;
  private updateScroll_: Scroller = new Scroller();
  /** 初始操作已由下方按钮表达；仅检查、导入等真实操作产生反馈文字。 */
  @State private status: string = '';
  @State private candidate: UpdateManifest | undefined = undefined;
  @State private pending: boolean = false;
  /** 由系统实际版本名计算，安装开发者版不会把订阅偏好改成第三种通道。 */
  @State private developerInstalled: boolean = !UpdateChecker.automaticAllowed();
  private developerExitRequested: boolean = false;
  private requiredHostProtocol: number = 0;
  private requiredHostProtocols: number[] = [];
  private requirementValid: boolean = true;
  private runtimeIntentId: string | undefined = undefined;
  private context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('uiAbilityContext')!;
  private preferences: PreferenceManager = new PreferenceManager(this.context);
  private generation: number = 0;
  /** 用户选择次序独立于路由/网络代次；隐藏只取消网络投影，不撤销已提交的明确通道选择。 */
  private channelSelectionGeneration: number = 0;
  /** 路由可见性同时交给独立账号入口，页面隐藏时撤销其网页登录和迟到检查。 */
  @State private visible: boolean = true;

  private skillDialog_: boolean = false;
  private recoveryTaskId_: string = '';
  private recoveryActivity_: number = 0;
  private recoveryParent_: number = 0;
  private checkRecoveryOnShow_: boolean = false;
  private skillActive_(): boolean {
    return this.visible && !DistributionPolicy.isStore() && this.requirementValid &&
      AppStorage.get<boolean>('appInForeground') === true;
  }

  /** 仅返回公开的版本身份和阶段；选择器 URI、开发者凭据及服务器响应不随回包外传。 */
  private skillUpdateState_(): SettingsSkillData {
    const installed=UpdateChecker.installedIdentity();
    if (!installed) return {'state':'unknown','reason':'installedVersionUnavailable'};
    try {
      const stored=this.preferences.strictLauncherField('appUpdateChannel');
      if (!this.developerExitRequested && stored !== this.channel) return {'state':'unknown','reason':'channelChanged'};
    } catch (_) { return {'state':'unknown','reason':'channelUnreadable'}; }
    const m = this.candidate;
    return { 'state':'ready', 'current':installed.name,'currentCode':installed.code,
      'currentKind':UpdateChecker.installedKind(installed.name), 'recommendedKind':m?.releaseKind ?? (m ? (m.prerelease?'preview':'stable') : ''),
      'channel':this.channel, 'developer':this.developerInstalled, 'checking':this.checking,
      'recoveryTaskId':this.recoveryTaskId_, 'recoveryActivityId':this.recoveryActivity_, 'recoveryParentId':this.recoveryParent_,
      'importing':this.importing, 'pending':this.pending, 'recommended':m?.versionName ?? '',
      'target':m ? UpdateChecker.targetKey(m,ProductBuildProfile.product) : '',
      'installable':!!m && UpdateChecker.canInstall(m,this.channel,installed) };
  }

  private async updateSkill_(method: string,args: SettingsSkillData): Promise<SettingsSkillData> {
    if (!this.skillActive_()) return settingFailure('notInteractive');
    // 具名入口遵循同一分发策略，不允许后台手动导入未签名 HAP 或进入开发者授权。
    if (DistributionPolicy.isDesktopInstaller() && (method === 'updateAccountAccess' ||
      (method === 'openUpdateSource' && args['source'] !== 'officialReleasePage'))) return settingFailure('sourceUnavailable');
    if (method === 'updateAccountAccess') return LauncherSkillBus.forward(this,'updateAccount',method,args);
    if (method === 'getLauncherUpdate' && settingKeys(args,[])) return this.skillUpdateState_();
    if (method === 'checkLauncherUpdate' || method === 'selectLauncherUpdateChannel' || method === 'installRecommendedUpdate') {
      const state=this.skillUpdateState_();
      if (state['state'] !== 'ready') return state;
    }
    if (this.skillDialog_ || this.checking || this.importing) return settingFailure('busy');
    if (method === 'checkLauncherUpdate' && settingKeys(args,[])) {
      if (this.developerInstalled && !this.developerExitRequested) return settingFailure('selectDeveloperExitChannel');
      await this.check();
      return this.candidate ? this.skillUpdateState_() : settingFailure('recommendationUnavailable');
    }
    if (method === 'selectLauncherUpdateChannel' && settingKeys(args,['channel'])) {
      const channel = settingText(args,'channel');
      if (channel !== 'stable' && channel !== 'preview') return settingFailure('invalidChannel');
      if (this.developerInstalled) this.exitDeveloper(channel);
      else await this.chooseChannel(channel);
      if (!this.visible || channel !== this.channel) return settingFailure('selectionNotCommitted');
      return this.skillUpdateState_();
    }
    if (method === 'openUpdateSource' && settingKeys(args,['source'])) {
      const source = settingText(args,'source');
      // 系统智能体与 QA 最多定位到授权码输入区。不能传码、读取输入或代替本人确认。
      if (source === 'privateTrial') {
        if (!PrivateUpdateTrial.available() || this.runtimeIntentId !== undefined || this.trialBusy_) return settingFailure('sourceUnavailable');
        this.updateScroll_.scrollEdge(Edge.Bottom);
        return { 'state':'needsUser', 'reason':'trialCodeInput' };
      }
      if (source === 'officialReleasePage') {
        return await this.openGithub() ? { 'state':'needsUser', 'reason':'browser' } : settingFailure('browserUnavailable');
      }
      if (source === 'localPackage') {
        return UpdatePackageSelection.begin(this.context.filesDir, (): Promise<SettingsSkillData> => this.importPackage());
      }
      if (source === 'previousAttempt' && this.pending) {
        await this.getUIContext().getRouter().pushUrl({url:'pages/SideloadUpdatePage',params:{autoStart:false}});
        return { 'state':'needsUser', 'reason':'existingUpdate' };
      }
      return settingFailure('sourceUnavailable');
    }
    if (method === 'installRecommendedUpdate' && settingKeys(args,['target'])) {
      const expected = this.candidate;
      if (!expected || !UpdateChecker.canInstall(expected,this.channel) ||
        UpdateChecker.targetKey(expected,ProductBuildProfile.product) !== args['target']) return settingFailure('targetChanged');
      this.skillDialog_ = true;
      try {
        LauncherSkillBus.awaitingUser(method);
        const decision = await this.getUIContext().getPromptAction().showDialog({title:'安装推荐更新？',
          message:'AMCL v'+UpdateChecker.targetLabel(expected)+(DistributionPolicy.isDesktopInstaller() ?
            '，将前往官网下载电脑直装包。下载后请打开 .app 并确认安装。' : '，将进入正常更新流程。'),
          buttons:[{text:'取消',color:this.theme.textSecondary as string},{text:'继续',color:this.theme.actionText as string}]});
        if (decision.index !== 1) return {'state':'cancelled'};
        const checked=this.skillUpdateState_();
        if (checked['state'] !== 'ready') return checked;
        if (!this.skillActive_() || this.candidate !== expected || this.checking || this.importing ||
          checked['installable'] !== true) return settingFailure('targetChanged');
        return await this.startUpdate() ? {'state':'needsUser','reason':DistributionPolicy.isDesktopInstaller()?'browser':'updatePageOpened','target':args['target']} :
          settingFailure('updatePageUnavailable');
      } finally { this.skillDialog_ = false; }
    }
    return settingFailure('invalidArguments');
  }

  aboutToAppear(): void {
    LauncherSkillBus.bindOpener('updateAccount',this,(): boolean => this.skillActive_());
    LauncherSkillBus.bind('softwareUpdate',this,(method: string,args: SettingsSkillData): Promise<SettingsSkillData> =>
      this.updateSkill_(method,args), (): boolean => this.skillActive_());
    this.channel=this.preferences.appUpdateChannel;this.applyTheme();
    const routeParams=this.getUIContext().getRouter().getParams();
    const params=routeParams as SideloadUpdatePageParams;
    this.bindRecoverySource_(routeParams as Record<string,Object> | undefined);
    this.runtimeIntentId=params?.runtimeIntentId;
    const required=params?.requiredHostProtocol;
    this.requiredHostProtocol=typeof required==='number' && Number.isInteger(required) && required>0 && required<=999 ? required : 0;
    const requirements=params?.requiredHostProtocols ?? (this.requiredHostProtocol>0 ? [this.requiredHostProtocol] : []);
    this.requirementValid=Array.isArray(requirements) && requirements.length<=8 && requirements.every((value: number,index: number): boolean =>
      Number.isInteger(value) && value>0 && value<=999 && requirements.indexOf(value)===index);
    if(this.requirementValid && this.requiredHostProtocol>0 && requirements.indexOf(this.requiredHostProtocol)<0)this.requirementValid=false;
    if(this.runtimeIntentId!==undefined && (typeof this.runtimeIntentId!=='string'||!new RegExp('^[0-9a-f]{32}$').test(this.runtimeIntentId)))this.requirementValid=false;
    this.requiredHostProtocols=this.requirementValid ? requirements.slice() : [];
    if(!this.requirementValid)this.status='JDK 更新要求无效，请返回运行时页重新选择。';
    if(this.requirementValid && this.requiredHostProtocols.length>0)this.status='所选 JDK 需要先更新 AMCL；将核对目标应用的兼容性。';
  }
  /** 重查沿用完整的通道与安装资格判断。原失败下载仅提供归属信息，不会自动安装或重试旧包。 */
  private bindRecoverySource_(params: Record<string,Object> | undefined): void {
    if (!DistributionPolicy.allowSideloadUpdates() || !params || typeof params['recoveryTaskId'] !== 'string') return;
    const owner = getDownloadTaskRegistry().getAdapter(params['recoveryTaskId'] as string);
    if (!owner || owner.view.category !== TaskCategory.APP_UPDATE || !owner.view.canRecoverExternally ||
      owner.view.startedAtMs !== params['recoveryActivityId'] || owner.view.parentActivityId !== params['recoveryParentId']) return;
    this.recoveryTaskId_ = owner.view.id; this.recoveryActivity_ = owner.view.startedAtMs; this.recoveryParent_ = owner.view.parentActivityId;
    this.checkRecoveryOnShow_ = true;
  }
  onPageShow(): void {
    this.applyTheme(); this.visible=true; this.developerInstalled=!UpdateChecker.automaticAllowed(); this.syncConfirmedChannel();
    this.pending=DistributionPolicy.allowSideloadUpdates() && SideloadUpdateService.get(this.context).needsAttention();
    if (this.checkRecoveryOnShow_) { this.checkRecoveryOnShow_=false; this.check(); }
  }
  onPageHide(): void {this.trialCode_='';this.visible=false;this.generation++;this.checking=false;}
  aboutToDisappear(): void {LauncherSkillBus.unbindOpener('updateAccount',this);LauncherSkillBus.unbind('softwareUpdate',this);this.visible=false;this.generation++;}
  private applyTheme(): void {
    const mode=this.preferences.themeMode;
    this.theme=resolveTheme(mode,resolveIsDark(mode,this.colorMode===ConfigurationConstant.ColorMode.COLOR_MODE_DARK),this.preferences.themeAccent);
    applyNativeTheme(this.theme);
  }
  /** 路由返回投影已确认偏好；开发版明确退出的临时目标仍由本页持有，直到原安装完成。 */
  private syncConfirmedChannel(): void {
    if(this.developerInstalled&&this.developerExitRequested)return;
    const confirmed=this.preferences.appUpdateChannel;
    if(this.channel!==confirmed){this.channel=confirmed;this.candidate=undefined;}
  }
  /** 点击切换只改变后续订阅，不撤销正在执行的事务，也不触发降级。 */
  private async chooseChannel(value: string): Promise<void> {
    // 重新点当前通道也是明确的后来选择，须推进代次，防旧完成步骤随后改回另一个订阅。
    if(DistributionPolicy.isStore() || this.importing) return;
    const generation=++this.generation,selection=++this.channelSelectionGeneration;this.candidate=undefined;this.checking=true;
    try {await this.preferences.selectAppUpdateChannel(value);if(selection!==this.channelSelectionGeneration)return;
      this.channel=this.preferences.appUpdateChannel;if(generation!==this.generation)return;}
    catch(error){if(generation===this.generation)this.status=(error as Error).message;return;}
    finally{if(generation===this.generation)this.checking=false;}
    this.preferences.resetAppUpdateCheck(ProductBuildProfile.product,value);
    if (!this.developerInstalled) this.check();
  }
  /** 明确离开开发者版才请求公开头；该动作同时明确选择成功退出后的 stable/preview 订阅。 */
  private exitDeveloper(channel: string): void {
    if (this.importing || this.checking || !this.developerInstalled) return;
    this.channelSelectionGeneration++;this.developerExitRequested=true; this.channel=channel;
    this.preferences.resetAppUpdateCheck(ProductBuildProfile.product,channel); this.check();
  }
  private async check(): Promise<void> {
    if(this.importing || DistributionPolicy.isStore() || !this.requirementValid) return;
    if(this.developerInstalled && !this.developerExitRequested) return;
    const generation=++this.generation, channel=this.channel;
    this.checking=true;this.candidate=undefined;this.status='检查中…';
    try {
      const result=await UpdateChecker.checkForUpdate(undefined,ProductBuildProfile.product,channel,this.developerExitRequested);
      if(!this.visible || generation!==this.generation || channel!==this.channel) return;
      if(!result.ok || result.manifest===null) {this.status=result.error || '暂时无法取得更新信息，请稍后重试。';return;}
      if(!UpdateChecker.supportsHosts(result.manifest,ProductBuildProfile.product,this.requiredHostProtocols)) {
        this.status='当前通道尚无支持所选 JDK 的 AMCL；可明确选择预览通道查看，或等待后续正式版。';return;
      }
      this.candidate=result.manifest;
      if (!this.developerInstalled) this.preferences.rememberAppUpdate(ProductBuildProfile.product,channel,result.manifest.versionCode,UpdateChecker.targetKey(result.manifest,ProductBuildProfile.product));
      // 候选卡已经完整列出目标版本；这里仅反馈结论，避免在品牌行重复长版本名。
      this.status=result.hasUpdate ? (UpdateChecker.isStableReturn(result.manifest)?'可返回正式版':(result.manifest.prerelease?'有新的测试版':'有新的正式版')) : result.current>result.manifest.versionCode ?
        '当前版本高于通道推荐，后续将接收此通道的新版本。' : '已是最新';
    } catch(error) {if(this.visible && generation===this.generation)this.status='检查失败：'+(error as Error).message;}
    finally {if(generation===this.generation)this.checking=false;}
  }
  /** 当前候选在跳转前再次核对通道。路由只传公开清单，下载及安装仍复用既有流程。 */
  private async startUpdate(): Promise<boolean> {
    // store暂停应用自更新，旧页面或缓存候选不能绕过入口隐藏。
    if (DistributionPolicy.isStore() || !this.requirementValid) return false;
    const manifest=this.candidate;
    if(manifest===undefined || !UpdateChecker.canInstall(manifest,this.channel) || this.checking || this.importing) return false;
    // 官网按版本和 SHA 固定本次目标；浏览器接手不表示安装成功。
    if (DistributionPolicy.isDesktopInstaller()) return this.openGithub();
    const params: SideloadUpdatePageParams={manifest:manifest,autoStart:true,requiredHostProtocol:this.requiredHostProtocol,requiredHostProtocols:this.requiredHostProtocols.slice(),runtimeIntentId:this.runtimeIntentId};
    try { await this.getUIContext().getRouter().pushUrl({url:'pages/SideloadUpdatePage',params:params}); return true; }
    catch (_) { this.status='暂时无法打开更新流程，请稍后重试。'; return false; }
  }
  private async openGithub(): Promise<boolean> {
    // 网页兜底也受渠道约束，不能因旧路由重入而恢复浏览器下载。
    if (DistributionPolicy.isStore()) return false;
    const url=DistributionPolicy.isDesktopInstaller() ? UpdateChecker.desktopDownloadPage(this.channel,this.candidate) :
      this.candidate?.url || ('https://github.com/LZZLHY/amcl/releases'+(this.channel==='stable'?'/latest':''));
    if (!url) { this.status='当前更新信息已变化，请重新检查。'; return false; }
    const want: Want={action:'ohos.want.action.viewData',entities:['entity.system.browsable'],uri:url};
    try { await this.context.startAbility(want); return true; }
    catch (_) { this.status='暂时无法打开浏览器，请稍后重试。'; return false; }
  }
  /** 系统选择器权限只用于读取；页面离开后即使预检完成也不自动签名或安装。 */
  private async importPackage(): Promise<SettingsSkillData> {
    if(this.importing || this.checking || !DistributionPolicy.allowSideloadUpdates() || !this.requirementValid) return settingFailure('notAvailable');
    const generation=++this.generation, channel=this.channel;
    this.importing=true;this.status='请选择从 GitHub 或官网开发者构建下载的原始未签名 HAP。';
    const owner=SideloadUpdateService.get(this.context);
    try {
      const document=new picker.DocumentViewPicker(this.context);
      const files=await document.select({maxSelectNumber:1,fileSuffixFilters:['HarmonyOS 安装包|.hap']});
      if(files.length===0) {if(generation===this.generation)this.status='已取消选择安装包。';return {'state':'cancelled'};}
      if(!this.visible || generation!==this.generation) return settingFailure('ownerChanged');
      this.status='正在核对安装包与官方发布记录…';
      const prepared=await owner.preparePickedPackage(files[0],channel,this.requiredHostProtocol,this.requiredHostProtocols);
      if(!this.visible || generation!==this.generation || channel!==this.channel) {owner.discardPreparedPackage(prepared.token);return settingFailure('ownerChanged');}
      const params: SideloadUpdatePageParams={manifest:prepared.manifest,importToken:prepared.token,autoStart:true,requiredHostProtocol:this.requiredHostProtocol,requiredHostProtocols:this.requiredHostProtocols.slice(),runtimeIntentId:this.runtimeIntentId};
      try {await this.getUIContext().getRouter().pushUrl({url:'pages/SideloadUpdatePage',params:params});}
      catch(error) {owner.discardPreparedPackage(prepared.token);throw error as Error;}
      return {'state':'accepted','target':UpdateChecker.targetKey(prepared.manifest,ProductBuildProfile.product)};
    } catch(error) {if(this.visible && generation===this.generation)this.status=(error as Error).message;return settingFailure('packageNotPrepared');}
    finally {this.importing=false;}
  }

  /** 兑换完成后展示官网核验的版本与体积。确认时重查页面代次，不让迟到响应越过用户选择。 */
  private async redeemTrial_(): Promise<void> {
    if (!PrivateUpdateTrial.available() || !this.visible || this.trialBusy_ || this.importing || this.checking ||
      !this.requirementValid || this.runtimeIntentId !== undefined) return;
    const owner = SideloadUpdateService.get(this.context);
    const generation = ++this.generation;
    this.trialBusy_ = true;
    this.importing = true;
    this.trialStatus_ = '正在向官网核对测试版本…';
    let pending = '';
    try {
      const request = owner.preparePrivateTrial(this.trialCode_);
      this.trialCode_ = '';
      const target = await request;
      pending = target.token;
      if (!this.visible || generation !== this.generation) return;
      const answer = await this.getUIContext().getPromptAction().showDialog({
        title: '安装定向测试版本？',
        message: 'AMCL ' + target.manifest.versionName + ' · ' + formatBytes(target.manifest.sizeBytes) +
          '\n由官网提供，使用你自己的华为开发者账号签名。完成后可在稳定通道返回正式版。',
        buttons: [{ text: '取消', color: this.theme.textSecondary as string }, { text: '下载并更新', color: this.theme.actionText as string }]
      });
      if (!this.visible || generation !== this.generation) return;
      if (answer.index !== 1) { this.trialStatus_ = '已取消本次测试。'; return; }
      const params: SideloadUpdatePageParams = { manifest: target.manifest, importToken: target.token, autoStart: true };
      this.trialStatus_ = '';
      await this.getUIContext().getRouter().pushUrl({ url: 'pages/SideloadUpdatePage', params: params });
      pending = '';
    } catch (e) {
      if (this.visible && generation === this.generation) {
        const message = (e as Error).message;
        // 路由、网络框架或系统异常的原始正文可能包含请求信息，只接受本模块定义的固定提示。
        const safe: string[] = ['请输入完整的 32 位授权码', '请使用维护者提供的 default 预览包', '请先完成当前更新任务',
          '官网暂时无法连接，请稍后再验证', '验证过于频繁，请稍后再试', '授权码无效、已过期或不适用于当前版本',
          '无法核实测试包，未开始安装。请联系提供授权码的维护者', '更新环境已变化，请重新验证'];
        this.trialStatus_ = safe.includes(message) ? message : '未能开始定向测试，请返回软件更新重试。';
      }
    } finally {
      if (pending) owner.discardPreparedPackage(pending);
      this.trialBusy_ = false; this.importing = false;
      if (!this.visible || generation !== this.generation) this.trialStatus_ = '';
    }
  }

  /** 窄窗口可能省略长预览版号；点击版本可核对完整包身份，不发起检查或更新。 */
  private showCurrentVersion_(): void {
    this.getUIContext().getPromptAction().showDialog({
      title: '当前应用版本', message: 'AMCL v' + UpdateChecker.currentLabel(),
      buttons: [{ text: '关闭', color: this.theme.actionText as string }],
    }).catch((): void => { /* 点击框外或返回仅关闭版本信息。 */ });
  }

  build() {
    Column() {
      // 返回只退出本路由；检查、选择安装包和进行中的更新仍由原业务持有。
      ImmersiveTitleScaffold({ title: '软件更新', theme: this.theme, topSafeHeight: this.topSafe,
        surfaceColor: this.theme.bgPrimary, backLabel: '返回设置',
        onBack: (): void => { this.getUIContext().getRouter().back(); },
        content: (): void => { this.ImmersiveTitleContent1_(); }
      })
    }.width('100%').height('100%').backgroundColor(this.theme.bgPrimary)
      .blur(this.landscapeSheetBlur_)
  }

  /** 保留原正文的父组件状态与业务回调；具名content只转调此真正@Builder，避免this漂移。 */
  @Builder
  private ImmersiveTitleContent1_() {
      Scroll(this.updateScroll_) {
        Column({space:24}) {
          this.versionOverview_()
          if(!DistributionPolicy.isStore()) {
            if (DistributionPolicy.isDesktopInstaller()) {
              SettingsHint({ text: '电脑直装版已由 AMCL 开发者签名。下载后打开 .app 文件，按系统提示完成更新，无需自行签名。', theme: this.theme })
            } else {
              DeveloperAccountPanel({ theme: this.theme, active: this.visible })
            }
            if(this.developerInstalled) {
              Column({space:12}) {
                Text('当前为开发者版，应用自动检查已暂停。原订阅保持不变，JDK 更新独立工作。')
                  .fontSize(14).fontColor(this.theme.textSecondary).width('100%')
                Button('返回正式版').height(44).width('100%').enabled(!this.importing && !this.checking)
                  .onClick((): void=>{this.exitDeveloper('stable');})
                Button('转入测试版').height(44).width('100%').enabled(!this.importing && !this.checking)
                  .onClick((): void=>{this.exitDeveloper('preview');})
              }.width('100%').padding(20).backgroundColor(this.theme.bgCard).borderRadius(20)
            }
            SettingsGroup({ title: '更新设置', theme: this.theme, content: (): void => { this.channelRows_(); } })
            Text('更改订阅不会立即安装或回退应用。').fontSize(13).fontColor(this.theme.textSecondary)
              .width('100%').padding({ left: 16, right: 16 })
            if(this.candidate!==undefined && UpdateChecker.canInstall(this.candidate,this.channel)) {
              Column({space:12}) {
                Text((UpdateChecker.isStableReturn(this.candidate)?'可返回 v':'可更新至 v')+UpdateChecker.targetLabel(this.candidate)).fontSize(18).fontWeight(600).fontColor(this.theme.textPrimary).width('100%')
                Text(this.candidate.notes).fontSize(14).fontColor(this.theme.textSecondary).width('100%')
                if(this.candidate.sizeBytes>0) {Text(formatBytes(this.candidate.sizeBytes)).fontSize(12).fontColor(this.theme.textHint).width('100%')}
                if (UpdateChecker.isStableReturn(this.candidate)) {
                  Text('你可以继续使用当前测试版。等待期间只会提醒新的正式版。')
                    .width('100%').fontSize(14).fontColor(this.theme.textSecondary)
                  Button('等待下一正式版').height(44).width('100%').id('software-wait-stable')
                    .enabled(!this.importing && !this.checking).onClick((): void=>{
                      this.candidate=undefined; this.status='已停止接收测试版，正在等待下一正式版。';
                    })
                }
                Button(DistributionPolicy.isDesktopInstaller() ? '前往官网下载直装包' :
                  (UpdateChecker.isStableReturn(this.candidate)?'返回此正式版':'立即更新')).height(48).width('100%').backgroundColor(this.theme.primary).fontColor(this.theme.textOnPrimary)
                  .enabled(!this.importing && !this.checking).onClick((): void=>{this.startUpdate();})
              }.width('100%').padding(20).backgroundColor(this.theme.bgCard).borderRadius(20)
            }
            if (DistributionPolicy.isDesktopInstaller()) {
              if (this.candidate === undefined || !UpdateChecker.canInstall(this.candidate,this.channel)) {
                SettingsValueRow({ title:'前往 AMCL 官网', description:'查看此通道的电脑直装包', theme:this.theme,
                  trailingIcon:AppIconName.ArrowUpRight, controlId:'software-open-website',
                  onAction:():void=>{ this.openGithub(); } })
              }
            } else {
              SettingsGroup({ title: '其他更新方式', theme: this.theme, content: (): void => { this.manualRows_(); } })
            }
            if (PrivateUpdateTrial.available() && this.runtimeIntentId === undefined) {
              this.privateTrial_()
            }
            if(this.pending) {
              Button('查看上次更新').height(44).width('100%').backgroundColor(this.theme.bgCard).fontColor(this.theme.actionText)
                .onClick((): void=>{this.getUIContext().getRouter().pushUrl({url:'pages/SideloadUpdatePage',params:{autoStart:false}});})
            }
          }
        }.width('100%').constraintSize({maxWidth:680}).padding({left:20,right:20,top:8,bottom:this.bottomSafe+24})
      }.width('100%').layoutWeight(1).scrollBar(BarState.Auto)
      }
  /** 品牌与版本收紧为信息行，主要操作直接可见；不再用大块卡片拉高手机和平板首屏。 */
  @Builder
  private versionOverview_() {
    Column({ space: 16 }) {
      Row({ space: 16 }) {
        Image($r('app.media.amcl_axe')).width(52).height(52).objectFit(ImageFit.Contain).draggable(false)
        Column({ space: 4 }) {
          Text('AMCL').fontSize(20).fontWeight(FontWeight.Medium).fontColor(this.theme.textPrimary)
          Button({ type: ButtonType.Normal }) {
            Text('当前版本 ' + UpdateChecker.currentLabel()).fontSize(14)
              .fontColor(this.theme.textSecondary).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }.height(44).padding(0).backgroundColor(Color.Transparent).id('software-current-version')
            .accessibilityText('查看当前应用的完整版本号').onClick((): void => { this.showCurrentVersion_(); })
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      }.width('100%').alignItems(VerticalAlign.Center)
      if (DistributionPolicy.isStore()) {
        SettingsHint({ text: '此版本通过应用市场更新。', theme: this.theme })
      } else {
        Button(this.checking ? '正在检查…' : '检查更新').height(48).width('100%').borderRadius(16)
          .backgroundColor(this.theme.primary).fontColor(this.theme.textOnPrimary).id('software-check-update')
          .enabled(!this.checking && !this.importing && !this.developerInstalled)
          .onClick((): void => { this.check(); })
      }
      if (this.status.length > 0) { SettingsHint({ text: this.status, theme: this.theme }) }
    }.width('100%').alignItems(HorizontalAlign.Start).padding({ top: 4, bottom: 4 })
  }

  /** 测试是附加订阅；保存失败时仍展示已确认的偏好，关闭后由用户明确选择是否返回。 */
  @Builder
  private channelRows_() {
    SettingsToggleRow({ title:'接收测试版', description:'提前体验新功能。测试结束后仍会收到正式版，并继续接收下一轮测试。',
      value:this.channel==='preview', saving:this.importing || this.checking, theme:this.theme, controlId:'software-channel-preview',
      onChange:(enabled: boolean): void=>{this.chooseChannel(enabled?'preview':'stable');} })
  }

  /** 只在 default 提供授权码输入。实际版本与材料处理沿用正式自更新，测试入口不能代替系统登录。 */
  @Builder
  private privateTrial_() {
    Column({ space: 12 }) {
      Text('开发者 · 自更新验证').fontSize(17).fontWeight(FontWeight.Medium).fontColor(this.theme.textPrimary)
      Text('输入维护者提供的授权码，检查未公开测试包。测试不改变你的更新通道。')
        .fontSize(14).fontColor(this.theme.textSecondary).width('100%')
      TextInput({ text: this.trialCode_, placeholder: '输入授权码' })
        .type(InputType.Password).showPasswordIcon(false).enableAutoFill(false).maxLength(48)
        .id('software-trial-code').height(48).width('100%').borderRadius(12)
        .fontColor(this.theme.textPrimary).backgroundColor(this.theme.bgPrimary)
        .enabled(!this.importing && !this.checking).onChange((value: string): void => { this.trialCode_=value; })
      if (this.trialStatus_.length > 0) {
        Text(this.trialStatus_).fontSize(14).fontColor(this.theme.textSecondary).width('100%')
      }
      Button(this.trialBusy_ ? '正在验证…' : '验证授权码').id('software-trial-redeem').height(46).width('100%')
        .borderRadius(14).backgroundColor(this.theme.primary).fontColor(this.theme.textOnPrimary)
        .enabled(!this.importing && !this.checking && this.trialCode_.trim().length > 0)
        .onClick((): void => { this.redeemTrial_(); })
    }.alignItems(HorizontalAlign.Start).width('100%').padding(18).backgroundColor(this.theme.bgCard).borderRadius(20)
  }

  /** 本地安装包选择仍走原官方身份核对；仅调整入口层级，不增加签名文件选择或额外确认。 */
  @Builder
  private manualRows_() {
    SettingsValueRow({ title: this.importing ? '正在核对安装包…' : '选择本地安装包', description: '核对官方原始 HAP 后继续安装',
      theme: this.theme, actionEnabled: !this.importing && !this.checking, controlId: 'software-import-package',
      onAction: (): void => { this.importPackage(); } })
    SettingsDivider({ theme: this.theme })
    SettingsValueRow({ title: '前往 GitHub', theme: this.theme, trailingIcon: AppIconName.ArrowUpRight,
      actionEnabled: !this.importing, controlId: 'software-open-github', onAction: (): void => { this.openGithub(); } })
  }

}
