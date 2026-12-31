/**
 * 消息中心的错误提示、错误图标和原生确认框按钮使用状态前景色，保证深色卡片上的可读性；
 * 未读圆点仍使用状态填充，清空、重试和消息读取流程保持原有行为。
 */
import { applyNativeTheme } from './AppTheme';
import { LauncherSkillBus, SkillFields } from '../launcherskill/LauncherSkillBus';
/**
 * MessageCenterContent.ets — 消息中心（消息中心与诊断体验 · M4.4）
 *
 * 首页右上角那个铃铛此前是纯占位、点了没反应。现在它是消息中心入口。
 *
 * 当前承载的主要是「AI 分析完成 / 失败」，但 `AppMessageKind` 从一开始就是多值 enum，
 * 后面加「下载完成」「更新可用」「JDK 安装完成」不用改结构，卡片按 kind 取图标即可。
 *
 * 结构与安全区 / 主题跟随的写法对齐 `DownloadHistoryPage`，保持全屏 push 页一致。
 *
 * 关联：docs/guides/message-center-and-diagnosis-ux.md §5.4
 * 创建日期：2026-07-30
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import { ImmersiveTitleScaffold } from './ImmersiveTitleScaffold';
import { AppTitleAction } from './AppTitleAction';
import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { ThemeColors, ThemeMode, resolveTheme, resolveIsDark } from 'commons';
import { PreferenceManager } from 'feature_system';
import { AppIconName } from 'commons';
import { AppIcon } from './AppIcon';
import {
  AppMessage, AppMessageKind, AppMessageActionType,
  getAppMessageStore, APP_MESSAGE_CAPACITY,
} from './AppMessageStore';
import { refreshUnreadCount, cancelNotification } from './AppNotifier';
import { AnnouncementCard, takeAction } from '../announcements/AnnouncementCard';
import { AnnouncementService } from '../announcements/AnnouncementService';
import { MessageRule, MessageOptions } from '../announcements/MessageRules';
import { UpgradeDecision } from '../announcements/UpgradePolicy';
import { marketUpgrade } from '../announcements/AnnouncementTransport';
import { SettingsGroup, SettingsToggleRow } from './SettingsPrimitives';
import { ProductBuildProfile } from 'entry/ProductBuildProfile';
import { MessageDestination } from '../runtime/MessageDestination';

const TAG = 'MessageCenter'

/** 独立路由和首页半模态使用同一份消息状态、确认和具名操作。 */
@Component
export struct MessageCenterContent {
  @Prop panel: boolean = false
  @Prop @Watch('visibleChanged_') hostVisible: boolean = true
  onClose: () => void = () => {}
  onLoginRequested?: () => void
  @State messages: AppMessage[] = []
  @State loaded: boolean = false
  @State private loadingError: string = ''
  @State theme: ThemeColors = resolveTheme(ThemeMode.SYSTEM, false)
  @StorageProp('topRectHeight') topSafeHeight: number = 0
  @StorageProp('bottomRectHeight') bottomSafeHeight: number = 0
  @StorageProp('currentColorMode') @Watch('onColorModeChange') currentColorMode: number = 0
  /** 同进程主题确认后重建本页快照；不触发业务重载、偏好写入或新的窗口订阅。 */
  @StorageProp('appThemeRevision') @Watch('onColorModeChange') private appThemeRevision: number = 0;

  private context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('uiAbilityContext')!
  private prefManager: PreferenceManager = new PreferenceManager(this.context)

