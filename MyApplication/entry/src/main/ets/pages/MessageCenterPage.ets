import { MessageCenterContent } from '../components/MessageCenterContent';

/** 通知和外部导航仍可直接进入完整页面，首页将相同内容托管在悬浮面板中。 */
@Entry
@Component
struct MessageCenterPage {
  @State private active: boolean = true;

  // 设置和消息列表共用同一个提醒偏好所有者。
  @State private preferencesFirst: boolean = false;
  aboutToAppear():void {
    const params=this.getUIContext().getRouter().getParams() as Record<string,Object>;
    this.preferencesFirst=params?.['preferences']===true;
  }
  onPageShow(): void { this.active = true; }
  onPageHide(): void { this.active = false; }

  build() {
    Column() {
      MessageCenterContent({ hostVisible: this.active, preferencesFirst:this.preferencesFirst })
    }.width('100%').height('100%')
  }
}
