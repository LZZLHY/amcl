/**
 * 蓝牙MIDI的显式系统授权入口，沿用麦克风设置的状态机和离页失效规则。
 * 组件出现只查询当前权限，只有用户点击才申请；不扫描、配对、连接或自动授予设备权限。
 */
import { LauncherSkillBus } from '../launcherskill/LauncherSkillBus';
import { settingFailure, settingKeys, settingText, SettingsSkillData } from '../launcherskill/SettingsSkillValues';
import { abilityAccessCtrl, common, PermissionRequestResult } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { AppIconName, AppLogger, ThemeColors } from 'commons';
import { SettingsValueRow } from './SettingsPrimitives';

@Component
export struct BluetoothMidiPermissionSettings {
  @Prop theme: ThemeColors = new ThemeColors();
  @Prop highlighted: boolean = false;
  @State private status: abilityAccessCtrl.PermissionStatus = abilityAccessCtrl.PermissionStatus.INVALID;
  @State private busy: boolean = false;
  @State private message: string = '';
  private generation: number = 0;

  /** 页面生命周期仅同步读取系统状态，不在启动或枚举MIDI时请求授权。 */
  aboutToAppear(): void {
    LauncherSkillBus.bind('settingsMidi',this,(method: string,args: SettingsSkillData): Promise<SettingsSkillData> =>
      this.skillAction_(method,args), (): boolean => AppStorage.get<boolean>('appInForeground') === true && AppStorage.get<boolean>('amclSettingsTabVisible') === true);

    this.generation++;
    this.busy = false;
    this.refresh();
  }

  /** 旧页面请求完成后不得回写新视图，也不得继续打开第二个系统授权弹窗。 */
  aboutToDisappear(): void {
    LauncherSkillBus.unbind('settingsMidi',this);
    this.generation++;
  }

  /** getSelfPermissionStatus自API20可用，恰为产品最低版本；未知状态不等于已拒绝。 */
  /** 只通过系统授权 API 申请，返回真正的系统权限状态，与硬件连通性分开。 */
  private async skillAction_(method: string,args: SettingsSkillData): Promise<SettingsSkillData> {
    if (method !== 'bluetoothMidiAccess' || !settingKeys(args,['operation']) || this.busy) return settingFailure('notAvailable');
    const operation = settingText(args,'operation');
    if (operation === 'request') await this.request(true);
    else if (operation !== 'inspect') return settingFailure('invalidArguments');
    this.refresh();
    return this.status===abilityAccessCtrl.PermissionStatus.INVALID ? {'state':'unknown','reason':'permissionUnknown'} : {'state':'ready','permission':this.status};
  }

  private refresh(): void {
    try {
      this.status = abilityAccessCtrl.createAtManager().getSelfPermissionStatus('ohos.permission.ACCESS_BLUETOOTH');
      // 与本页其他中文设置一致，系统权限弹窗仍使用原有本地化授权理由。
      this.message = this.status === abilityAccessCtrl.PermissionStatus.GRANTED
        ? '使用前请在系统中连接乐器'
        : this.status === abilityAccessCtrl.PermissionStatus.DENIED
          ? '尚未授权，请在系统设置中允许蓝牙访问'
          : this.status === abilityAccessCtrl.PermissionStatus.NOT_DETERMINED
            ? '连接蓝牙乐器需要访问蓝牙'
            : '暂时无法申请蓝牙权限，请检查系统设置';
    } catch (error) {
      this.status = abilityAccessCtrl.PermissionStatus.INVALID;
      this.message = '无法读取授权状态，请稍后重试';
      AppLogger.warn('BluetoothMidiPermission', '查询蓝牙MIDI权限失败', error);
    }
  }

  /**
   * 一次显式点击只执行一个授权流程。首次拒绝后停止；只有点击前就已经DENIED，
   * 才在标准申请确认拒绝状态后调用API12二次设置接口，不依赖API22新入口。
   * 完成结果重新查系统，不把Promise返回或本地布尔变量当作真实授权。
   */
  private async request(fromSkill: boolean = false): Promise<void> {
    if (this.busy) return;
    this.refresh();
    const previous: abilityAccessCtrl.PermissionStatus = this.status;
    if (previous !== abilityAccessCtrl.PermissionStatus.NOT_DETERMINED &&
        previous !== abilityAccessCtrl.PermissionStatus.DENIED) return;
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (context === undefined) {
      this.message = '当前页面无法申请权限，请重新进入设置';
      return;
    }
    this.busy = true;
    const epoch: number = this.generation;
    try {
      const manager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
      if (fromSkill) LauncherSkillBus.awaitingUser('bluetoothMidiAccess');
      const result: PermissionRequestResult = await manager.requestPermissionsFromUser(context,
        ['ohos.permission.ACCESS_BLUETOOTH']);
      if (epoch !== this.generation) return;
      if (previous === abilityAccessCtrl.PermissionStatus.DENIED &&
          result.authResults.length === 1 && result.authResults[0] === abilityAccessCtrl.GrantStatus.PERMISSION_DENIED) {
        await manager.requestPermissionOnSetting(context, ['ohos.permission.ACCESS_BLUETOOTH']);
      }
      if (epoch === this.generation) this.refresh();
    } catch (error) {
      if (epoch !== this.generation) return;
      this.refresh();
      this.message = '授权未完成，请重试或检查系统设置';
      AppLogger.warn('BluetoothMidiPermission', '请求蓝牙MIDI权限失败', error as BusinessError);
    } finally {
      if (epoch === this.generation) this.busy = false;
    }
  }

  /** 已授权时整行只复查状态；请求与复查都走同一入口，不代表乐器已连接。 */
  private actionLabel_(): string {
    if (this.busy) return '等待授权'
    if (this.status === abilityAccessCtrl.PermissionStatus.GRANTED) return '已授权'
    if (this.status === abilityAccessCtrl.PermissionStatus.DENIED) return '去设置'
    return this.status === abilityAccessCtrl.PermissionStatus.NOT_DETERMINED ? '去授权' : '重试'
  }

  /** 刚才显示“已授权”或“重试”时只复查。即使权限刚被撤销，也要等玩家看到新状态后再决定。 */
  private activate_(): void {
    if (this.busy) return;
    if (this.status === abilityAccessCtrl.PermissionStatus.GRANTED ||
      this.status === abilityAccessCtrl.PermissionStatus.INVALID) {
      this.refresh();
      return;
    }
    this.request();
  }

  build() {
    SettingsValueRow({ title: '蓝牙 MIDI', description: this.message, theme: this.theme,
      value: this.actionLabel_(), actionEnabled: !this.busy, highlighted: this.highlighted,
      positiveValue: this.status === abilityAccessCtrl.PermissionStatus.GRANTED, actionValue: true,
      trailingIcon: this.status === abilityAccessCtrl.PermissionStatus.GRANTED ? AppIconName.Refresh : AppIconName.ChevronRight,
      controlId: 'settings-bluetooth-midi-permission', onAction: (): void => { this.activate_(); } })
  }
}
