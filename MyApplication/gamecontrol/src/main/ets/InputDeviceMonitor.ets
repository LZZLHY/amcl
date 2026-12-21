import { InputDeviceConnectionRegistry, InputDeviceConnectionLease, InputDeviceConnectionReader, InputDeviceIdentityEvidence,
  InputDeviceConnectionCapture, InputDeviceConnectionChange, InputDeviceInventoryTicket } from './InputDeviceConnectionLease'
import { AppLogger } from 'commons';
/**
 * InputDeviceMonitor.ets — 进程级物理设备监听，及它产出的两种视图
 *
 * ============================ 职责 ============================
 *
 * 一个系统监听（`inputDevice.on('change')`），两种下游视图：
 *
 *   1. **聚合能力** `DeviceCapability { mouse, keyboard, gamepad }`
 *      回答"现在物理上接着什么类型的设备"，不依赖用户最近是否用过。
 *      用途：**光标锁**与**指针可见性**的前置判断。
 *
 *      同一次枚举还产出**逐设备手柄身份表**（`gamepadKindOf`）。聚合布尔回答不了
 *      "被拔掉的这一个是不是手柄"，而那才是"拔键盘要不要连带放掉手柄端"的判据。
 *      两者必须同代次提交，理由见规范 §3.4。
 *
 *      移动端的设备面板和三键呈现读取同一批逐设备详情，排除已知虚拟设备；
 *      键鼠优先还要求全键盘。桌面光标和旧输入路由继续使用原来的聚合能力。
 *   2. **原始插拔事件** `DeviceChangeEvent { deviceId, added }`
 *      聚合能力丢掉了 deviceId，而 native core 的 held owner 以 `(deviceId, control)`
 *      为键 —— DEVICE_REMOVED 必须携带具体 deviceId 才能只释放该设备的 owner。
 *
 * 两个视图共用同一个系统监听，所以同处一个模块；它们**不是**同一个概念。
 *
 * ============================ 硬约束：进程级单实例 ============================
 *
 * 监听**不得**归某个 Ability 所有、**不得**在它的 stage destroy 时 `off` —— 两个
 * Ability 有各自独立的 WindowStage，那样仍在运行的 McGamePage 会静默失去
 * DEVICE_REMOVED（按住后拔掉的键就无法按设备收口）。所以：HAR 单例持有**不捕获
 * Ability/Page 的**回调，两个 Ability 都只调幂等的 `ensureStarted()`；注册失败必须
 * 清空字段以允许重试，绝不把失败永久锁存。
 *
 * ⚠️ HAR 单例作用域的硬约束见 `InputSourceRegistry.ets` 的类注释 —— 同样适用于本文件。
 *
 * 本文件由 `InputModeManager.ets` 拆分而来（提案 D2），拆分理由见该提案。
 */

import { hilog } from '@kit.PerformanceAnalysisKit'
import inputDevice from '@ohos.multimodalInput.inputDevice'
import { DeviceChangeEvent } from './InputDeviceAbi'
import {
  DeviceChangeFanout, DeviceGamepadIdentityTable, DeviceGamepadKind,
  ProcessDeviceMonitorRegistrationLatch, normalizeInputDeviceChange,
} from './InputDeviceLifecycleCoordinator'

const TAG = 'InputDeviceMonitor'

/** 物理设备接入状态。所有字段反映"现在是否接着该类设备"，不依赖用户最近是否用过。 */
export interface DeviceCapability {
  mouse: boolean
  keyboard: boolean
  gamepad: boolean
}

/** 面板只展示设备名、系统 ID 与输入类型，不公开物理地址等标识。 */
export interface ConnectedInputDevice {
  id: number
  name: string
  sources: string[]
}

interface InputDeviceDescription extends ConnectedInputDevice {
  virtual: boolean
  fullKeyboard: boolean
  confirmedSources: boolean
}

class InputDeviceMonitor {
  // ============ 视图一：聚合能力（+ 与它同代次提交的逐设备手柄身份表）============
  private capability: DeviceCapability = { mouse: false, keyboard: false, gamepad: false }
  private capListeners: ((c: DeviceCapability) => void)[] = []