  // 用户偏好由同一服务持久化，统计、系统授权及商店联网只能由本人操作。
  @State private options_:MessageOptions=new MessageOptions();
  @State private editingOptions_:boolean=false;
  @State private savingOptions_:boolean=false;
  @State private networkText_:string='';
  @State private pushAvailable_:boolean=false;
  @State private upgrade_:UpgradeDecision|null=null;
  @StorageProp('amclRemoteMessagesRevision') @Watch('onOfficialChange_') private officialRevision_:number=0;
  @Prop preferencesFirst:boolean=false;
  private detail_:CustomDialogController|null=null;
  private detailId_:string='';
  private detailItem_:MessageRule|null=null;
  private service_():AnnouncementService {return AnnouncementService.shared();}
  private observeOptions_():void{
    const service=this.service_();
    service.initialize(this.context);
    this.options_=service.options();this.pushAvailable_=service.pushAvailable();this.upgrade_=service.upgrade.active(Date.now());
  }
  private onOfficialChange_():void{
    if(!this.hostVisible)return;
    if(this.detailItem_ && !this.service_().same(this.detailItem_))this.closeDetail_();
    this.messages=getAppMessageStore().list();
    try{this.observeOptions_();}catch(_){this.networkText_='本机提醒设置暂不可读取';}
  }
  private closeDetail_():void {
    const controller=this.detail_;this.detail_=null;this.detailId_='';this.detailItem_=null;
    try{controller?.close();}catch(_){}
  }
  /** 具名入口打开内容详情即可，任何外部跳转仍需用户点击主按钮。 */
  private openDetail_(id:string):boolean{
    const item=this.service_().find(id);
    if(!item||this.detail_!==null)return false;
    try{
      const controller=new CustomDialogController({
        builder:AnnouncementCard({item:item,theme:this.theme,en:this.service_().english(),
          onChoice:(action:string):void=>{this.detailAction_(item,action);}}),
        customStyle:true,alignment:DialogAlignment.Center,autoCancel:true,
        // SDK 确认实际显示后才报告详情阅读，迟到回调不得算作展示。
        onDidAppear:():void=>{
          if(this.detail_!==controller)return;
          try{this.service_().readDetail(item);}catch(_){this.networkText_='阅读记录未能保存';}
        },
        onDidDisappear:():void=>{if(this.detail_===controller){this.detail_=null;this.detailId_='';this.detailItem_=null;}}
      });
      this.detail_=controller;this.detailId_=id;this.detailItem_=item;controller.open();return true;
    }catch(_){this.closeDetail_();return false;}
  }
  private async detailAction_(item:MessageRule,action:string):Promise<void>{
    this.closeDetail_();
    try{
      // 只能由玩家点击固定操作。消息正文和外部参数绝不进入认证请求。
      if(action==='primary'&&item.action==='microsoftLogin'){
        if(!this.service_().same(item)||AppStorage.get<boolean>('appInForeground')!==true)return;
        try{await this.service_().act(item,action);}catch(_){this.networkText_='阅读记录未能保存';}
        if(!this.service_().same(item)||AppStorage.get<boolean>('appInForeground')!==true)return;
        AppStorage.setOrCreate<number>('amclPlayerLoginIntent',Date.now());
        if(this.panel){if(this.onLoginRequested)this.onLoginRequested();else this.onClose();}
        else this.getUIContext().getRouter().back();
        return;
      }
      if(action==='primary'&&!await takeAction(this.context,this.getUIContext(),item))throw new Error('unavailable');
      await this.service_().act(item,action);
      this.messages=getAppMessageStore().list();
    }catch(_){this.networkText_='消息已失效或操作暂未完成';}
  }
  private async manualRefresh_():Promise<SkillFields>{
    if(this.savingOptions_)return {'state':'failed','reason':'busy'};
    this.savingOptions_=true;
    try{
      this.observeOptions_();
      if(!this.service_().allows()){this.editingOptions_=true;this.networkText_='请先决定是否启用官方消息服务';return {'state':'needsUser','reason':'storeConsent'};}
      this.networkText_='正在刷新官方消息…';
      await this.service_().refresh(true);
      this.observeOptions_();await this.refresh_();
      if(this.loadingError)return {'state':'failed','reason':'messageStore'};
      this.networkText_='已刷新官方消息';
      return {'state':'ready','unread':this.unreadCount_()};
    }catch(_){
      this.networkText_='暂时无法刷新，保留已有消息';
      return {'state':'failed','reason':'refreshUnavailable'};
    }finally{this.savingOptions_=false;}
  }
  private readOptions_():SkillFields{
    try{this.observeOptions_();}catch(_){return {'state':'failed','reason':'messageStore'};}
    return {'state':'ready','official':this.options_.official,'feature':this.options_.feature,'community':this.options_.community,
      'support':this.options_.support,'popups':this.options_.popups,'inboxOnly':this.options_.inboxOnly,
      'statistics':this.options_.statistics,'system':this.options_.system,'storeService':this.options_.storeService};
  }
  private async changeOption_(key:string,value:boolean,personal:boolean):Promise<SkillFields>{
    if(this.savingOptions_||typeof value!=='boolean')return {'state':'failed','reason':'busyOrInvalid'};
    if(!personal&&['statistics','system','storeService'].includes(key))return {'state':'needsUser','reason':'consent'};
    if(ProductBuildProfile.storeChannel&&!['storeService','official','inboxOnly','popups'].includes(key) ||
      !ProductBuildProfile.storeChannel&&key==='storeService')return {'state':'failed','reason':'product'};
    this.savingOptions_=true;
    try{
      this.observeOptions_();
      const next=this.service_().options();
      if(key==='official')next.official=value;
      else if(key==='feature')next.feature=value;
      else if(key==='community')next.community=value;
      else if(key==='support')next.support=value;
      else if(key==='popups')next.popups=value;
      else if(key==='inboxOnly')next.inboxOnly=value;
      else if(key==='statistics')next.statistics=value;
      else if(key==='system')next.system=value;
      else if(key==='storeService')next.storeService=value;
      else return {'state':'failed','reason':'unknownPreference'};
      await this.service_().configure(next);
      this.networkText_='';return this.readOptions_();
    }catch(_){
      this.networkText_='设置或订阅同步未完成，请检查网络和系统通知权限后重试';
      return {'state':'failed','reason':'preferenceNotConfirmed'};
    }finally{
      this.savingOptions_=false;
      try{this.observeOptions_();}catch(_){}
    }
  }
  private async openUpdate_():Promise<void>{
    try{
      if(ProductBuildProfile.storeChannel){
        if(!await marketUpgrade(this.context,this.upgrade_?.rule.storeCode??1,true))this.networkText_='应用市场暂无可用更新';
      }else await this.getUIContext().getRouter().pushUrl({url:'pages/SoftwareUpdatePage'});
    }catch(_){this.networkText_='更新服务暂不可用，请稍后重试';}
  }
  @Builder
  private ReminderRow_(key:string,title:string,description:string,value:boolean){
    SettingsToggleRow({title:title,description:description,value:value,saving:this.savingOptions_,theme:this.theme,
      controlId:'message-option-'+key,onChange:(on:boolean):void=>{this.changeOption_(key,on,true);}})
  }
  @Builder
  private OptionsContent_(){
    Scroll(){
      Column({space:16}){
        if(ProductBuildProfile.storeChannel){
          SettingsGroup({title:'联网服务',theme:this.theme,content:():void=>{
            this.ReminderRow_('storeService','接收官方公告与更新要求','允许连接 AMCL 官网检查消息，升级仅通过应用市场。',this.options_.storeService)
          }})
        }
        SettingsGroup({title:'接收内容',theme:this.theme,content:():void=>{
          this.ReminderRow_('official','官方公告','维护和项目通知',this.options_.official)
          if(!ProductBuildProfile.storeChannel){
            this.ReminderRow_('feature','新功能介绍','版本使用指南和新增功能',this.options_.feature)
            this.ReminderRow_('community','节日与社区消息','节日祝福、意见征集和招募',this.options_.community)
            this.ReminderRow_('support','项目支持邀请','GitHub Star 和支持作者',this.options_.support)
          }
        }})
        SettingsGroup({title:'提醒方式',theme:this.theme,content:():void=>{
          this.ReminderRow_('popups','首页主动提醒','关闭后不展示普通横幅、轻提示或弹窗',this.options_.popups)
          this.ReminderRow_('inboxOnly','仅在消息中心接收','普通消息只入箱，不主动弹出',this.options_.inboxOnly)
          if(!ProductBuildProfile.storeChannel){
            if(this.pushAvailable_||this.options_.system){
              this.ReminderRow_('system','订阅系统通知','允许发送官方短公告。会申请系统权限并向官网提交推送令牌，关闭可退订。',this.options_.system)
            }
            this.ReminderRow_('statistics','匿名反馈展示与点击','仅发送消息编号和事件类型，不发送账号、设备标识或打开次数。',this.options_.statistics)
          }
        }})
        Text('打开次数和提醒记录仅保存在本机。必要的更新要求不受普通消息开关影响。')
          .fontSize(13).lineHeight(20).fontColor(this.theme.textHint).width('100%')
        if(this.upgrade_!==null){
          Text(this.upgrade_.rule.title).fontWeight(FontWeight.Bold).fontSize(16).fontColor(this.theme.warningText).width('100%')
          Text(this.upgrade_.rule.body+'\n'+this.upgrade_.rule.consequence).fontSize(14).lineHeight(21).fontColor(this.theme.textSecondary).width('100%')
        }
        if(!ProductBuildProfile.storeChannel||this.options_.storeService){
          Button('刷新官方消息').width('100%').enabled(!this.savingOptions_).onClick(()=>{this.manualRefresh_();})
            .backgroundColor(this.theme.primaryLight).fontColor(this.theme.actionText)
        }
        Button(ProductBuildProfile.storeChannel?'检查应用市场更新':'打开软件更新').width('100%').onClick(()=>{this.openUpdate_();})
          .backgroundColor(this.theme.actionPrimary).fontColor(this.theme.textOnPrimary)
      }.width('100%').padding({left:16,right:16,top:12,bottom:this.bottomSafeHeight+24})
    }.width('100%').layoutWeight(1)
  }

