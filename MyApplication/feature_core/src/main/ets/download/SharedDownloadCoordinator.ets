/**
 * 公共 libraries/assets 的内容协调器。一个 Native 批次仍能包含成千文件，不为每个
 * asset 新建 Native 任务；后来的安装只订阅所需路径，取消仅解除当前消费者。
 * Native 仍持有唯一最终路径所有权，所有映射直到 execution-settled 才可释放。
 */
import { DownloadTaskSpec, DownloadFileSpec, DownloadTaskView, DownloadListener, DownloadFailedFile,
  copyDownloadFileSpec, DownloadObjectBatch } from './DownloadManager';
import { AppLogger } from 'commons';
import { ObjectSlicePlan, planSharedObjects } from './SharedObjectPlan';

export interface SharedDownloadBackend {
  run: (spec: DownloadTaskSpec, progress: DownloadListener) => Promise<DownloadTaskView>;
  cancel: (id: number) => boolean;
  purge: (id: number) => boolean;
}

/** 普通文件保存一次独立快照；哈希资源只记目标和一行摘要，不重复构造完整 URL 数组。 */
interface SharedFile {
  localPath: string;
  size: number;
  file?: DownloadFileSpec;
  row?: string;
  objects?: DownloadObjectBatch;
}

/** 只有不同表示之间确实发生重叠，或错误详情需要来源时，才展开一个对象。 */
function expandedFile(member: SharedFile): DownloadFileSpec {
  if (member.file) return member.file;
  const batch = member.objects!;
  const hash = member.row!.substring(0, 40);
  const rel = hash.substring(0, 2) + '/' + hash;
  return { localPath: member.localPath, allowedRoot: batch.root,
    check: member.size > 0 ? { sha1: hash, size: member.size } : { sha1: hash },
    urls: batch.bases.map((base: string): string => base + rel), orderedVersionDownload: batch.ordered };
}

/** 批次是传输 owner，消费者只保存订阅，不直接操作它的 Native taskId。 */
class SharedBatch {
  /** 物理流量只归首次创建者，逻辑交付量仍按各自订阅计算。 */
  owner: number = 0;
  // 整批与跨版本切片都保留紧凑表示。普通文件从同一根订阅时才建立兼容索引。
  compact?: DownloadObjectBatch;
  /** 普通批次在登记时按对象根保存摘要键。后来大索引求交时不在界面线程展开它的全部路径。 */
  indexedRows: Map<string, string> = new Map<string, string>();
  files: SharedFile[] = [];
  /** 创建时累计一次；进度热路径不得重新遍历整批assets计算权重。 */
  weight: number = 0;
  subscribers: Set<number> = new Set<number>();
  view: DownloadTaskView = new DownloadTaskView();
  done: boolean = false;
  settled: boolean = false;
  cancelSent: boolean = false;
  releaseDelayed: boolean = false;
  error: string = '';
}
/** 订阅时一次性计算交集与权重；进度回调不得对数千 assets 做二次方路径搜索。 */
class SharedSlice {
  batch: SharedBatch;
  /** 紧凑切片显式区分订阅计数，不能把两个空数组误认为完整订阅。 */
  objects?: ObjectSlicePlan;
  objectRoot: string = '';
  count(): number { return this.objects?.count ?? this.files.length; }
  whole(): boolean { return this.count() === (this.batch.compact?.count ?? this.batch.files.length); }
  files: SharedFile[] = [];
  weight: number = 0;
  /** 仅可明确归属本切片的basename；与未订阅文件重名时保守不展示。 */
  displayNames: Set<string> = new Set<string>();
  constructor(batch: SharedBatch) { this.batch = batch; }
}
class SharedRequest {
  view: DownloadTaskView = new DownloadTaskView();
  count: number = 0;
  batches: SharedBatch[] = [];
  slices: SharedSlice[] = [];
  cancelled: boolean = false;
  planning: boolean = false;
  callback: DownloadListener | undefined = undefined;
  resolve: (view: DownloadTaskView) => void = (): void => {};
  reject: (error: Error) => void = (): void => {};
  /** 订阅时固定一次，进度热路径不重新扫描数千文件。 */
  knownBytes: boolean = false;
  bytesTotal: number = 0;
}

/** 仅接受规范绝对路径；链接别名仍由 Native 的 canonical ownership 拒绝，不放宽边界。 */
function sharedPath(value: string): string {
  let path = value.replace(new RegExp('\\\\', 'g'), '/');
  if (!path.startsWith('/') && !new RegExp('^[A-Za-z]:/').test(path)) throw new Error('公共下载路径必须是绝对路径');
  if (path.split('/').some((part: string): boolean => part === '..' || part === '.')) throw new Error('公共下载路径不能含相对跳转');
  return path.replace(new RegExp('/+$'), '');
}