  // 逐设备手柄身份。`capability.gamepad` 只回答"有没有手柄"，回答不了"被拔的这个是不是
  // 手柄" —— 而后者才是"拔键盘要不要放掉手柄端"的判据。两者由同一次枚举产出，必须在
  // 同一个代次判定之后提交（理由见 DeviceGamepadIdentityTable.commitSnapshot）。
  private gamepadIdentity: DeviceGamepadIdentityTable = new DeviceGamepadIdentityTable()

  private deviceChangeHandler: ((data: inputDevice.DeviceListener) => void) | undefined = undefined
  private deviceMonitorLatch: ProcessDeviceMonitorRegistrationLatch =
    new ProcessDeviceMonitorRegistrationLatch()
  /** 本模块只拥有应用连接资格，不持Native held或系统generation。 */
  private connections: InputDeviceConnectionRegistry = new InputDeviceConnectionRegistry()
  private connectionListeners: ((event: InputDeviceConnectionChange) => void)[] = []
  private devicesByConnection: Map<InputDeviceConnectionLease, InputDeviceDescription> = new Map()
  /** 单个进程只保留最新枚举的一次延迟重试。新插拔和前台刷新撤回原重试。 */
  private retryTimer: number = -1
  private deviceListListeners: Set<() => void> = new Set()

  /** 只读原对象reader；allowsLegacyDeviceField不表示Native consumer已经就绪。 */
  connectionReader(): InputDeviceConnectionReader { return this.connections.reader }

  /** 第一入口冻结原连接，不开hardware；known0与missing兼容声明必须来自原字段证据。 */
  captureConnection(rawPlatformId: number, idKnown: boolean, compatibilityRequested: boolean): InputDeviceConnectionCapture {
    return this.connections.capture(new InputDeviceIdentityEvidence(rawPlatformId, idKnown, compatibilityRequested))
  }

  /** 原descriptor副本，移除listener能读原lease而不是重入add后的新sameid。 */
  sourcesForConnection(connection: InputDeviceConnectionLease): string[] | undefined {
    const item = this.devicesByConnection.get(connection)
    return item?.confirmedSources ? item.sources.slice() : undefined
  }

  /** 同类型的多台设备各自保留；调用者拿到独立副本，不会改动实际路由的来源表。 */
  connectedDevices(): ConnectedInputDevice[] {
    const devices: ConnectedInputDevice[] = []
    this.devicesByConnection.forEach((item: InputDeviceDescription): void => {
      if (!item.virtual) devices.push({ id: item.id, name: item.name, sources: item.sources.slice() })
    })
    return devices.sort((left: ConnectedInputDevice, right: ConnectedInputDevice): number => left.id - right.id)
  }

  /** 手机内置音量键、数字键盘或系统虚拟键盘均不能单独凑成键鼠全套。 */
  mobileControlCapability(): DeviceCapability {
    const cap: DeviceCapability = { mouse: false, keyboard: false, gamepad: false }
    this.devicesByConnection.forEach((item: InputDeviceDescription): void => {
      if (item.virtual) return
      if (item.fullKeyboard) cap.keyboard = true
      // 面板可短暂保留设备名，但鼠标通道尚未恢复时不能替玩家收起触屏操作。
      if (item.confirmedSources && (item.sources.includes('mouse') || item.sources.includes('touchpad'))) cap.mouse = true
      if (item.sources.includes('joystick') || item.sources.includes('gamepad')) cap.gamepad = true
    })
    return cap
  }

  addDeviceListListener(listener: () => void): void { this.deviceListListeners.add(listener) }
  removeDeviceListListener(listener: () => void): void { this.deviceListListeners.delete(listener) }

  /** 即使聚合能力未变，同类设备换新也要让设备面板重新读取清单。 */
  private notifyDeviceList(): void {
    for (const listener of Array.from(this.deviceListListeners)) {
      try { listener() } catch (error) { AppLogger.warn(TAG, 'device list listener threw: ' + String(error)) }
    }
  }
  addConnectionListener(listener: (event: InputDeviceConnectionChange) => void): void {
    if (this.connectionListeners.indexOf(listener) < 0) this.connectionListeners.push(listener)
  }
  removeConnectionListener(listener: (event: InputDeviceConnectionChange) => void): void {
    const index = this.connectionListeners.indexOf(listener)
    if (index >= 0) this.connectionListeners.splice(index, 1)
  }
  /** 精确同一change快照扇出，监听器抛错/退订/重入不会让后续listener借后来原对象。 */
  private notifyConnectionChange(event: InputDeviceConnectionChange): void {
    const snapshot = this.connectionListeners.slice()
    for (const listener of snapshot) {
      try { listener(event) } catch (error) { AppLogger.warn(TAG, 'connection listener failed: ' + String(error)) }
    }
  }

