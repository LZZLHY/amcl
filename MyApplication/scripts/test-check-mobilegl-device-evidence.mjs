import assert from 'node:assert/strict';
import { probeEvidence, launchEvidence, exitEvidence, swapchainEvidence, recoveryEvidence } from './check-mobilegl-device-evidence.mjs';
const commit = 'a'.repeat(40);
const probe = `MobileGL DirectVulkan 出帧探针
GIT@aaaaaaa
provider glGetString direct=0x11 proc=0x11 image=/bundle/libmobilegl.so
provider glGetIntegerv direct=0x12 proc=0x12 image=/bundle/libmobilegl.so
provider glGetError direct=0x13 proc=0x13 image=/bundle/libmobilegl.so
GPU texture content survived pbuffer -> window
GPU texture content survived window -> pbuffer
${[1,2,3,4,5].map(n => `AMCL_MOBILEGL_PRESENT successful=${n}`).join('\n')}
eglTerminate OK
✅ PASS`;
probeEvidence(probe, commit);
assert.throws(() => probeEvidence(probe + '\nMobileGL DirectVulkan 出帧探针\n[X] failed', commit));
assert.throws(() => probeEvidence(probe.replace('proc=0x11', 'proc=0x99'), commit));
assert.throws(() => probeEvidence(probe.replace('/bundle/libmobilegl.so', '/system/libGLESv3.so'), commit));
assert.throws(() => probeEvidence(probe.replace('successful=5', 'successful=4'), commit));
assert.throws(() => probeEvidence(probe.replace('eglTerminate OK', 'eglTerminate failed'), commit));
assert.throws(() => probeEvidence(probe, 'b'.repeat(40)));
const launch = '09-06 17:00 42 43 I LOG Using graphics backend OpenGL MobileGL GIT@aaaaaaa\n09-06 17:01 42 43 I LOG event=create role=presented';
launchEvidence(launch, commit);
assert.throws(() => launchEvidence(launch.replace('17:01 42', '17:01 99'), commit));
const exit = '09-06 17:00 42 43 I LOG Stopping!\n09-06 17:01 42 43 I LOG OPENHARMONY_WINDOW schema=1 event=summary swap_ok=10 swap_fail=0 makecurrent_fail=0 config_mismatch=0 input_to_auxiliary=0 presented_notify=10 presented_swap_success=10 balanced=1 lease_acquire=2 lease_release=2 aux_create_ok=1 aux_destroy=1 presented_create_ok=1 presented_destroy=1';
exitEvidence(exit);
for (const [from, to] of [['swap_fail=0', 'swap_fail=1'], ['lease_release=2', 'lease_release=1'],
  ['balanced=1', 'balanced=0'], ['Stopping!', 'Still running'], ['17:00 42', '17:00 99']]) {
  assert.throws(() => exitEvidence(exit.replace(from, to)));
}
const geometry = (width, height, transform = 'ROTATE_90') =>
  `09-06 17:00 42 43 I LOG Swapchain currentTransform = ${transform}\n09-06 17:00 42 43 I LOG Swapchain created, extent = ${width}x${height}\n`;
swapchainEvidence(geometry(320, 480) + geometry(2688, 1216));
assert.throws(() => swapchainEvidence(geometry(2688, 1216) + geometry(1216, 2688) + geometry(2688, 1216) + geometry(1216, 2688)));
swapchainEvidence(geometry(2688, 1216) + geometry(1216, 2688, 'IDENTITY'));
// 来自横屏窗口切换呈现模式的单次转置。其他进程失败和本进程成功恢复分别验证。
const once = geometry(1216, 2688) + geometry(2688, 1216);
const mismatch = '09-06 17:00 42 43 I LOG [AMCL-RESOLUTION] observed request=1 generation=2 source=1 actual=1216x2688 phase=6 reason=drawable-size-mismatch\n';
assert.throws(() => swapchainEvidence(once + mismatch), /drawable confirmation failed/);
assert.throws(() => swapchainEvidence(once + '09-06 17:00 42 44 E LOG [AMCL-RESOLUTION] reason=geometry-confirmation-timeout\n'),
  /drawable confirmation failed/);
