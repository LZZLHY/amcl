/** 模组录音设置视图；保存和授权由进程协调器完成，组件销毁不取消已经授权的持久提交。 */
import { LauncherSkillBus } from '../launcherskill/LauncherSkillBus';
import { settingFailure, settingKeys, settingText, SettingsSkillData } from '../launcherskill/SettingsSkillValues';
import { ThemeColors } from 'commons';
import { ModAudioRuntime } from '../runtime/ModAudioRuntime';
import { SettingsHint, SettingsToggleRow } from './SettingsPrimitives';

@Component
export struct ModAudioSettings {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop highlighted: boolean = false;
  @StorageProp('modAudioUserEnabled') private microphoneEnabled_: boolean = false;
  @StorageProp('modAudioPermissionGranted') private granted: boolean = false;
  @State private saving: boolean = false;
  @State private errorText: string = '';
  private active: boolean = false;
  onLayout: () => void = () => {};

  /** 初次呈现仅刷新真实状态，不弹系统权限、不打开麦克风。 */
  aboutToAppear(): void {
    LauncherSkillBus.bind('settingsMic',this,(method: string,args: SettingsSkillData): Promise<SettingsSkillData> =>
      this.skillAction_(method,args), (): boolean => this.active && AppStorage.get<boolean>('appInForeground') === true && AppStorage.get<boolean>('amclSettingsTabVisible') === true);
    this.active = true; ModAudioRuntime.refresh();
  }
  aboutToDisappear(): void {
    LauncherSkillBus.unbind('settingsMic',this);
    this.active = false;
  }

  /** 同一视图的操作串行；异步完成只更新仍挂载的组件，业务提交不依赖视图寿命。 */
  /** 许可、用户开关与正在录音分别处理，Skill 不能启动音频采集。 */
  private async skillAction_(method: string,args: SettingsSkillData): Promise<SettingsSkillData> {
    if (!this.active || this.saving) return settingFailure('busy');
    if (method === 'configureModMicrophone' && settingKeys(args,['enabled']) && typeof args['enabled'] === 'boolean') {
      await this.change_(args['enabled'] as boolean, (): void => LauncherSkillBus.awaitingUser(method));
      if (this.errorText) return settingFailure('microphoneChangeFailed');
    } else if (method !== 'getModMicrophone' || !settingKeys(args,[])) return settingFailure('invalidArguments');
    ModAudioRuntime.refresh();
    return ModAudioRuntime.strictAccess();
  }

  private async change_(enabled: boolean, beforePermission?: () => void): Promise<void> {
    if (this.saving) return;
    this.saving = true;
    this.errorText = '';
    try { await ModAudioRuntime.setEnabled(enabled,beforePermission); }
    catch (error) { if (this.active) this.errorText = (error as Error).message; }
    finally { if (this.active) this.saving = false; }
  }

  build() {
    Column() {
      SettingsToggleRow({ title: '允许模组使用麦克风', highlighted: this.highlighted,
        description: this.microphoneEnabled_ && !this.granted ? '尚未获得系统麦克风权限' :
          '仅在游戏前台且模组请求时录音，开启后请重启游戏',
        value: this.microphoneEnabled_, saving: this.saving, theme: this.theme,
        controlId: 'modMicrophoneEnabledSwitch',
        onChange: (enabled: boolean): void => { this.change_(enabled); } });
      if (this.errorText.length > 0) {
        Column() { SettingsHint({ text: this.errorText, theme: this.theme, isError: true }); }
          .width('100%').padding({ left: 16, right: 16, bottom: 16 });
      }
    }.width('100%').id('settings-item-mod-audio').onAreaChange((): void => { this.onLayout(); });
  }
}