  private clearDecision_: string = 'idle';
  private navigationEpoch_: number = 0;
  private visibleChanged_(): void {
    if (!this.hostVisible) { this.navigationEpoch_++; this.closeDetail_(); return }
    this.bindSkill_()
    this.applyTheme_()
  }

  /** 查询只返回消息引用和类型，正文可能含玩家身份或应用私有诊断。 */
  private async skillAction_(method: string, args: SkillFields): Promise<SkillFields> {
    if (method === 'readMessagePreferences') return this.readOptions_();
    if (method === 'setMessagePreference') return this.changeOption_(args['key'] as string,args['enabled'] as boolean,false);
    if (method === 'refreshOfficialMessages') return this.manualRefresh_();
    if (method === 'readMessages') {
      await this.refresh_();
      if (this.loadingError) return { 'state': 'failed', 'reason': 'messageStore' };
      return { 'state': 'ready', 'unread': this.unreadCount_(), 'clearDecision': this.clearDecision_,
        'messages': this.messages.map((m: AppMessage): SkillFields => ({ 'id': m.id, 'kind': m.kind, 'read': m.read, 'createdAt': m.createdAt })) };
    }
    if (!this.loaded || this.loadingError) return { 'state': 'unavailable', 'reason': 'messageStore' };
    if (method === 'markAllMessagesRead') {
      await this.markAllRead_();
      return { 'state': this.loadingError ? 'failed' : 'ready', 'unread': this.unreadCount_() };
    }
    if (method === 'openMessage') {
      const msg = this.messages.find((m: AppMessage): boolean => m.id === args['messageId']);
      if (!msg) return { 'state': 'failed', 'reason': 'messageNotFound' };
      return this.onTapMessage_(msg);
    }
    if (method === 'requestClearMessages') {
      if (this.messages.length === 0) return { 'state': 'ready', 'remaining': 0 };
      this.confirmClear_();
      return { 'state': this.clearDecision_ === 'pending' ? 'needsUser' : 'failed', 'decision': this.clearDecision_ };
    }
    return { 'state': 'failed', 'reason': 'unknownOperation' };
  }