  /** 同步读当前设备能力（不查 SDK，直接返回缓存）。 */
  capabilityNow(): DeviceCapability {
    // 返回浅拷贝，调用方不能直接修改内部状态
    return { mouse: this.capability.mouse, keyboard: this.capability.keyboard, gamepad: this.capability.gamepad }
  }

  // 逐字段只读访问器：热路径（onMouse / onAxisEvent / 虚拟控件命中过滤）只需要一个
  // 布尔量，不该为此在每个鼠标样本上构造一个 DeviceCapability 对象。语义与
  // capabilityNow() 完全一致，只是不分配。
  hasMouse(): boolean { return this.capability.mouse }
  hasKeyboard(): boolean { return this.capability.keyboard }
  hasGamepad(): boolean { return this.capability.gamepad }

  /**
   * 这个 deviceId 是不是手柄。**三值**，`Unknown` 必须走保守分支（见 `DeviceGamepadKind`）。
   *
   * 编号域：参数取自 `inputDevice` 自己的编号域（`getDeviceList()` / `on('change')`）。
   * 当前SDK/官方主源表明同输入设备ID域，可以关联描述；ID相同仍不是连接generation。
   * 新异步/退休调用用sourcesForConnection原对象，不能靠此raw缓存给旧facts补新代资格。
   */
  gamepadKindOf(deviceId: number): DeviceGamepadKind {
    return this.gamepadIdentity.kindOf(deviceId)
  }

  /** 已知在线手柄数 / 表里已有观测的设备数。仅诊断（让按设备门控的判断在日志里可复核）。 */
  knownGamepadCount(): number { return this.gamepadIdentity.knownGamepadCount() }
  knownDeviceCount(): number { return this.gamepadIdentity.knownDeviceCount() }

  /** 监听 capability 变化（设备插拔时回调）。 */
  addCapabilityListener(cb: (c: DeviceCapability) => void): void {
    // Ability/Page lifecycle may re-enter aboutToAppear. The same callback must never be
    // retained twice, otherwise one remove leaves a stale page closure behind.
    if (this.capListeners.indexOf(cb) < 0) this.capListeners.push(cb)
  }
  removeCapabilityListener(cb: (c: DeviceCapability) => void): void {
    const idx = this.capListeners.indexOf(cb)
    if (idx >= 0) this.capListeners.splice(idx, 1)
  }

  // ============ 视图二：原始插拔事件（携带 deviceId）============
  //
  // 归属：本单例只做扇出，不持有任何输入协议状态。系统监听也由本单例按进程期幂等注册；
  // 页面只按 add/remove 成对订阅扇出，避免 Ability/Page 重建时重复注册系统监听
  // 或重复接收同一次边沿。
  private deviceFanout: DeviceChangeFanout = new DeviceChangeFanout()

  addDeviceChangeListener(cb: (e: DeviceChangeEvent) => void): void {
    // aboutToAppear/WindowStage 重入不应让同一个页面回调收到两次 REMOVED。
    this.deviceFanout.add(cb)
  }

  removeDeviceChangeListener(cb: (e: DeviceChangeEvent) => void): void {
    this.deviceFanout.remove(cb)
  }

  /**
   * 由本单例持有的 inputDevice.on('change') 回调调用。
   *
   * 单个监听器抛异常不能影响其余监听器，也不能让系统回调整体失败：拔设备时若因为
   * 一个监听器出错而中断分发，剩下的监听器就永远收不到这次移除，被拔设备的 held
   * owner 会一直留着。因此逐个 try/catch（在 DeviceChangeFanout 内部）。
   */
  notifyDeviceChange(event: DeviceChangeEvent): void {
    const failureCount: number = this.deviceFanout.dispatch(event)
    if (failureCount > 0) {
      AppLogger.warn(TAG, `device listener failures: ${failureCount}`)
    }
  }