/** 有哈希时镜像顺序不影响内容身份；无哈希的旧 Maven 件只允许完全相同来源集合复用。 */
function contentIdentity(file: DownloadFileSpec): string {
  let digest = file.check?.sha1?.toLowerCase() ?? '';
  return sharedPath(file.allowedRoot) + '\n' + (file.check?.size ?? -1).toString() + '\n'
    + (file.check?.requireJar ? 'jar\n' : '')
    + (digest.length > 0 ? 'sha1:' + digest : 'urls:' + file.urls.slice().sort().join('\n'))
    // 显式连接数是调用方的硬约束。已有批次的权限不能因内容相同而扩给另一消费者；
    // 缺省也不等于显式1，二者可能选择不同Range/传输模式，必须分别核对。
    + '\nconnections:' + (file.maxConnections === undefined ? 'default' : file.maxConnections.toString())
    // 有序版本正文的同内容订阅也必须尊重候选顺序；普通共享下载仍按原内容身份复用。
    + (file.orderedVersionDownload === true ? '\nordered:' + file.urls.join('\n') : '');
}

export class SharedDownloadCoordinator {
  /** 与 Native 的进程递增小整数域分离，保持现有 taskId > 0 消费者兼容。 */
  private nextId_: number = 1000000000000;
  private compact_: Set<SharedBatch> = new Set<SharedBatch>();
  private indexed_: Map<string, Set<SharedBatch>> = new Map<string, Set<SharedBatch>>();
  private paths_: Map<string, SharedBatch> = new Map<string, SharedBatch>();
  private identities_: Map<string, SharedFile> = new Map<string, SharedFile>();
  private requests_: Map<number, SharedRequest> = new Map<number, SharedRequest>();
  private releaseWaiters_: Map<number, () => void> = new Map<number, () => void>();
  private backend_: SharedDownloadBackend;

  constructor(backend: SharedDownloadBackend) { this.backend_ = backend; }

  /** 查询消费者快照；释放后不再暴露它的旧状态。 */
  get(id: number): DownloadTaskView | undefined { return this.requests_.get(id)?.view; }
  /** 已释放的逻辑 ID 也不能误送回 Native，因此用保留数值域而非当前 Map 成员判断。 */
  owns(id: number): boolean { return id >= 1000000000000; }

  /** 退出提示只唤醒原物理任务的等待者，下一步仍须实际复核 purge。丢提示时由原定时器补偿。 */
  wakeRelease(id: number): void {
    const wake = this.releaseWaiters_.get(id);
    if (wake) wake();
  }

  private waitForRelease_(id: number): Promise<void> {
    return new Promise<void>((resolve): void => {
      const timer = setTimeout((): void => {
        this.releaseWaiters_.delete(id);
        resolve();
      }, 250);
      this.releaseWaiters_.set(id, (): void => {
        this.releaseWaiters_.delete(id);
        clearTimeout(timer);
        resolve();
      });
    });
  }

  /** 最后一位订阅者离开时只派发一次。首次派发时如物理 ID 尚不可用，首个进度回调会补发。 */
  private cancelUnused_(batch: SharedBatch): void {
    if (batch.cancelSent || batch.done || batch.view.finished || batch.subscribers.size || batch.view.taskId <= 0) return;
    batch.cancelSent = true;
    try { batch.cancelSent = this.backend_.cancel(batch.view.taskId); }
    catch (_) { batch.cancelSent = false; }
  }

  /** 共享层仅负责进程内的路径订阅，不代替 Native 的真实目录和写入检查。 */
  private compatible_(a: SharedFile, b: SharedFile): boolean {
    const left = a.objects, right = b.objects;
    if (left && right) {
      return a.row === b.row && left.root === right.root && left.ordered === right.ordered &&
        (!left.ordered || (left.bases.length === right.bases.length &&
          left.bases.every((base: string, i: number): boolean => base === right.bases[i])));
    }
    return contentIdentity(expandedFile(a)) === contentIdentity(expandedFile(b));
  }

