/**
 * 多个版本在同一目录使用不同的现代资源索引时，在 TaskPool 里做摘要集合求交。
 * 入参只含普通数据，没有网络和目录副作用。返回一份每个物理批次的切片，末项为新增对象。
 */
import { taskpool } from '@kit.ArkTS';

export interface ObjectSlicePlan {
  count: number;
  weight: number;
  rows: string;
  known: boolean;
}

@Concurrent
function splitObjectRows(rows: string, count: number, active: string[]): ObjectSlicePlan[] {
  const owner = new Map<string, number>();
  const existing = new Map<string, string>();
  const groups: string[][] = [];
  for (let i = 0; i < active.length; i++) {
    groups.push([]);
    for (const row of active[i].split('\n')) {
      const hash = row.substring(0, 40);
      if (owner.has(hash)) throw new Error('在途资源目标重复');
      owner.set(hash, i);
      // 普通文件只登记目标摘要，不假设内容与该摘要相同。返回交集后由原业务对象复核全部文件约束。
      if (row.length > 40) existing.set(hash, row);
    }
  }
  groups.push([]);
  const seen = new Set<string>();
  const input = rows.split('\n');
  if (input.length !== count) throw new Error('资源项数量不符');
  for (const row of input) {
    if (!/^[0-9a-f]{40}[0-9]{1,13}$/.test(row) || Number(row.substring(40)) > 1099511627776) {
      throw new Error('资源项非法');
    }
    const hash = row.substring(0, 40);
    if (seen.has(hash)) throw new Error('公共下载目标重复');
    seen.add(hash);
    const group = owner.get(hash);
    const prior = existing.get(hash);
    if (prior !== undefined && prior !== row) throw new Error('相同资源存在不兼容的内容');
    groups[group ?? active.length].push(row);
  }
  const result: ObjectSlicePlan[] = [];
  for (const group of groups) {
    let weight = 0;
    let known = true;
    for (const row of group) {
      const size = Number(row.substring(40));
      if (!size || !Number.isSafeInteger(weight + size)) known = false;
      weight += Math.max(1, size);
    }
    result.push({ count: group.length, weight: weight, rows: group.join('\n'), known: known });
  }
  return result;
}

export async function planSharedObjects(rows: string, count: number, active: string[]): Promise<ObjectSlicePlan[]> {
  return await taskpool.execute(new taskpool.Task(splitObjectRows, rows, count, active)) as ObjectSlicePlan[];
}
