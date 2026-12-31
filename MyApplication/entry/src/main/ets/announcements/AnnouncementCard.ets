/** 远程内容使用本地组件渲染。所有交互通过白名单业务动作，正文永远只作为纯文本。 */
import { ThemeColors, AppIconName, APP_REPO_URL, AMCL_WEB_BASE } from 'commons';
import { common, Want } from '@kit.AbilityKit';
import { UIContext } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { ProductBuildProfile } from 'entry/ProductBuildProfile';
import { AppIcon } from '../components/AppIcon';
import { MessageRule, titleOf, bodyOf } from './MessageRules';
import { UpgradeDecision } from './UpgradePolicy';
import { illustration, marketUpgrade } from './AnnouncementTransport';
import { AnnouncementService } from './AnnouncementService';

export function primaryLabel(rule:MessageRule,en:boolean):string {
  if(en && rule.primaryEn)return rule.primaryEn;
  if(rule.primary)return rule.primary;
  const cn:Record<string,string>={'close':'我知道了','github':'前往 GitHub','changelog':'查看更新日志','update':'检查更新',
    'feedback':'前往反馈','sponsor':'支持作者','docs':'阅读教程','market':'按键市场','settings':'消息设置','copy':'复制文字'};
  const english:Record<string,string>={'close':'Got it','github':'Open GitHub','changelog':'Release notes','update':'Check for updates',
    'feedback':'Send feedback','sponsor':'Support AMCL','docs':'Read guide','market':'Controls','settings':'Message settings','copy':'Copy'};
  return (en?english:cn)[rule.action] ?? '关闭';
}
/** 这里只解析编译期确定的目的地。消息列表和首页都复用本函数，不接收外部 URL、Want 或参数。 */
export async function takeAction(ctx:common.UIAbilityContext,ui:UIContext,r:MessageRule):Promise<boolean>{
  const service=AnnouncementService.shared();
  if(!service.same(r) || !AppStorage.get<boolean>('appInForeground'))return false;
  if(ProductBuildProfile.storeChannel&&!['close','changelog','settings','update'].includes(r.action))return false;
  if(r.action==='close')return true;
  if(r.action==='copy'){
    await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN,r.value));
    ui.getPromptAction().showToast({message:'已复制'});return true;
  }
  if(r.action==='update'&&ProductBuildProfile.storeChannel)return marketUpgrade(ctx,1,true);
  if(['github','docs','market'].includes(r.action)){
    const url=r.action==='github'?APP_REPO_URL:AMCL_WEB_BASE+(r.action==='market'?'/controls':'/docs/getting-started');
    const want:Want={action:'ohos.want.action.viewData',entities:['entity.system.browsable'],uri:url};
    await ctx.startAbility(want);return true;
  }
  const routes:Record<string,string>={'changelog':'pages/ChangelogPage','feedback':'pages/FeedbackPage','sponsor':'pages/SponsorPage',
    'update':'pages/SoftwareUpdatePage','settings':'pages/MessageCenterPage'};
  const target=routes[r.action];
  if(!target)return false;
  if(r.action==='settings')await ui.getRouter().pushUrl({url:target,params:{'preferences':true}});
  else await ui.getRouter().pushUrl({url:target});
  return true;
}

/** 顶部轻提示与公告横幅均允许关闭，点正文再打开完整内容。 */
@Component
export struct AnnouncementBanner {
  item: MessageRule = new MessageRule();
  theme: ThemeColors = new ThemeColors();
  en:boolean=false;
  onDetail:()=>void=():void=>{};
  onHide:()=>void=():void=>{};
  build(){
    Row({space:12}){
      if (this.item.image) {
        Image(illustration(this.item.image)).width(42).height(42).borderRadius(10).objectFit(ImageFit.Cover)
      } else {
        AppIcon({name:this.item.theme==='warning'?AppIconName.Warning:AppIconName.Notification,
          iconSize:21,color:this.item.theme==='warning'?this.theme.warningText:this.theme.actionText})
      }
      Column({space:3}){
        Text(titleOf(this.item,this.en)).fontSize(15).fontWeight(FontWeight.Bold).fontColor(this.theme.textPrimary)
          .maxLines(1).textOverflow({overflow:TextOverflow.Ellipsis})
        Text(bodyOf(this.item,this.en)).fontSize(13).lineHeight(18).fontColor(this.theme.textSecondary)
          .maxLines(2).textOverflow({overflow:TextOverflow.Ellipsis})
      }.layoutWeight(1).alignItems(HorizontalAlign.Start).onClick(this.onDetail)
      Button('×').width(36).height(36).fontSize(21).fontColor(this.theme.textSecondary)
        .backgroundColor(this.theme.bgInput).accessibilityText(this.en?'Close':'关闭').onClick(this.onHide)
    }.padding(14).width('94%').constraintSize({maxWidth:540}).borderRadius(18)
      .backgroundColor(this.theme.bgElevated).shadow({radius:14,color:this.theme.cardShadowColor})
  }
}

