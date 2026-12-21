/**
 * 双主题的增量资源。原花岸、角色、钓具、天空和鱼群由 shore-v1 提供，本文件仅提取新增几何。
 * 输入是已确认的两主题原型源目录。顶点与索引在制作时合批，设备不执行 Three.js 或加载网页。
 */
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { mkdirSync, writeFileSync } from 'node:fs';
import { deflateSync } from 'node:zlib';
import { createHash } from 'node:crypto';

if (process.argv.length !== 4) throw Error('usage: node scripts/pack-home-lake.mjs <prototype> <output>');
const source = resolve(process.argv[2]), out = resolve(process.argv[3]);
const { bundle } = await import(pathToFileURL(join(source, 'src/tools.mjs')).href);
const code = await bundle(`
import * as T from 'three';
import {workshop} from './rig.js';
import {skiff} from './boat.js';
import {ridges} from './ridges.js';
import {landing} from './landing.js';
import {lamp} from './lantern.js';
const w=workshop(7,new T.MeshBasicMaterial(),{});
const hull=skiff(w);
ridges(w);
const beacon=landing(w);
const lamps=[lamp(w,-1.796,1.865,.448,.748),lamp(w,4.354,1.408,.926,.645,1)];
w.packed();
w.root.updateMatrixWorld(true);
globalThis.scenery={T,w,hull,beacon,lamps};
`);
new Function(code)();
const { T,w,hull,beacon,lamps } = globalThis.scenery;
delete globalThis.scenery;
const xyz = new T.Vector3(), normal = new T.Vector3(), transform = new T.Matrix4(), inv = new T.Matrix4();
const rotation = new T.Matrix3();
const vertices=[], indices=[], batches=[];
const under=(node,root)=>{ for (let v=node;v;v=v.parent) if (v===root) return true; return false; };
// 桅灯跟随船身。远岸相对岛心保存，留给横屏和竖屏不同的取景。山体使用 1/128 精度覆盖远平面。
function emit(obj,group) {
  const geo=obj.geometry,attr=geo.attributes;
  inv.identity();
  if(group===2)inv.copy(beacon.matrixWorld).invert();
  const base=inv.clone().multiply(obj.matrixWorld);
  for(let instance=0;instance<(obj.isInstancedMesh?obj.count:1);instance++){
    if(obj.isInstancedMesh){obj.getMatrixAt(instance,transform);transform.premultiply(base);}
    else transform.copy(base);
    rotation.getNormalMatrix(transform);
    const first=vertices.length;
    for(let i=0;i<attr.position.count;i++){
      xyz.fromBufferAttribute(attr.position,i).applyMatrix4(transform);
      normal.fromBufferAttribute(attr.normal,i).applyMatrix3(rotation).normalize();
      const index=obj.isInstancedMesh?instance:i;
      const rgb=attr.pigment.array,kind=attr.params.getX(index);
      const point=Buffer.alloc(16);
      for(let j=0;j<3;j++){
        const v=Math.round(xyz.getComponent(j)*(group===3?128:1024));
        if(!Number.isFinite(v)||Math.abs(v)>32767)throw new Error('lake vertex range');
        point.writeInt16LE(v,2*j);point.writeInt8(Math.round(normal.getComponent(j)*127),8+j);
        point[12+j]=rgb[index*3+j];
      }
      // 零号不作变换。157、158 是同一套骨骼缓冲末端预留的船身与远岸。
      point.writeUInt16LE([0,157,158,0][group],6);point[11]=kind;
      if(group===3){
        point[12]=Math.round(127+attr.uv.getX(i)*126);
        point[13]=Math.round(attr.uv.getY(i)*255);
        point[14]=Math.round(127+attr.params.getY(index)*126);
      }else point[15]=Math.round(attr.params.getY(index)*32)&255;
      vertices.push(point);
    }
    for (const x of geo.index.array)indices.push(first+x);
  }
}
for(let group=0;group<4;group++){
  const start=indices.length;
  w.root.traverse(obj=>{
    if(!obj.isMesh||obj.userData.effects)return;
    const k=lamps.some(v=>under(obj,v))?0:under(obj,hull.root)?1:under(obj,beacon)?2:obj.name==='lake-ranges'?3:-1;
    if(k===group)emit(obj,k);
    if(k<0)throw new Error('unassigned geometry: '+obj.name);
  });
  batches.push(indices.length-start);
}
if(batches.some(n=>!n||n%3))throw Error('invalid lake batches');
const header=[0x314b414c,1,vertices.length,indices.length,...batches];
const data=Buffer.concat([Buffer.from(new Uint32Array(header).buffer),Buffer.concat(vertices),
  Buffer.from(new Uint32Array(indices).buffer)]);
const result=Buffer.concat([Buffer.from(new Uint32Array([data.length]).buffer),deflateSync(data,{level:9})]);
mkdirSync(out,{recursive:true});writeFileSync(join(out,'shore-lake-v1.bin'),result);
console.log(JSON.stringify({vertices:vertices.length,indices:indices.length,batches,bytes:data.length,compressed:result.length,
  sha256:createHash('sha256').update(result).digest('hex')}));