  /** 按值接收后台的紧凑计划。总量只参与显示，Native 启动时仍核实每一行、重复路径和实际内容。 */
  private snapshot_(spec: DownloadTaskSpec): DownloadObjectBatch | undefined {
    const input = spec.objectBatch;
    if (!input) return undefined;
    if (spec.files.length || !Number.isSafeInteger(input.count) || input.count < 1 || input.count > 16384 ||
      input.rows.length > input.count * 54 || input.rows.length < input.count * 42 - 1 ||
      !input.bases.length || input.bases.length > 2) throw new Error('资源批次非法');
    return { root: sharedPath(input.root), bases: input.bases.slice(), ordered: input.ordered, count: input.count,
      rows: input.rows, totalBytes: input.totalBytes };
  }

  /** 普通文件按路径登记。紧凑批次只有确实发生交叉订阅时才在 ArkTS 展开路径。 */
  private members_(files: DownloadFileSpec[], batch?: DownloadObjectBatch): SharedFile[] {
    const members: SharedFile[] = [];
    if (batch) {
      const rows = batch.rows.split('\n');
      if (rows.length !== batch.count) throw new Error('资源项数量不符');
      const prefix = batch.root + '/';
      const validRow = /^[0-9a-f]{40}[0-9]{1,13}$/;
      for (const row of rows) {
        if (!validRow.test(row)) throw new Error('资源项非法');
        const size = Number(row.substring(40));
        members.push({ localPath: prefix + row.substring(0, 2) + '/' + row.substring(0, 40),
          size: size > 0 ? size : -1, row: row, objects: batch });
      }
      return members;
    }
    for (const inputFile of files) {
      if (inputFile.bearerToken !== undefined || inputFile.authorizedPolicy !== undefined)
        throw new Error('受限授权下载不能进入公共文件共享，请使用独立下载任务');
      const file = copyDownloadFileSpec(inputFile);
      file.localPath = sharedPath(file.localPath);
      file.allowedRoot = sharedPath(file.allowedRoot);
      members.push({ localPath: file.localPath, size: file.check?.size ?? -1, file: file });
    }
    return members;
  }

  /** 整批首次出现或同批订阅时只登记一次。不同清单或普通文件确实相交才需要按文件协调。 */
  private wholeBatch_(objects: DownloadObjectBatch, request: SharedRequest): SharedBatch | undefined {
    const total = objects.totalBytes;
    if (objects.count < 64 || total === undefined || !Number.isSafeInteger(total) || (total < 1 && total !== -1)) return undefined;
    const candidates = this.compactFor_(objects.root);
    const previous = candidates.find((b: SharedBatch): boolean => b.compact?.rows === objects.rows);
    if (!previous && candidates.length) return undefined;
    if (previous) {
      const old = previous.compact!;
      if (previous.done || !previous.subscribers.size || old.count !== objects.count ||
        old.rows !== objects.rows || old.totalBytes !== total || old.ordered !== objects.ordered ||
        (old.ordered && (old.bases.length !== objects.bases.length ||
          !old.bases.every((base: string, i: number): boolean => base === objects.bases[i])))) return undefined;
    } else {
      // 传统文件（含小批次）可能已有相同目标，不能因两种表示不同绕过原 owner。
      if (this.indexed_.has(objects.root)) return undefined;
    }
    const batch = previous ?? new SharedBatch();
    if (!previous) {
      batch.compact = objects;
      batch.weight = total > 0 ? total : objects.count;
      this.compact_.add(batch);
    }
    request.count = objects.count;
    request.knownBytes = total > 0;
    request.bytesTotal = Math.max(0, total);
    const slice = new SharedSlice(batch);
    // 兼容普通文件的索引迟后展开时继续保留同一逻辑切片，不会向旧订阅重复派发文件。
    slice.objects = { count: objects.count, rows: objects.rows, weight: batch.weight, known: total > 0 };
    slice.objectRoot = objects.root;
    slice.files = batch.files;
    slice.weight = batch.weight;
    request.slices.push(slice);
    request.batches.push(batch);
    batch.subscribers.add(request.view.taskId);
    return batch;
  }

  private compactFor_(root: string): SharedBatch[] {
    return Array.from(this.compact_).filter((item: SharedBatch): boolean => item.compact?.root === root);
  }

  /** 只按最终目标识别对象。即使普通请求的摘要、允许目录或来源错误，也必须参与冲突检查。 */
  private objectRoot_(path: string): string {
    if (path.length < 45) return '';
    const hash = path.substring(path.length - 40);
    if (!/^[0-9a-f]{40}$/.test(hash) || !path.endsWith('/' + hash.substring(0, 2) + '/' + hash)) return '';
    return path.substring(0, path.length - 44);
  }