  private bindSkill_(): void {
    LauncherSkillBus.bind('messages', this, (method: string, args: SkillFields): Promise<SkillFields> => this.skillAction_(method,args), (): boolean => {
      if (this.panel) return this.hostVisible && AppStorage.get<boolean>('amclHostPageVisible') === true;
      const page = this.getUIContext().getRouter().getState().name;
      return page === 'MessageCenterPage' || page === 'pages/MessageCenterPage';
    });
  }

  aboutToDisappear(): void { this.closeDetail_(); this.navigationEpoch_++; LauncherSkillBus.unbind('messages',this); }

  aboutToAppear() {
    this.editingOptions_=this.preferencesFirst;
    this.readOptions_();
    this.bindSkill_()
    this.applyTheme_()
    this.refresh_()
  }

  private applyTheme_(): void {
    let systemIsDark = (this.currentColorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK)
    let mode = this.prefManager.themeMode
    this.theme = resolveTheme(mode, resolveIsDark(mode, systemIsDark), this.prefManager.themeAccent)
    applyNativeTheme(this.theme);
  }

  onColorModeChange(): void {
    this.applyTheme_()
  }

  private async refresh_(): Promise<void> {
    let store = getAppMessageStore()
    this.loaded = false
    this.loadingError = ''
    try {
      await store.init(this.context)
    } catch (e) {
      this.loadingError = '读取消息失败：' + (e as Error).message
      hilog.warn(0x0000, TAG, 'init failed: %{public}s', (e as Error).message)
    }
    this.messages = store.list()
    this.loaded = true
  }