swapchainEvidence(once + mismatch.replace('42 43', '87 43'));
swapchainEvidence(once + mismatch.replace('phase=6', 'phase=1') +
  '09-06 17:00 42 43 I LOG [AMCL-RESOLUTION] observed generation=3 source=1 actual=2688x1216 phase=3\n');
assert.throws(() => swapchainEvidence(''));
console.log('MobileGL device evidence negative controls: PASS');

// 删去失败终局后仍能单独看到逻辑宽高被反转。只检查交换链不具备确认恢复的证据。
const cut = once + '09-06 17:01 42 43 I LOG DirectVulkan: swapchain rebuilt at 1216x2688 (was 2688x1216)\n';
assert.throws(() => swapchainEvidence(cut), /unconfirmed swapchain extent reversal/);
assert.equal(swapchainEvidence(once).recovery, 'insufficient');
assert.throws(() => swapchainEvidence(cut + mismatch.replace('phase=6','phase=3 logical=2688x1216')), /reversal/);
const recovered = cut + mismatch.replace('phase=6','phase=3 logical=1216x2688');
assert.equal(swapchainEvidence(recovered).scope, 'swapchain-only');

const image = { commit, hapSha256:'b'.repeat(64), loadedSha256:'c'.repeat(64) };
const common = { activity:16300, window:66, pid:42, session:'d'.repeat(32) };
function marked(copy,order,review) {
  const id={...common,copy,review,generation:12};
  const pattern={topLeft:0x11532a,topRight:0x436627,bottomLeft:0x15111c,bottomRight:0x824145,
    scene:0x114000 + copy,hud:0x734000 + 3*copy,center:0x662114};
  const sample=stage=>({...id,stage,marks:{...pattern}});
  return {...id, order,pattern,role:'main',sequence:copy+20,result:'presented',logicalWidth:600,logicalHeight:360,
    actualWidth:600,actualHeight:360,orientation:90,expectedOrientation:90,
    source:sample('source'),back:sample('back'),screen:sample('screen')};
}
const receipt = {...image,...common,schema:1,provider:'mobilegl',before:marked(1,10,2),
  boundary:{...common,order:11,kind:'resume'},after:marked(5,12,3),
  input:{...common,order:15,review:3,generation:12,action:'menu-click',accepted:true,clickCount:1,expectedTarget:'options',actualTarget:'options'}};
assert.equal(recoveryEvidence(receipt,image).scope,'recovery');
// 在阶段间分别制造矛盾，避免最后一个可见标记或成功输入单独洗掉其它位置的错误。
const faults=[r=>delete r.boundary,r=>r.boundary.pid++,r=>r.after.pid++,r=>r.after.role='auxiliary',
  r=>r.after.copy=1,r=>r.after.sequence=1,r=>r.after.actualHeight=600,r=>r.after.review=2,
  r=>r.after.source.marks.hud--,r=>r.after.screen.marks.topLeft=0,r=>r.after.screen.marks.topRight=0,
  r=>r.after.screen.marks.bottomLeft=0,r=>r.after.screen.marks.bottomRight=0,r=>r.after.orientation=270,
  r=>r.after.back.marks.scene--,r=>r.after.screen=r.before.screen,r=>r.after.screen.stage='source',
  r=>r.before.screen.generation++,r=>r.before.source.review++,r=>r.after.screen.copy++,
  r=>r.input.accepted=false,r=>r.input.actualTarget='outside',r=>r.input.order=11,r=>r.input.clickCount++,
  r=>r.input.session='a'.repeat(32),r=>r.loadedSha256=r.hapSha256,r=>r.commit='f'.repeat(40),
  r=>r.after.result='deferred',r=>delete r.after.screen,r=>r.after.source=undefined,
  r=>{for(const v of [r.after.pattern,r.after.screen.marks,r.after.back.marks,r.after.source.marks])v.hud=r.before.pattern.hud;}];
for(const mutate of faults){
  const altered=structuredClone(receipt);mutate(altered);
  assert.throws(()=>recoveryEvidence(altered,image),Error,String(mutate));
}
console.log('PASS controlled recovery record and '+faults.length+' independent rejection checks');