  private indexBatch_(batch: SharedBatch): void {
    const keys = new Map<string, string[]>();
    for (const file of batch.files) {
      const root = this.objectRoot_(file.localPath);
      if (!root) continue;
      let rows = keys.get(root);
      if (!rows) { rows = []; keys.set(root, rows); }
      rows.push(file.localPath.substring(file.localPath.length - 40));
    }
    keys.forEach((rows: string[], root: string): void => {
      batch.indexedRows.set(root, rows.join('\n'));
      let batches = this.indexed_.get(root);
      if (!batches) { batches = new Set<SharedBatch>(); this.indexed_.set(root, batches); }
      batches.add(batch);
    });
  }

  private ownersFor_(root: string): SharedBatch[] {
    const owners = this.compactFor_(root);
    this.indexed_.get(root)?.forEach((batch: SharedBatch): void => { owners.push(batch); });
    return owners;
  }

  /** 只展开普通批次与新清单实际相交的文件。极端情况下也分段让出事件循环，提交前再核一次所有权。 */
  private async matchIndexed_(request: SharedRequest, objects: DownloadObjectBatch,
    owners: SharedBatch[], groups: ObjectSlicePlan[]): Promise<boolean> {
    let checked = 0;
    for (let i = 0; i < owners.length; i++) {
      if (owners[i].compact || !groups[i].count) continue;
      for (const row of groups[i].rows.split('\n')) {
        if (checked > 0 && checked % 64 === 0) await new Promise<void>((resolve): void => { setTimeout(resolve, 0); });
        if (request.cancelled) return false;
        const path = objects.root + '/' + row.substring(0, 2) + '/' + row.substring(0, 40);
        if (this.paths_.get(path) !== owners[i]) return false;
        const previous = this.identities_.get(path);
        const size = Number(row.substring(40));
        const member: SharedFile = { localPath: path, size: size > 0 ? size : -1, row: row, objects: objects };
        if (!previous || !this.compatible_(member, previous)) throw new Error('同一路径有不兼容的下载内容：' + path);
        checked++;
      }
    }
    return true;
  }

  /** 后台计算只持不可变输入。回到业务线程先重核完整 owner 集合，变化时重新匹配，不提交过期差集。 */
  private async splitAndSubmit_(request: SharedRequest, spec: DownloadTaskSpec,
    objects: DownloadObjectBatch): Promise<DownloadTaskView> {
    const id = request.view.taskId;
    request.planning = true;
    request.count = objects.count;
    this.requests_.set(id, request);
    this.refresh_(request);
    const fixed: DownloadTaskSpec = { name: spec.name, files: [], activityId: spec.activityId, objectBatch: objects };
    try {
      while (!request.cancelled) {
        const owners = this.ownersFor_(objects.root);
        const groups = await planSharedObjects(objects.rows, objects.count,
          owners.map((b: SharedBatch): string => b.compact?.rows ?? b.indexedRows.get(objects.root)!));
        if (request.cancelled) break;
        if (this.indexed_.has(objects.root) && !await this.matchIndexed_(request, objects, owners, groups)) continue;
        if (request.cancelled) break;
        const current = this.ownersFor_(objects.root);
        if (current.length !== owners.length || current.some((b: SharedBatch, i: number): boolean => b !== owners[i])) continue;
        for (let i = 0; i < owners.length; i++) {
          if (!groups[i].count) continue;
          if (owners[i].done || !owners[i].subscribers.size) throw new Error('公共文件的旧下载仍在收敛');
          const old = owners[i].compact;
          if (!old) continue;
          if (objects.ordered !== old.ordered || (old.ordered && (old.bases.length !== objects.bases.length ||
              !old.bases.every((base: string, j: number): boolean => base === objects.bases[j])))) {
            throw new Error('相同资源存在不兼容的下载来源顺序');
          }
        }
        let fresh: SharedBatch | undefined;
        request.knownBytes = true;
        request.bytesTotal = 0;
        for (let i = 0; i < groups.length; i++) {
          const group = groups[i];
          if (!group.count) continue;
          let batch: SharedBatch;
          if (i < owners.length) batch = owners[i];
          else {
            batch = new SharedBatch();
            batch.compact = { root: objects.root, bases: objects.bases, ordered: objects.ordered,
              rows: group.rows, count: group.count, totalBytes: group.known ? group.weight : -1 };
            batch.weight = group.weight;
            this.compact_.add(batch);
            fresh = batch;
          }
          batch.subscribers.add(id);
          const slice = new SharedSlice(batch);
          slice.objects = group;
          slice.objectRoot = objects.root;
          slice.weight = group.weight;
          request.batches.push(batch);
          request.slices.push(slice);
          request.bytesTotal += group.weight;
          request.knownBytes = request.knownBytes && group.known && Number.isSafeInteger(request.bytesTotal);
        }
        if (!request.knownBytes) request.bytesTotal = 0;
        request.planning = false;
        return this.submit_(request, fixed, fresh);
      }
      throw new Error('已取消');
    } finally {
      if (request.planning) {
        request.planning = false;
        this.requests_.delete(id);
      }
    }
  }