  private unreadCount_(): number {
    let n = 0
    for (let m of this.messages) { if (!m.read) n++ }
    return n
  }

  private async markAllRead_(): Promise<void> {
    this.loadingError = ''
    try {
      await getAppMessageStore().markAllRead()
      refreshUnreadCount()
      this.messages = getAppMessageStore().list()
    } catch (e) { this.loadingError = '标记已读失败：' + (e as Error).message }
  }

  /**
   * 点击一条消息：标已读 → 撤掉对应系统通知 → 执行 action。
   *
   * `OPEN_ERROR_SHEET` 走的是与活动记录「查看详情」**同一条回流路径**（写 AppStorage
   * 的 sessionKey + `router.back()`，由 Index 的 @Watch 消费）—— 四个入口收敛到
   * `openErrorSheetBySession`，不各写一套。
   */
  private async onTapMessage_(msg: AppMessage): Promise<SkillFields> {
    const generation = this.navigationEpoch_;
    this.loadingError = ''
    try {
      await getAppMessageStore().markRead(msg.id,msg)
      refreshUnreadCount()
      this.messages = getAppMessageStore().list()
    } catch (e) {
      this.loadingError = '更新消息状态失败：' + (e as Error).message
      return { 'state':'failed', 'reason':'messageNotCommitted' }
    }

    const removed = await cancelNotification(msg.id)
    if (this.navigationEpoch_ !== generation) return { 'state':'unknown', 'read':true, 'destinationReached':false, 'notificationGone':removed };
    let shown = msg.action.type === AppMessageActionType.NONE
    if (msg.action.type === AppMessageActionType.OPEN_ANNOUNCEMENT) {
      shown=this.openDetail_(msg.action.payload);
      if(!shown)this.networkText_='这条消息已到期或被撤回';
    } else if (msg.action.type === AppMessageActionType.OPEN_ERROR_SHEET) {
      const key = Number(msg.action.payload)
      if (Number.isSafeInteger(key) && key > 0) {
        shown = await MessageDestination.open(key, (): void => {
          if (this.panel) this.onClose()
          else this.getUIContext().getRouter().back()
          AppStorage.setOrCreate('amcl_open_error_sheet_session', key)
        })
      }
    } else if (msg.action.type === AppMessageActionType.OPEN_PAGE) {
      if (msg.action.payload.length > 0) {
        try {
          if (this.panel) this.onClose()
          await this.getUIContext().getRouter().pushUrl({ url: msg.action.payload })
          const target = this.getUIContext().getRouter().getState().name
          shown = target === msg.action.payload || 'pages/' + target === msg.action.payload
        } catch (e) {
          this.loadingError = '消息已读，目标页未能打开';
          hilog.warn(0x0000, TAG, 'pushUrl failed: %{public}s', (e as Error).message)
        }
      }
    }
    return { 'state':shown && removed ? 'ready' : 'unknown', 'read':true, 'destinationReached':shown, 'notificationGone':removed }
  }

  private async clearAll_(original: AppMessage[]): Promise<void> {
    this.loadingError = ''
    try {
      await getAppMessageStore().clear(original)
      if(original.some((item:AppMessage):boolean=>item.action.type===AppMessageActionType.OPEN_ANNOUNCEMENT))this.service_().cleared(original);
      refreshUnreadCount()
      this.messages = []
    } catch (e) { this.loadingError = '清空消息失败：' + (e as Error).message }
  }