  // ============ 系统监听的幂等启动 ============

  /**
   * 幂等启动进程级物理设备监听。两个 Ability 的 onCreate 都调它。
   *
   * 该监听先围栏应用已观察到的原连接，再刷新聚合 capability并发布原change；仍为明确旧
   * 调用者保留raw ID扇出。应用lease不等于平台generation或Native输入epoch，持有贡献/
   * 清理墓碑由Manager/SourceClient管理，实际输入权威仍在Native。回调不捕获Ability，
   * 不以窗口显示或观察订阅存在作为设备连接的owner。
   */
  ensureStarted(): void {
    if (!this.deviceMonitorLatch.begin()) {
      this.refreshCapability()
      return
    }

    const handler = (data: inputDevice.DeviceListener): void => {
      const event = normalizeInputDeviceChange(data.type as string, data.deviceId)
      if (event === undefined) { this.refreshCapability(); AppLogger.warn(TAG, 'unsupported inputDevice change type'); return }
      // remove先fence原对象；刷新请求必须在该实时revision之后，仍受removed tombstone约束。
      const change = event.added ? this.connections.observeAdd(event.deviceId) : this.connections.retireCurrent(event.deviceId)
      this.refreshCapability()
      this.notifyConnectionChange(change)
      this.notifyDeviceChange(event) // 旧无lease调用者明确兼容；新Page接上面原对象入口。
      if (!event.added) {
        if (change.originalConnection !== undefined && this.devicesByConnection.delete(change.originalConnection)) {
          // 设备已被明确移除，即使后续整表查询失败也不能沿用它的抓取资格。
          this.publishCapability()
          this.notifyDeviceList()
        }
        // listener可能同步add同ID；只能忘已退代的旧raw表，不能删除新代描述。
        if (this.captureConnection(event.deviceId, true, false).connection === undefined) this.gamepadIdentity.forget(event.deviceId)
      }
    }
    try {
      // 先发布 provisional 字段，阻断同步重入造成的重复注册；系统 API 抛错时清空，
      // 下一次 Ability create 仍可重试。
      this.deviceChangeHandler = handler
      inputDevice.on('change', handler)
      this.refreshCapability()
      hilog.info(0x0000, TAG, 'process inputDevice listener registered')
    } catch (e) {
      this.deviceChangeHandler = undefined
      this.deviceMonitorLatch.markFailed()
      AppLogger.warn(TAG, `inputDevice listener register failed: ${(e as Error).message}`)
    }
  }

  /**
   * 全量重查物理设备列表，更新 capability。
   *
   * 调用时机：
   *   - EntryAbility / GameAbility onCreate 的幂等 ensureStarted（初始化）
   *   - inputDevice.on('change') 回调里（插拔事件）
   *   - McGamePage.aboutToAppear 兜底（避免事件丢失）
   *
   * inputDevice.getDeviceList / getDeviceInfoSync 都是 since 9 + 第三方应用可用。
   */
  async refreshCapability(): Promise<void> {
    if (this.retryTimer >= 0) {
      clearTimeout(this.retryTimer)
      this.retryTimer = -1
    }
    await this.readInventory(0)
  }

  /** 临时失败由原枚举凭据发起有界重试，不把旧请求的结果应用到重新连接的同号设备。 */
  private retryInventory(ticket: InputDeviceInventoryTicket, attempt: number): void {
    if (attempt >= 3 || this.retryTimer >= 0 || !this.connections.acceptsInventory(ticket)) return
    const delay: number = attempt === 0 ? 150 : attempt === 1 ? 500 : 1500
    this.retryTimer = setTimeout((): void => {
      if (!this.connections.acceptsInventory(ticket)) return
      this.retryTimer = -1
      this.readInventory(attempt + 1)
    }, delay) as number
  }

  /** 运行能力仅来自本轮已确认的设备，与面板展示用的旧名称分离。 */
  private publishCapability(): void {
    const cap: DeviceCapability = { mouse: false, keyboard: false, gamepad: false }
    this.devicesByConnection.forEach((item: InputDeviceDescription): void => {
      if (!item.confirmedSources) return
      if (item.sources.includes('mouse') || item.sources.includes('touchpad')) cap.mouse = true
      if (item.sources.includes('keyboard')) cap.keyboard = true
      if (item.sources.includes('joystick') || item.sources.includes('gamepad')) cap.gamepad = true
    })
    if (cap.mouse !== this.capability.mouse || cap.keyboard !== this.capability.keyboard || cap.gamepad !== this.capability.gamepad) {
      this.capability = cap
      this.fireCapability()
    }
  }

