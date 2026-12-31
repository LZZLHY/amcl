/** App 更新订阅的纯策略；与 JDK 通道和 sideload/store 分发渠道独立。 */
export class AppUpdatePolicy {
  /** 未保存选择的老安装默认稳定通道，未知持久值不扩大测试版订阅。 */
  static channel(value: string): string { return value === 'preview' ? 'preview' : 'stable'; }
  /** 四段号的最后一段是相对于上一正式版的流水差；零、前导零和溢出都不能作为发行身份。 */
  static revision(name: string): number {
    if (typeof name !== 'string' || name.length>76 ||
      !/^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.[1-9][0-9]*$/.test(name)) return 0;
    const parts=name.split('.');
    return parts.every((part: string): boolean=>Number.isSafeInteger(Number(part))) ? Number(parts[3]) : 0;
  }
  /** 四段裸名称没有阶段。只有包内声明或完整不可变标签能确定发行类型。 */
  static releaseKind(value: string, declared?: string): string {
    if (typeof value !== 'string') return 'invalid';
    const tagged=value.startsWith('v'), raw=tagged ? value.substring(1) : value;
    const beta=tagged && raw.endsWith('-beta'), name=beta ? raw.substring(0,raw.length-5) : raw;
    if (AppUpdatePolicy.revision(name)>0) {
      const actual=tagged ? (beta?'preview':'stable') : declared;
      if ((actual!=='stable' && actual!=='preview') || (declared!==undefined && declared!==actual)) return 'invalid';
      return actual;
    }
    if (beta || !AppUpdatePolicy.validVersion(name)) return 'invalid';
    const kind=/-dev[1-9][0-9]*$/.test(name) ? 'developer' : name.includes('-') ? 'preview' : 'stable';
    return declared===undefined || declared===kind ? kind : 'invalid';
  }
  static prerelease(value: string, declared?: string): boolean {
    const kind=AppUpdatePolicy.releaseKind(value,declared);
    return kind==='preview' || kind==='developer';
  }
  /** 只有 GitHub 测试标签带 -beta；安装包和界面始终保留纯数字名。 */
  static tagFor(name: string, kind?: string): string {
    const actual=AppUpdatePolicy.releaseKind(name,kind);
    if (actual==='invalid' || actual==='developer') return '';
    return 'v'+name+(actual==='preview' && AppUpdatePolicy.revision(name)>0?'-beta':'');
  }
  /** 仅在本机缓存保留的完整标签上使用，不能把网络传入的错误裸版本自动纠正。 */
  static nameForTag(tag: string): string {
    if (!tag.startsWith('v') || AppUpdatePolicy.releaseKind(tag)==='invalid') return '';
    return tag.endsWith('-beta') ? tag.substring(1,tag.length-5) : tag.substring(1);
  }
  /** 开发者版保留原订阅，但暂停自动 App 检查与红点；JDK 通道由其自身策略决定。 */
  static automaticAllowed(installedName: string): boolean { return AppUpdatePolicy.releaseKind(installedName) !== 'developer'; }

  /** 版本名只解析发布格式；未知或溢出编号不参与同 code 覆盖决策。 */
  private static version(value: string): number[] | undefined {
    const revision=AppUpdatePolicy.revision(value);
    if (revision>0) {
      const numeric=value.split('.');
      return [Number(numeric[0]),Number(numeric[1]),Number(numeric[2]),9,revision];
    }
    const match = new RegExp('^([0-9]+)\\.([0-9]+)\\.([0-9]+)(?:-(?:pre([1-9][0-9]*)|(alpha|beta|rc|pre)\\.([0-9]+)|dev([1-9][0-9]*)))?$').exec(value);
    if (match === null) return undefined;
    const stages: string[] = ['alpha', 'beta', 'rc', 'pre'];
    const rank = match[7] ? 4 : match[4] ? 3 : match[5] ? stages.indexOf(match[5]) : 9;
    const parts: number[] = [Number(match[1]), Number(match[2]), Number(match[3]), rank, Number(match[4] || match[6] || match[7] || 0)];
    return parts.every((part: number): boolean => Number.isSafeInteger(part) && part >= 0) ? parts : undefined;
  }

  /** 非法版本返回 false，供历史收据查询和同编号事务共同拒绝歧义输入。 */
  static validVersion(value: string): boolean { return AppUpdatePolicy.version(value) !== undefined; }

  /** 同一发行系列按数值比较 pre2/pre10；不使用字符串字典序或 GitHub 发布时间。 */
  static compare(left: string, right: string): number {
    const a = AppUpdatePolicy.version(left), b = AppUpdatePolicy.version(right);
    if (a === undefined || b === undefined) return 0;
    // 先比较三段版本。只有同一系列的 dev/pre 才没有发行先后关系，安装另做渠道准入。
    for (let index = 0; index < 3; index++) {
      if (a[index] !== b[index]) return a[index] > b[index] ? 1 : -1;
    }
    if ((a[3] === 4 && b[3] < 4) || (b[3] === 4 && a[3] < 4)) return 0;
    for (let index = 3; index < a.length; index++) {
      if (a[index] !== b[index]) return a[index] > b[index] ? 1 : -1;
    }
    return 0;
  }