  private confirmClear_(): void {
    if (this.messages.length === 0 || this.clearDecision_ === 'pending') return
    this.clearDecision_ = 'pending'
    const original = this.messages.slice();
    try {
      const decision = this.getUIContext().getPromptAction().showDialog({
        title: '清空消息？',
        message: '这会删除消息中心里的通知记录，不会删除活动日志或分享链接。',
        buttons: [
          { text: '取消', color: this.theme.actionText as string },
          { text: '清空消息', color: this.theme.errorText as string },
        ],
      }).then(async (res: promptAction.ShowDialogSuccessResponse): Promise<void> => {
        if (res.index !== 1) { this.clearDecision_ = 'cancelled'; return }
        await this.clearAll_(original)
        this.clearDecision_ = this.loadingError ? 'failed' : 'completed'
      }).catch((): void => { this.clearDecision_ = 'cancelled' })
      LauncherSkillBus.followUserDecision('requestClearMessages',decision);
    } catch (e) { this.clearDecision_ = 'failed'; this.loadingError = '无法打开确认框：' + (e as Error).message }
  }

  // ---- 展示 helper ----

  private kindIcon_(kind: AppMessageKind): AppIconName {
    if (kind === AppMessageKind.AI_ANALYSIS_DONE) return AppIconName.Ai
    if (kind === AppMessageKind.AI_ANALYSIS_FAILED) return AppIconName.Warning
    if (kind === AppMessageKind.DOWNLOAD_DONE) return AppIconName.Download
    if (kind === AppMessageKind.UPDATE_AVAILABLE) return AppIconName.Refresh
    return AppIconName.Info
  }

  private kindColor_(kind: AppMessageKind): ResourceColor {
    if (kind === AppMessageKind.AI_ANALYSIS_FAILED) return this.theme.errorText
    if (kind === AppMessageKind.DOWNLOAD_DONE) return this.theme.successText
    if (kind === AppMessageKind.UPDATE_AVAILABLE) return this.theme.warningText
    return this.theme.actionText
  }

  private kindBg_(kind: AppMessageKind): ResourceColor {
    if (kind === AppMessageKind.AI_ANALYSIS_FAILED) return this.theme.errorBg
    if (kind === AppMessageKind.DOWNLOAD_DONE) return this.theme.successBg
    if (kind === AppMessageKind.UPDATE_AVAILABLE) return this.theme.warningBg
    return this.theme.primaryLight
  }

  /** 相对时间：刚刚 / N 分钟前 / N 小时前 / 昨天 / 具体日期。 */
  private relativeTime_(ms: number): string {
    if (ms <= 0) return ''
    let diff = Date.now() - ms
    if (diff < 60_000) return '刚刚'
    if (diff < 3600_000) return Math.floor(diff / 60_000) + ' 分钟前'
    if (diff < 86400_000) return Math.floor(diff / 3600_000) + ' 小时前'
    if (diff < 172800_000) return '昨天'
    let d = new Date(ms)
    let pad = (n: number): string => (n < 10 ? '0' + n.toString() : n.toString())
    return pad(d.getMonth() + 1) + '-' + pad(d.getDate())
  }

  /** 标题只描述原有动作，回调按稳定 id 分派；不把业务函数塞进状态对象。 */
  private messageTitleActions_(): AppTitleAction[] {
    if(this.editingOptions_)return [];
    const menu:AppTitleAction[]=[];
    if(this.unreadCount_()>0)menu.push({id:'mark-all-read',label:'全部已读'});
    else if(this.messages.length>0)menu.push({id:'clear-messages',label:'清空'});
    menu.push({id:'reminders',label:'消息与提醒',icon:AppIconName.Settings});
    return menu;
  }