  /** 少量普通请求按精确路径查找在途哈希行。只展开命中的一条，不为单文件订阅建立整份路径表。 */
  private compactMatch_(member: SharedFile): SharedBatch | undefined {
    const path = member.localPath;
    const root = this.objectRoot_(path);
    if (!root) return undefined;
    const hash = path.substring(path.length - 40);
    for (const batch of this.compactFor_(root)) {
      const objects = batch.compact!;
      const start = objects.rows.startsWith(hash) ? 0 : objects.rows.indexOf('\n' + hash) + 1;
      if (start === 0 && !objects.rows.startsWith(hash)) continue;
      const next = objects.rows.indexOf('\n', start);
      const row = objects.rows.substring(start, next < 0 ? objects.rows.length : next);
      const size = Number(row.substring(40));
      const previous: SharedFile = { localPath: path, row: row, size: size > 0 ? size : -1, objects: objects };
      if (!this.compatible_(member, previous)) throw new Error('同一路径有不兼容的下载内容：' + path);
      return batch;
    }
    return undefined;
  }

  /** 检查、登记、交付可取消的逻辑 ID 在同一轮完成。只有新增部分取得物理下载任务。 */
  run(spec: DownloadTaskSpec, progress?: DownloadListener): Promise<DownloadTaskView> {
    const request = new SharedRequest();
    request.view.taskId = this.nextId_++;
    request.view.name = spec.name;
    request.view.state = 'Loading';
    request.callback = progress;
    return this.admit_(spec, request);
  }

  private admit_(spec: DownloadTaskSpec, request: SharedRequest): Promise<DownloadTaskView> {
    let files: SharedFile[];
    try {
      const objects = this.snapshot_(spec);
      if (objects) {
        for (const existing of this.ownersFor_(objects.root)) {
          if (existing.done && this.trySettle_(existing)) this.forget_(existing);
        }
        const whole = this.wholeBatch_(objects, request);
        if (whole) return this.submit_(request, spec, whole.subscribers.size === 1 ? whole : undefined);
        if (objects.count >= 64) return this.splitAndSubmit_(request, spec, objects);
      }
      files = this.members_(spec.files, objects);
    } catch (error) { return Promise.reject(error as Error); }
    request.count = files.length;
    const seen = new Set<string>();
    const matched = new Map<string, SharedBatch>();
    request.knownBytes = true;
    for (const member of files) {
      const path = member.localPath;
      if (seen.has(path)) return Promise.reject(new Error('公共下载目标重复：' + path));
      seen.add(path);
      if (member.size < 0) request.knownBytes = false;
      else request.bytesTotal += member.size;
      let old = this.paths_.get(path);
      if (!old && this.compact_.size) {
        try { old = this.compactMatch_(member); }
        catch (error) { return Promise.reject(error as Error); }
      }
      if (!old) continue;
      if (old.done && this.trySettle_(old)) { this.forget_(old); continue; }
      if (old.done || old.subscribers.size === 0) return Promise.reject(new Error('公共文件的旧下载仍在收敛：' + path));
      matched.set(path, old);
      const previous = this.identities_.get(path);
      if (!old.compact && (!previous || !this.compatible_(member, previous)))
        return Promise.reject(new Error('同一路径有不兼容的下载内容：' + path));
    }
    if (!request.knownBytes) request.bytesTotal = 0;
    const fresh = new SharedBatch();
    const byBatch = new Map<SharedBatch, SharedSlice>();
    for (const member of files) {
      const path = member.localPath;
      let batch = matched.get(path);
      if (!batch) {
        batch = fresh;
        fresh.files.push(member);
        fresh.weight += Math.max(1, member.size);
        this.paths_.set(path, batch);
        this.identities_.set(path, member);
      }
      let slice = byBatch.get(batch);
      if (!slice) {
        batch.subscribers.add(request.view.taskId);
        request.batches.push(batch);
        slice = new SharedSlice(batch);
        byBatch.set(batch, slice);
        request.slices.push(slice);
      }
      slice.files.push(member);
      slice.weight += Math.max(1, member.size);
    }
    // 哈希文件名在同一批中唯一，只有普通文件需要再剔除重名项。
    for (const slice of request.slices) {
      if (slice.whole()) continue;
      for (const file of slice.files) slice.displayNames.add(file.localPath.substring(file.localPath.lastIndexOf('/') + 1));
      for (const file of slice.batch.files) {
        if (!seen.has(file.localPath)) slice.displayNames.delete(file.localPath.substring(file.localPath.lastIndexOf('/') + 1));
      }
    }
    return this.submit_(request, spec, fresh.files.length > 0 ? fresh : undefined);
  }