  /**
   * 安装编号不得降低。同 code 时仅允许预览序列前进，或用户所选稳定通道返回正式版。
   * 这是候选准入，不是安装成功证明；哈希、实际包版本、签名及执行权仍须独立核验。
   */
  static canInstall(currentCode: number, currentName: string, targetCode: number, targetName: string, channel: string,
    manualDeveloper: boolean = false, currentRelease?: string, targetRelease?: string): boolean {
    const targetKind = AppUpdatePolicy.releaseKind(targetName,targetRelease), currentKind = AppUpdatePolicy.releaseKind(currentName,currentRelease);
    // 先核发行身份再比较安装码，避免高码同名测试包冒充正式版。
    if (channel!=='stable' && channel!=='preview') return false;
    if ((AppUpdatePolicy.revision(targetName)>0 || targetRelease!==undefined) && targetKind==='invalid') return false;
    if (AppUpdatePolicy.revision(currentName)>0 && currentKind==='invalid') return false;
    if (targetKind==='preview' && channel!=='preview') return false;
    // 开发者包只由已经核对官网精确原件的文件选择器意图授予此位；推荐解析永不传 true。
    if (targetKind === 'developer' && !manualDeveloper) return false;
    if (targetCode > currentCode) {
      if (AppUpdatePolicy.revision(targetName)>0 && AppUpdatePolicy.validVersion(currentName)) {
        const delta=AppUpdatePolicy.compare(targetName,currentName);
        // 同号只能从测试变正式；其它高码倒序、重签同名和正式退回测试均拒绝。
        return delta>0 || (delta===0 && currentKind==='preview' && targetKind==='stable');
      }
      return true;
    }
    if (targetCode !== currentCode || !AppUpdatePolicy.validVersion(currentName) || !AppUpdatePolicy.validVersion(targetName)) return false;
    const order = AppUpdatePolicy.compare(targetName, currentName);
    if (targetKind === 'developer') {
      if (currentKind !== 'developer') {
        const a = AppUpdatePolicy.version(targetName)!, b = AppUpdatePolicy.version(currentName)!;
        for (let index = 0; index < 3; index++) if (a[index] !== b[index]) return a[index] > b[index];
        return currentKind === 'preview';
      }
      return order > 0;
    }
    if (currentKind === 'developer') {
      if (channel === 'stable') return targetKind === 'stable';
      // 明确“转入预览版”允许同系列跨类型；不把早期系列的旧预览当成返回目标。
      const a = AppUpdatePolicy.version(targetName)!, b = AppUpdatePolicy.version(currentName)!;
      for (let index = 0; index < 3; index++) if (a[index] !== b[index]) return channel === 'preview' && a[index] > b[index];
      return channel === 'preview' && targetKind === 'preview';
    }
    if (order === 0) return false;
    const currentPre = currentKind==='preview', targetPre = targetKind==='preview';
    if (channel === 'stable') return currentPre && !targetPre;
    return channel === 'preview' && order > 0 && (currentPre || targetPre);
  }

  /** 旧清单只供稳定正式版兼容；测试通道必须得到明确声明，不能跨源切换订阅。 */
  static accepts(tag: string, declaredChannel: string | undefined, prerelease: boolean | undefined, expected: string): boolean {
    const kind=AppUpdatePolicy.releaseKind(tag);
    if (kind==='developer' || kind==='invalid') return false;
    const stage = AppUpdatePolicy.prerelease(tag);
    if (prerelease !== undefined && prerelease !== stage) return false;
    if (declaredChannel !== undefined && declaredChannel !== expected) return false;
    if (expected === 'preview') return declaredChannel === 'preview';
    return expected === 'stable' && !stage;
  }

  /** 预览/开发原件必须沿用其明确正式基线的 code；基线本身必须是较早的正式发行。 */
  static validBaseline(name: string, code: number, baseName: string, baseCode: number, release?: string): boolean {
    if (!Number.isSafeInteger(code) || code < 1 || code !== baseCode || AppUpdatePolicy.releaseKind(baseName,'stable') !== 'stable') return false;
    if (AppUpdatePolicy.releaseKind(name,release) !== 'preview' && AppUpdatePolicy.releaseKind(name,release) !== 'developer') return false;
    const target = AppUpdatePolicy.version(name), base = AppUpdatePolicy.version(baseName);
    if (target === undefined || base === undefined) return false;
    for (let index = 0; index < 3; index++) if (target[index] !== base[index]) return target[index] > base[index];
    return false;
  }

  /** 优先使用允许原站独立交付的新备份；旧入口保留迁移兼容，preview不混入stable。 */
  static urls(product: string, channel: string): string[] {
    const name = product === 'desktop' ? 'desktop' : 'sideload';
    const file = 'updates/' + name + '/' + AppUpdatePolicy.channel(channel) + '.json';
    const current = 'updates/v4/' + name + '/' + AppUpdatePolicy.channel(channel) + '.json';
    const modern = 'updates/v2/' + name + '/' + AppUpdatePolicy.channel(channel) + '.json';
    return ['https://raw.githubusercontent.com/LZZLHY/amcl/main/' + current, 'https://lzzlhy.github.io/amcl/' + current,
      'https://raw.githubusercontent.com/LZZLHY/amcl/main/' + modern, 'https://lzzlhy.github.io/amcl/' + modern,
      'https://raw.githubusercontent.com/LZZLHY/amcl/main/' + file, 'https://lzzlhy.github.io/amcl/' + file];
  }
  /** 偏好隔离键包含产品和通道；目标延后由调用方再绑定实际 tag/code/hash。 */
  static preferenceKey(product: string, channel: string, field: string): string {
    return 'appUpdate.' + (product === 'desktop' ? 'desktop' : 'sideload') + '.' + AppUpdatePolicy.channel(channel) + '.' + field;
  }
}