  build() {
    Column() {
      ImmersiveTitleScaffold({ title: this.editingOptions_?'消息与提醒':'消息', theme: this.theme, topSafeHeight: this.panel ? 0 : this.topSafeHeight,
        surfaceColor: this.theme.bgPrimary, menuActions: this.messageTitleActions_(),
        onBack: (): void => {
          if(this.editingOptions_&&!this.preferencesFirst){this.editingOptions_=false;return;}
          if (this.panel) this.onClose()
          else this.getUIContext().getRouter().back()
        },
        onMenuAction: (id: string): void => {
          if(id==='reminders'){this.readOptions_();this.editingOptions_=true;return;}
          if (id === 'mark-all-read') this.markAllRead_();
          else if (id === 'clear-messages') this.confirmClear_();
        },
        content: (): void => { this.ImmersiveTitleContent1_(); }
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.theme.bgPrimary)
  }

  @Builder
  MessageCard(m: AppMessage) {
    Row({ space: 10 }) {
      // 左侧 kind 图标
      Stack() {
        AppIcon({ name: this.kindIcon_(m.kind), iconSize: 18, color: this.kindColor_(m.kind) })
      }
      .width(38).height(38)
      .borderRadius(19)
      .backgroundColor(this.kindBg_(m.kind))

      Column({ space: 3 }) {
        Row({ space: 6 }) {
          // 未读圆点
          if (!m.read) {
            Row().width(7).height(7).borderRadius(4).backgroundColor(this.theme.error)
          }
          Text(m.title)
            .fontSize(14)
            .fontWeight(m.read ? FontWeight.Normal : FontWeight.Bold)
            .fontColor(this.theme.textPrimary)
            .layoutWeight(1)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.relativeTime_(m.createdAt))
            .fontSize(11).fontColor(this.theme.textHint)
        }
        .width('100%').alignItems(VerticalAlign.Center)

        Text(m.body)
          .fontSize(12).lineHeight(17).fontColor(this.theme.textSecondary)
          .width('100%')
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      if (m.action.type !== AppMessageActionType.NONE) {
        AppIcon({ name: AppIconName.ChevronRight, iconSize: 14, color: this.theme.textHint })
      }
    }
    .width('100%')
    // 给最小高度：正文 1 行 / 2 行都不至于让列表跳动
    .constraintSize({ minHeight: 68 })
    .padding({ left: 12, right: 12, top: 10, bottom: 10 })
    .backgroundColor(this.theme.bgCard)
    .borderRadius(this.theme.cardRadius)
    .shadow({ radius: this.theme.cardShadowRadius, color: this.theme.cardShadowColor })
    .alignItems(VerticalAlign.Center)
    .onClick(() => { this.onTapMessage_(m) })
  }

  /** 保留原正文的父组件状态与业务回调；具名content只转调此真正@Builder，避免this漂移。 */
  @Builder
  private ImmersiveTitleContent1_() {
      if(this.networkText_){
        Text(this.networkText_).fontSize(13).fontColor(this.theme.textSecondary).padding(10).width('100%')
      }
      if(this.editingOptions_){
        this.OptionsContent_()
      }else{
        this.MessageList_()
      }
  }
  @Builder
  private MessageList_(){
      if(!ProductBuildProfile.storeChannel||this.options_.storeService){
        Row(){
          Button('刷新官方消息').height(36).fontSize(13).fontColor(this.theme.actionText).backgroundColor(Color.Transparent)
            .enabled(!this.savingOptions_).onClick(()=>{this.manualRefresh_();})
        }.width('100%').padding({left:10,right:10}).justifyContent(FlexAlign.End)
      }
      if (this.loadingError.length > 0) {
        Row({ space: 8 }) {
          AppIcon({ name: AppIconName.Warning, iconSize: 14, color: this.theme.errorText })
          Text(this.loadingError).fontSize(12).fontColor(this.theme.errorText).layoutWeight(1)
          Button('重试').fontSize(12).onClick(() => { this.refresh_() })
        }.width('100%').padding({ left: 12, right: 12, top: 6, bottom: 6 })
      }

      if (!this.loaded) {
        Column() {
          Text('加载中...')
            .fontSize(14).fontColor(this.theme.textHint)
        }
        .width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
      } else if (this.loadingError.length > 0 && this.messages.length === 0) {
        Column() {
          Text('消息暂不可用，请重试加载').fontSize(16).fontColor(this.theme.textSecondary)
        }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
      } else if (this.messages.length === 0) {
        Column({ space: 12 }) {
          AppIcon({ name: AppIconName.Notification, iconSize: 40, color: this.theme.textHint })
          Text('暂无消息')
            .fontSize(16).fontColor(this.theme.textHint)
          Text('AI 分析完成等异步结果会在这里出现，最多保留 '
            + APP_MESSAGE_CAPACITY + ' 条')
            .fontSize(12).fontColor(this.theme.textHint)
            .textAlign(TextAlign.Center)
            .padding({ left: 32, right: 32 })
        }
        .width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
      } else {
        Scroll() {
          Column({ space: 8 }) {
            ForEach(this.messages, (m: AppMessage) => {
              this.MessageCard(m)
            }, (m: AppMessage) => m.id)
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 8, bottom: 24 + this.bottomSafeHeight })
        }
        .layoutWeight(1)
        .scrollBar(BarState.Auto)
      }
      }
}