  /** 两种表示共用回调、归还和取消路径，避免整批快路跳过真实的执行收敛。 */
  private submit_(request: SharedRequest, spec: DownloadTaskSpec, fresh?: SharedBatch): Promise<DownloadTaskView> {
    this.requests_.set(request.view.taskId, request);
    const completion = new Promise<DownloadTaskView>((resolve, reject): void => { request.resolve = resolve; request.reject = reject; });
    if (fresh) {
      fresh.owner = request.view.taskId;
      if (!fresh.compact) this.indexBatch_(fresh);
      const nativeSpec: DownloadTaskSpec = { name: 'shared:' + request.view.taskId + ':' + spec.name,
        files: [], activityId: spec.activityId };
      const batch = fresh.files[0]?.objects;
      if (fresh.compact) nativeSpec.objectBatch = fresh.compact;
      else if (batch) {
        nativeSpec.objectBatch = { root: batch.root, bases: batch.bases, ordered: batch.ordered, count: fresh.files.length,
          rows: fresh.files.length === batch.count ? batch.rows : fresh.files.map((item: SharedFile): string => item.row!).join('\n') };
      } else nativeSpec.files = fresh.files.map((item: SharedFile): DownloadFileSpec => item.file!);
      this.refresh_(request);
      this.execute_(fresh, nativeSpec).catch((error: Error): void => {
        fresh.error = error.message; fresh.done = true; this.notifyBatch_(fresh);
      });
    } else this.refresh_(request);
    this.finish_(request);
    return completion;
  }

  /** Native 回调只更新传输快照；每个消费者收到自己的稳定逻辑 ID。 */
  private async execute_(batch: SharedBatch, spec: DownloadTaskSpec): Promise<void> {
    try {
      if (batch.subscribers.size === 0) { batch.settled = true; return; }
      batch.view = await this.backend_.run(spec, (view: DownloadTaskView): void => {
        batch.view = view;
        this.cancelUnused_(batch);
        this.notifyBatch_(batch);
      });
    } catch (error) { batch.error = (error as Error).message; }
    finally {
      batch.done = true;
      // onComplete 不是执行栈已退出的证明。保留路径直到 Native purge 成功。
      for (let attempt = 0; !this.trySettle_(batch); attempt++) {
        if (attempt === 120 && !batch.releaseDelayed) {
          batch.releaseDelayed = true;
          AppLogger.warn('SharedDownload', '公共下载仍在收敛，继续保留等待者及父业务owner');
        }
        await this.waitForRelease_(batch.view.taskId);
      }
      if (batch.settled) this.forget_(batch);
      this.notifyBatch_(batch);
      // 最后一个消费者取消后已解除订阅，也需要通知它释放等待中的 Promise。
      this.requests_.forEach((request: SharedRequest): void => {
        if (request.batches.indexOf(batch) >= 0) this.finish_(request);
      });
    }
  }