@CustomDialog
export struct AnnouncementCard {
  controller?:CustomDialogController;
  item:MessageRule=new MessageRule();
  upgrade:UpgradeDecision|null=null;
  en:boolean=false;
  theme:ThemeColors=new ThemeColors();
  onChoice:(action:string)=>void=(_action:string):void=>{};
  @State private failedImage:boolean=false;
  @StorageProp('screenHeightVp') private windowHeight_:number=800;
  @StorageProp('topRectHeight') private topSafe_:number=0;
  @StorageProp('bottomRectHeight') private bottomSafe_:number=0;
  /** 只限制正文的最大高度。短消息随真实排版收紧，长文、配图和大字体由中部滚动区承接。 */
  private bodyLimit_():number {
    const height=Number.isFinite(this.windowHeight_)&&this.windowHeight_>0?this.windowHeight_:800;
    const top=Number.isFinite(this.topSafe_)?Math.max(0,this.topSafe_):0;
    const bottom=Number.isFinite(this.bottomSafe_)?Math.max(0,this.bottomSafe_):0;
    // 留给上下边距、标题行、操作行和组内间距的空间不随正文长度改变。
    return Math.max(1,Math.min(358,height-top-bottom-180));
  }
  private important():boolean { return this.upgrade!==null||this.item.theme==='warning'; }
  private required():boolean { return this.upgrade?.required(Date.now())===true; }
  private caption():string{
    if(this.upgrade!==null)return this.required()?(this.en?'Update required':'启动游戏前需要更新'):(this.en?'AMCL update':'AMCL 更新提醒');
    if(this.item.action==='microsoftLogin')return this.en?'Microsoft account':'微软账号';
    if(this.item.theme==='star')return '★   GitHub';
    if(this.item.theme==='festival')return '✦   AMCL   ✦';
    return this.en?'From AMCL':'来自 AMCL';
  }
  private secondary():string{
    if(this.upgrade!==null&&this.required())return this.en?'Not playing now':'暂不启动游戏';
    return (this.en?this.item.secondaryEn:this.item.secondary)||(this.en?'Later':'下次再说');
  }
  build(){
    Column({space:14}){
      Row({space:8}){
        AppIcon({name:this.item.action==='microsoftLogin'?AppIconName.Person:(this.important()?AppIconName.Warning:AppIconName.Notification),iconSize:18,
          color:this.important()?this.theme.warningText:this.theme.actionText})
        Text(this.caption()).fontColor(this.important()?this.theme.warningText:this.theme.actionText).fontSize(14).fontWeight(FontWeight.Medium)
      }.width('100%')
      Scroll(){
        Column({space:12}){
          if(this.upgrade===null&&this.item.image&&!this.failedImage){
            Image(illustration(this.item.image)).width('100%').constraintSize({maxHeight:190}).objectFit(ImageFit.Contain)
              .borderRadius(12).onError(()=>{this.failedImage=true;})
          }
          Text(titleOf(this.upgrade?.rule??this.item,this.en)).fontSize(21).lineHeight(28)
            .fontColor(this.theme.textPrimary).fontWeight(FontWeight.Bold).width('100%')
          Text(bodyOf(this.upgrade?.rule??this.item,this.en)).fontSize(15).lineHeight(23).fontColor(this.theme.textSecondary).width('100%')
          if(this.upgrade!==null){
            Text(this.upgrade.rule.consequence).width('100%').fontSize(14).lineHeight(21).fontColor(this.theme.warningText)
            if(this.upgrade.rule.level==='deadline'){
              Text('截止时间  '+new Date(this.upgrade.rule.deadline).toLocaleString()).fontSize(13).fontColor(this.theme.textSecondary)
            }
            Text(this.upgrade.rule.product==='store'?'通过应用市场更新':'推荐版本  '+this.upgrade.rule.targetName)
              .fontSize(13).fontColor(this.theme.textSecondary)
          }
          if(this.upgrade===null&&this.item.dismissible){
            Button(this.en?'Do not remind me again':'不再提醒').height(38).backgroundColor(Color.Transparent)
              .fontColor(this.theme.textSecondary).fontSize(13).onClick(()=>{this.onChoice('dismiss');})
          }
        }.alignItems(HorizontalAlign.Start).width('100%')
      }.width('100%').align(Alignment.TopStart).constraintSize({maxHeight:this.bodyLimit_()}).flexShrink(1)
      Row({space:10}){
        Button(this.secondary()).layoutWeight(1).height(44).fontSize(14).fontColor(this.theme.textPrimary)
          .backgroundColor(this.theme.bgInput).onClick(()=>{this.onChoice('later');})
        Button(this.upgrade!==null?(this.en?'Update now':'立即更新'):primaryLabel(this.item,this.en))
          .layoutWeight(1).height(44).fontSize(14).fontColor(this.theme.textOnPrimary)
          .backgroundColor(this.theme.actionPrimary).onClick(()=>{this.onChoice('primary');})
      }.width('100%').flexShrink(0)
    }.width('92%').constraintSize({maxWidth:436}).padding(20)
      .backgroundColor(this.theme.bgElevated).borderRadius(22)
  }
}
