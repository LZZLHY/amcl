/** Immutable distribution identity, supplied by entry before services start. */
export enum DistributionChannel {
  Unconfigured = 0,
  Sideload = 1,
  Store = 2,
  /** 系统安装的开发者签名 APP，只能由同渠道的系统安装包更新。 */
  DesktopInstaller = 3,
}

export class DistributionPolicy {
  private static channel: DistributionChannel = DistributionChannel.Unconfigured

  static configure(channel: DistributionChannel, distributionType: string = ''): void {
    if (channel !== DistributionChannel.Sideload && channel !== DistributionChannel.Store) {
      throw new Error('Invalid distribution channel')
    }
    // 来自系统 ApplicationInfo，不能按电脑机型、文件后缀、偏好或网络消息猜测。
    const installed = channel === DistributionChannel.Sideload && distributionType === 'developer_id'
      ? DistributionChannel.DesktopInstaller : channel
    if (DistributionPolicy.channel !== DistributionChannel.Unconfigured &&
      DistributionPolicy.channel !== installed) {
      throw new Error('Distribution channel cannot change during a process')
    }
    DistributionPolicy.channel = installed
  }

  static isStore(): boolean {
    return DistributionPolicy.channel === DistributionChannel.Store
  }

  static allowSideloadUpdates(): boolean {
    return DistributionPolicy.channel === DistributionChannel.Sideload
  }

  /** 电脑直装沿用官网与运行时服务，关闭原有调试重签及 HDC 安装。 */
  static isDesktopInstaller(): boolean {
    return DistributionPolicy.channel === DistributionChannel.DesktopInstaller
  }

  static allowPublisherServices(): boolean {
    return DistributionPolicy.allowSideloadUpdates() || DistributionPolicy.isDesktopInstaller()
  }

  static requiresPrivacyConsent(): boolean {
    return DistributionPolicy.channel === DistributionChannel.Store
  }
}
