/**
 * 从已验收的浅湾原型导出真实三维网格与分节骨骼轨迹；生成物是随包入库的只读资源。
 * 制作人员显式传入原型源目录和输出目录。手机不加载 JS 引擎、HTML、Three 或录像。
 * 几何从程序化模型提取，色彩与材质 ID 保留，坐标使用 1/1024 世界单位精度。
 */
import { mkdirSync, writeFileSync, readFileSync } from 'node:fs';
import { resolve, join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { deflateSync } from 'node:zlib';
if (process.argv.length !== 4) throw Error('usage: node scripts/pack-home-shore.mjs <shallows> <output>');
const source = resolve(process.argv[2]), out = resolve(process.argv[3]);
const { bundle, sharp } = await import(pathToFileURL(join(source, 'src/tools.mjs')).href);
const script = await bundle(`
import * as T from 'three'
import {workshop} from './rig.js'
import {landing} from './bank.js'
import {wildlife} from './wildlife.js'
import {pondLife} from './koi.js'
import {tackle} from './tackle.js'
const w=workshop(7,new T.MeshBasicMaterial(),{fins:{value:[new T.Vector4(),new T.Vector4()]}})
landing(w)
const animals=wildlife(w),fish=pondLife(w)
const marker=w.root.children.length
const gear=tackle(w)
const pivot=w.root.children[marker]
w.packed()
globalThis.sceneArchive={T,w,animals,fish,gear,pivot}
`);
new Function(script)();
const { T, w, animals, fish, gear, pivot } = globalThis.sceneArchive;
delete globalThis.sceneArchive;
const pieces = [], joints = new Map(), ids = [];
const isInside = (node, parent) => { for (let v = node; v; v = v.parent) if (v === parent) return true; return false; };
// 0 是固定地形，1、2 是鱼竿和浮漂，3–12 是运行时按皮肤选择构建的角色。
function identify(obj) {
  if (isInside(obj, pivot)) return [1, isInside(obj, pivot.children[0]) ? 3 : 2];
  if (isInside(obj, gear.bob)) return [2, 1];
  let type = 0;
  if (isInside(obj, fish.actors[0].fish)) type = 1;
  else if (isInside(obj, fish.actors[1].fish)) type = 2;
  else if (animals.gulls.some(g => isInside(obj, g))) type = 3;
  else if (animals.birds.some(g => isInside(obj, g))) type = 4;
  else if (animals.insects.some(g => isInside(obj, g))) type = 5;
  else if (w.patches.some(g => isInside(obj, g))) type = 6;
  if (!type) return [0, 0];
  if (!joints.has(obj.parent)) { joints.set(obj.parent, 13 + ids.length); ids.push(type); }
  return [joints.get(obj.parent), type <= 2 ? 4 : 1];
}
w.root.updateMatrixWorld(true);
w.root.traverse(obj => {
  if (!obj.isMesh || obj.userData.effects || obj.name === 'silk-line') return;
  const [bone, draw] = identify(obj);
  pieces.push({ obj, bone, draw });
});
if (joints.size + 13 > 192) throw Error('joint budget');
const verts = [], elements = [], batches = [], p = new T.Vector3(), n = new T.Vector3();
const a = new T.Matrix4(), norm = new T.Matrix3(), scale = 1024;
function mesh(obj, bone) {
  const geometry = obj.geometry, data = geometry.attributes;
  const baseMat = bone === 0 ? obj.matrixWorld : bone === 1 ? pivot.matrixWorld.clone().invert().multiply(obj.matrixWorld)
    : bone === 2 ? gear.bob.matrixWorld.clone().invert().multiply(obj.matrixWorld) : obj.matrix;
  for (let j = 0; j < (obj.isInstancedMesh ? obj.count : 1); j++) {
    if (obj.isInstancedMesh) { obj.getMatrixAt(j, a); a.premultiply(baseMat); }
    else a.copy(baseMat);
    // 只导出支持的视域及镜面、投影会用到的近邻地形。去掉侧后方不会出现在镜头里的延伸块。
    if (!bone && Math.abs(a.elements[12]) > 20) continue;
    norm.getNormalMatrix(a);
    const base = verts.length;
    const index = geometry.index.array;
    for (let k = 0; k < data.position.count; ++k) {
      p.fromBufferAttribute(data.position, k).applyMatrix4(a);
      n.fromBufferAttribute(data.normal, k).applyMatrix3(norm).normalize();
      const l = obj.isInstancedMesh ? j : k;
      const rgb = data.pigment.array, tag = data.params.array;
      const pos = [p.x,p.y,p.z].map(v => Math.round(v * scale));
      if (pos.some(v => Math.abs(v) > 32766)) throw Error('vertex range');
      const v=Buffer.alloc(16);
      for(let t=0;t<3;t++){v.writeInt16LE(pos[t],t*2);v.writeInt8(Math.round(n.getComponent(t)*127),8+t);v[12+t]=rgb[l*3+t]}
      v.writeUInt16LE(bone,6);v[11]=Math.round(tag[l*2]);v[15]=Math.round(tag[l*2+1]*32)&255;
      verts.push(v);
    }
    for(let k=0;k<index.length;k++)elements.push(base+index[k]);
  }
}
for (let d=0;d<5;d++) {
  const begin=elements.length;
  for(const v of pieces)if(v.draw===d)mesh(v.obj,v.bone);
  batches.push(elements.length-begin);
}
// 动作轨道仅保存各骨骼变换，不烘焙画面。运行时在关键帧间插值并叠加用户交互。
const frames=432,seconds=27,count=joints.size;
const keys=Buffer.alloc(count*frames*24);
const rowIndex=[0,4,8,12,1,5,9,13,2,6,10,14];
function pose(t){
  for(const f of w.frames)f(t,0,true);
  fish.step(t,0);
  w.root.updateMatrixWorld(true);
}
for(let f=0;f<frames;f++){
  const time=f*seconds/frames;
  for(const [kind,t] of [[0,time],[2,time*32.7/seconds],[3,time*2*Math.PI/.091/seconds]]){
    pose(t);
    for(const [node,bone] of joints){
      const i=bone-13,category=ids[i];
      if((category===2?2:category===3?3:0)!==kind)continue;
      const m=node.matrixWorld.elements;
      const offset=(f*count+i)*24;
      for(let j=0;j<12;j++){
        const n=Math.round(m[rowIndex[j]]*(j%4===3?1536:8192));
        if(Math.abs(n)>32767)throw Error('bad bone');
        keys.writeInt16LE(n,offset+j*2);
      }
    }
  }
}
// 非周期小动作在尾部柔和接回起始姿势。鱼与海鸥的大循环已在各自周期中闭合。
for(let i=0;i<count;i++)if(ids[i]>=4){
  for(let j=0;j<12;j++){
    const delta=keys.readInt16LE(i*24+j*2)-keys.readInt16LE(((frames-1)*count+i)*24+j*2);
    for(let f=frames-14;f<frames;f++){
      const off=(f*count+i)*24+j*2,u=(f-(frames-14))/14;
      keys.writeInt16LE(Math.round(keys.readInt16LE(off)+delta*u*u*(3-2*u)),off);
    }
  }
}
async function imageData(src,width,height,alpha=false){
  const buf=await sharp(src).resize(width,height,{fit:'fill'}).ensureAlpha().raw().toBuffer();
  if(alpha)return buf;
  const res=Buffer.alloc(width*height*2);
  for(let i=0;i<width*height;i++)res.writeUInt16LE(((buf[i*4]>>3)<<11)|((buf[i*4+1]>>2)<<5)|(buf[i*4+2]>>3),i*2);
  return res;
}
const skyW=768,skyH=432;
const head=[0x314C4853,1,verts.length,elements.length,count,frames,seconds,skyW,skyH,...batches];
const bytes=Buffer.concat([Buffer.from(new Uint32Array(head).buffer),Buffer.from(ids),keys,Buffer.concat(verts),
  Buffer.from(new Uint32Array(elements).buffer),await imageData(join(source,'assets/skin-0.png'),64,64,true),
  ...await Promise.all(['spring','coast'].map(k=>imageData(join(source,'../journey/assets',k+'.webp'),skyW,skyH)))]);
const result=Buffer.concat([Buffer.from(new Uint32Array([bytes.length]).buffer),deflateSync(bytes,{level:9})]);
mkdirSync(out,{recursive:true});writeFileSync(join(out,'shore-v1.bin'),result);
console.log(JSON.stringify({count,frames,vertices:verts.length,batches,bytes:bytes.length,compressed:result.length,ids}));