  /** Native 释放失败/异常都保留 owner，交给有限等待或下一次显式清理重试。 */
  private trySettle_(batch: SharedBatch): boolean {
    if (batch.settled) return true;
    if (!batch.done) return false;
    try { batch.settled = batch.view.taskId <= 0 || this.backend_.purge(batch.view.taskId); }
    catch (error) { batch.settled = false; }
    return batch.settled;
  }
  /** 只移除仍指向本批次的路径，旧批次迟到收尾不能清掉新 owner。 */
  private forget_(batch: SharedBatch): void {
    this.compact_.delete(batch);
    batch.indexedRows.forEach((_rows: string, root: string): void => {
      const batches = this.indexed_.get(root);
      if (batches?.delete(batch) && batches.size === 0) this.indexed_.delete(root);
    });
    for (let file of batch.files) {
      const path = file.localPath;
      if (this.paths_.get(path) === batch) { this.paths_.delete(path); this.identities_.delete(path); }
    }
  }
  /** 按现存订阅扇出；消费者终态在 finish 中幂等处理。 */
  private notifyBatch_(batch: SharedBatch): void {
    batch.subscribers.forEach((id: number): void => {
      let request = this.requests_.get(id);
      if (request !== undefined) { this.refresh_(request); this.finish_(request); }
    });
  }
  /** 批内其他文件失败不使已成功的共享文件失败；只有完整终态清单才允许这种隔离。 */
  private failures_(request: SharedRequest): DownloadFailedFile[] {
    let failures: DownloadFailedFile[] = [];
    for (let slice of request.slices) {
      let batch = slice.batch;
      if (!batch.done || (batch.error.length === 0 && batch.view.success)) continue;
      let listed = batch.view.failedFiles;
      if (slice.objects) {
        // 部分订阅只消费属于自己的失败；没有可靠全量失败清单时保守失败，不能冒充成功。
        if (!slice.whole()) {
          if (batch.view.aborted || !listed.length ||
              batch.view.filesDone !== (batch.compact?.count ?? batch.files.length)) {
            request.view.errorMessage = batch.error || batch.view.errorMessage || '资源批次未完整结束';
            continue;
          }
          const paths = new Set<string>();
          for (const row of slice.objects.rows.split('\n')) {
            paths.add(slice.objectRoot + '/' + row.substring(0, 2) + '/' + row.substring(0, 40));
          }
          for (const item of listed) {
            if (paths.has(item.localPath)) failures.push(item);
          }
          continue;
        }
        // 整批的原生清单可以直接复用。
        if (request.slices.length === 1 && listed.length) return listed;
        for (const item of listed) failures.push(item);
        if (!listed.length) request.view.errorMessage = batch.error || batch.view.errorMessage || '资源批次准备失败';
        continue;
      }
      // Native filesDone 统计所有已终结文件，包含失败；不可再加失败数，否则会误伤成功订阅。
      let completeList = !batch.view.aborted && listed.length > 0 && batch.view.filesDone === (batch.compact?.count ?? batch.files.length);
      // 大批失败也只线性归并，防止逐文件 find 造成二次扫描。
      const byPath = new Map<string, DownloadFailedFile>();
      for (const item of listed) byPath.set(item.localPath, item);
      for (const file of slice.files) {
        const failure = byPath.get(file.localPath);
        if (failure !== undefined) failures.push(failure);
        else if (!completeList) failures.push({ localPath: file.localPath,
          basename: file.localPath.substring(file.localPath.lastIndexOf('/') + 1), triedUrls: expandedFile(file).urls,
          lastError: { kind: batch.view.errorKind || 'DownloadError', message: batch.error || batch.view.errorMessage,
            httpStatus: 0, nativeCode: 0 } });
      }
    }
    return failures;
  }
  /** 按订阅切片聚合工作量；缺大小的旧库只显示估算进度，不伪造字节总量。 */
  private refresh_(request: SharedRequest): void {
    if (request.view.finished) return;
    let total = 0; let done = 0; let speed = 0; let physicalSpeed = 0; let filesDone = 0;
    let estimated = false;
    let verifiedBytes = 0;
    let verifiedFiles = 0;
    let receivedBytes = 0;
    let cachedBytes = 0;
    let currentFiles: string[] = [];
    for (let slice of request.slices) {
      let batch = slice.batch;
      let fraction = batch.done && batch.view.success ? 1 : batch.view.progress;
      total += slice.weight; done += slice.weight * fraction;
      const wholeBatch = slice.whole();
      // 整批有真实文件计数，不能把一个大件占掉的字节比例换算成几千个“已完成”文件。
      if (wholeBatch) {
        filesDone += batch.view.filesDone;
        verifiedFiles += batch.view.verifiedFiles ?? 0;
        verifiedBytes += batch.view.verifiedBytes ?? 0;
        cachedBytes += batch.view.cachedBytes ?? 0;
        // 只由发起物理批次的订阅记录传输量；复用者不再重复宣称下载了整批。
        if (batch.owner === request.view.taskId) receivedBytes += batch.view.receivedBytes ?? 0;
      } else if (batch.done && batch.view.success) {
        filesDone += slice.count();
        verifiedFiles += slice.count();
        if (request.knownBytes) verifiedBytes += slice.weight;
      }
      // 当前Native只提供批次总量。子集消费者的逻辑速度只能按工作量估算，另存物理
      // 吞吐供诊断；不把其他消费者的全部流量伪称本订阅的精确下载速度。
      physicalSpeed += batch.view.speedBps;
      speed += batch.view.speedBps * (wholeBatch || batch.weight <= 0 ? 1 : slice.weight / batch.weight);
      estimated = estimated || !wholeBatch;
      const active = batch.view.currentFiles.length > 0 ? batch.view.currentFiles : [batch.view.currentFile];
      for (const name of active) {
        if (name.length > 0 && (wholeBatch || slice.displayNames.has(name)) && currentFiles.indexOf(name) < 0) currentFiles.push(name);
      }
    }
    request.view.verifiedBytes = verifiedBytes;
    request.view.verifiedFiles = verifiedFiles;
    request.view.receivedBytes = receivedBytes;
    request.view.cachedBytes = cachedBytes;
    request.view.filesTotal = request.count;
    request.view.filesDone = filesDone;
    // 无大小的历史 Maven 件仍可用文件权重展示进度，但不能把“权重 1”显示为真实 1 字节。
    const knownBytes = request.knownBytes;
    request.view.progressEstimated = estimated || !knownBytes;
    request.view.physicalSpeedBps = physicalSpeed;
    request.view.bytesTotal = request.bytesTotal;
    request.view.bytesDone = knownBytes && total > 0 ? request.view.bytesTotal * Math.min(1, done / total) : 0;
    request.view.progress = total > 0 ? done / total : request.planning ? 0 : 1;
    request.view.speedBps = speed;
    request.view.etaSeconds = knownBytes && speed > 0 && !estimated
      ? Math.ceil(Math.max(0, request.bytesTotal - request.view.bytesDone) / speed) : -1;
    request.view.currentFiles = currentFiles;
    request.view.currentFile = currentFiles[0] ?? '';
    try { request.callback?.(request.view); } catch (error) { /* UI 回调不能破坏传输所有权。 */ }
  }
  /** 成功/失败等待所有关联批次收敛；取消可立即退出仍被其他消费者持有的批次。 */
  private finish_(request: SharedRequest): void {
    if (request.view.finished || request.planning) return;
    if (request.cancelled) {
      if (request.batches.some((batch: SharedBatch): boolean => batch.subscribers.size === 0 && !batch.settled)) return;
      request.view.aborted = true;
      request.view.errorMessage = '已取消';
    } else {
      if (request.batches.some((batch: SharedBatch): boolean => !batch.settled)) return;
      request.view.failedFiles = this.failures_(request);
      request.view.success = request.view.failedFiles.length === 0 && !request.view.errorMessage;
      request.view.filesDone = request.count;
      request.view.errorMessage = request.view.failedFiles[0]?.lastError?.message ?? request.view.errorMessage;
    }
    request.view.finished = true;
    request.view.finishedAt = Date.now();
    request.view.durationMs = request.view.finishedAt - request.view.createdAt;
    request.view.state = request.cancelled ? 'Aborted' : request.view.success ? 'Finished' : 'Failed';
    if (request.view.success) {
      request.view.progress = 1;
      request.view.verifiedFiles = request.count;
      if (request.knownBytes) request.view.verifiedBytes = request.bytesTotal;
      request.view.bytesDone = request.view.verifiedBytes;
    }
    try { request.callback?.(request.view); } catch (error) { /* 同上。 */ }
    for (let batch of request.batches) batch.subscribers.delete(request.view.taskId);
    if (request.view.success) request.resolve(request.view);
    else request.reject(new Error(request.view.errorMessage || '公共文件下载失败'));
    // Maven 等调用者只消费 Promise，不持有 Registry adapter 来主动 purge。
    // 保留快照到当前 Promise 链读完错误详情，再在下一事件轮安全回收；purge 自身的
    // owner barrier 仍会保留未收敛批次，不能用自动回收掩盖实际在途 Native 执行。
    const id = request.view.taskId;
    setTimeout((): void => { this.purge(id); }, 0);
  }
  /** 解除消费者订阅；只有最后订阅者离开才请求 Native 取消，Promise 仍等待必要的收尾。 */
  cancel(id: number): boolean {
    let request = this.requests_.get(id);
    if (request === undefined || request.view.finished) return false;
    request.cancelled = true;
    for (let batch of request.batches) {
      batch.subscribers.delete(id);
      this.cancelUnused_(batch);
    }
    this.finish_(request);
    return true;
  }
  /** 消费者不再引用共享传输即可释放；最后消费者必须等待自己的 Native 执行真正停止。 */
  purge(id: number): boolean {
    let request = this.requests_.get(id);
    if (request === undefined) return true;
    if (!request.view.finished) return false;
    for (let batch of request.batches) {
      if (batch.subscribers.size === 0 && !this.trySettle_(batch)) return false;
      // execute_ 已在实际释放时移除路径；每位订阅者结束时不重复扫描整批。
    }
    this.requests_.delete(id);
    return true;
  }
}