  private async readInventory(attempt: number): Promise<void> {
    const ticket = this.connections.beginInventory()
    if (ticket === undefined) return
    let retry: boolean = false
    const gamepadByDevice: Map<number, boolean> = new Map<number, boolean>()
    const descriptions: Map<InputDeviceConnectionLease, InputDeviceDescription> = new Map()
    try {
      const ids: number[] = await inputDevice.getDeviceList()
      if (!this.connections.acceptsInventory(ticket)) return
      for (const rawId of ids) {
        const connection = this.connections.inventoryConnection(ticket, rawId)
        if (connection === undefined) continue
        try {
          // SDK真实详情口仍是sync。同步回入remove/add同样使原ticket/lease失效，不能发布新代。
          const info = inputDevice.getDeviceInfoSync(connection.rawPlatformId)
          if (!this.connections.acceptsInventory(ticket, connection)) return
          const sourceTypes: string[] = []
          let isGamepad: boolean = false
          for (const value of info.sources) {
            const sourceType: string = value as string
            sourceTypes.push(sourceType)
            if (sourceType === 'joystick' || sourceType === 'gamepad') isGamepad = true
          }
          let fullKeyboard: boolean = false
          if (info.isVirtual !== true && sourceTypes.includes('keyboard')) {
            try {
              fullKeyboard = inputDevice.getKeyboardTypeSync(rawId) === inputDevice.KeyboardType.ALPHABETIC_KEYBOARD
            } catch (_) {
              // 瞬时查询失败不构成拔键盘。只采纳同一次连接的确认值，重用设备 ID 的新连接从未知开始。
              retry = true
              fullKeyboard = this.devicesByConnection.get(connection)?.fullKeyboard ?? false
            }
          }
          if (!this.connections.acceptsInventory(ticket, connection)) return
          descriptions.set(connection, { id: rawId, name: info.name, sources: sourceTypes,
            virtual: info.isVirtual === true, fullKeyboard: fullKeyboard, confirmedSources: true })
          gamepadByDevice.set(rawId, isGamepad)
        } catch (_) {
          if (!this.connections.acceptsInventory(ticket, connection)) return
          retry = true
          // 系统仍列出同一次连接，暂时读不到详情时不把玩家的外设画成断开。
          const previous = this.devicesByConnection.get(connection)
          // 上次的描述只供设备面板与外设呈现，实体输入分发仍要求当次确认过的来源。
          if (previous !== undefined) descriptions.set(connection, { id: previous.id, name: previous.name,
            sources: previous.sources, virtual: previous.virtual, fullKeyboard: previous.fullKeyboard, confirmedSources: false })
        }
      }
    } catch (error) {
      this.retryInventory(ticket, attempt)
      AppLogger.warn(TAG, 'refreshCapability failed: ' + String(error))
      return
    }
    if (!this.connections.acceptsInventory(ticket)) return
    // 构成变化而cap布尔不变也必须发布原lease表，不能用UI显隐/模态作为这条维护的owner。
    this.devicesByConnection = descriptions
    this.gamepadIdentity.commitSnapshot(gamepadByDevice)
    this.publishCapability()
    this.notifyDeviceList()
    if (retry) this.retryInventory(ticket, attempt)
  }

  private fireCapability(): void {
    const snapshot = this.capabilityNow()
    for (let i = 0; i < this.capListeners.length; i++) {
      try { this.capListeners[i](snapshot) } catch (e) {
        AppLogger.warn(TAG, 'capability listener threw: ' + (e as Error).message)
      }
    }
  }
}

let monitor: InputDeviceMonitor | undefined = undefined

/** 进程内单例。约束见文件头与 InputSourceRegistry.ets 的 HAR 作用域说明。 */
export function getInputDeviceMonitor(): InputDeviceMonitor {
  if (!monitor) monitor = new InputDeviceMonitor()
  return monitor
}
