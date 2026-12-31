// 实际辅助SDL状态机的顺序/身份负例；不替代EGL、broker或SDK接线实证。
#include "../../platform/sdl_aux_runtime_policy.h"
#include "test_check.h"
#include <cstdio>
using amcl::graphics::SdlAuxRuntimePolicy;
static AmclSdlAuxRequestV1 proof(uint64_t pid=11) {
    AmclSdlAuxRequestV1 p{};p.structSize=sizeof(p);p.abiVersion=1;p.processId=pid;
    p.display=reinterpret_cast<void*>(1);p.context=reinterpret_cast<void*>(2);
    p.drawSurface=reinterpret_cast<void*>(3);p.nativeWindow=reinterpret_cast<void*>(4);
    p.contextPermit=5;p.presentationToken=6;p.generation=7;p.resourceEpoch=8;return p;
}
int main() {
    SdlAuxRuntimePolicy launch;
    AMCL_TEST_CHECK(launch.configure(0,20,30)==AMCL_SDL_AUX_INVALID);
    AMCL_TEST_CHECK(launch.configure(11,20,30)==AMCL_SDL_AUX_FIRST);
    AMCL_TEST_CHECK(launch.configure(11,20,30)==AMCL_SDL_AUX_READY);
    AMCL_TEST_CHECK(launch.configure(11,21,30)==AMCL_SDL_AUX_CHANGED);
    AMCL_TEST_CHECK(launch.claim(12,20,20,30,100,false)==AMCL_SDL_AUX_WRONG_PID);
    AMCL_TEST_CHECK(launch.claim(11,20,20,31,100,false)==AMCL_SDL_AUX_CHANGED);
    AMCL_TEST_CHECK(launch.claim(11,20,21,30,100,false)==AMCL_SDL_AUX_CHANGED);
    AMCL_TEST_CHECK(launch.claim(11,21,20,30,100,true)==AMCL_SDL_AUX_UNPROVEN);
    AMCL_TEST_CHECK(launch.claim(11,20,20,30,100,false)==AMCL_SDL_AUX_FIRST);
    AMCL_TEST_CHECK(launch.claim(11,20,20,30,100,false)==AMCL_SDL_AUX_READY);
    AMCL_TEST_CHECK(launch.claim(11,20,20,30,101,true)==AMCL_SDL_AUX_FOREIGN_INSTANCE);
    AMCL_TEST_CHECK(launch.claim(11,21,20,30,100,true)==AMCL_SDL_AUX_WRONG_THREAD);
    AMCL_TEST_CHECK(launch.quit(11,21,30,100)==AMCL_SDL_AUX_WRONG_THREAD);
    AMCL_TEST_CHECK(launch.quit(11,20,31,100)==AMCL_SDL_AUX_FOREIGN_INSTANCE);
    AMCL_TEST_CHECK(launch.quit(11,20,30,101)==AMCL_SDL_AUX_FOREIGN_INSTANCE);
    AMCL_TEST_CHECK(launch.quit(11,20,30,100)==AMCL_SDL_AUX_READY);
    AMCL_TEST_CHECK(launch.quit(11,20,30,100)==AMCL_SDL_AUX_READY);
    AMCL_TEST_CHECK(launch.claim(11,20,20,30,100,true)==AMCL_SDL_AUX_RETIRED);
    AMCL_TEST_CHECK(launch.configure(11,20,30)==AMCL_SDL_AUX_RETIRED);

    SdlAuxRuntimePolicy render;AMCL_TEST_CHECK(render.configure(11,20,30)==AMCL_SDL_AUX_FIRST);
    auto p=proof();AMCL_TEST_CHECK(render.publishVerified(proof(12),21)==AMCL_SDL_AUX_WRONG_PID);
    auto bad=p;bad.contextPermit=0;AMCL_TEST_CHECK(render.publishVerified(bad,21)==AMCL_SDL_AUX_INVALID);
    AMCL_TEST_CHECK(render.publishVerified(p,21)==AMCL_SDL_AUX_READY);
    AMCL_TEST_CHECK(render.pendingProof(21) && !render.pendingProof(22));
    AMCL_TEST_CHECK(render.claim(11,21,20,30,200,false)==AMCL_SDL_AUX_UNPROVEN);
    AMCL_TEST_CHECK(render.claim(11,22,20,30,200,true)==AMCL_SDL_AUX_UNPROVEN);
    render.revoke(p.context,p.contextPermit+1);AMCL_TEST_CHECK(render.pendingProof(21));
    render.revoke(p.context,p.contextPermit);AMCL_TEST_CHECK(!render.pendingProof(21));
    AMCL_TEST_CHECK(render.claim(11,21,20,30,200,true)==AMCL_SDL_AUX_UNPROVEN);
    AMCL_TEST_CHECK(render.publishVerified(p,21)==AMCL_SDL_AUX_READY);
    AMCL_TEST_CHECK(render.claim(11,21,20,30,200,true)==AMCL_SDL_AUX_FIRST);
    render.revoke(p.context,p.contextPermit);
    // 准入后临时解绑不剥夺同一SDK线程，第二个候选和第二映像仍无法进入。
    AMCL_TEST_CHECK(render.claim(11,21,20,30,200,false)==AMCL_SDL_AUX_READY);
    AMCL_TEST_CHECK(render.claim(11,20,20,30,200,true)==AMCL_SDL_AUX_WRONG_THREAD);
    AMCL_TEST_CHECK(render.claim(11,21,20,30,201,true)==AMCL_SDL_AUX_FOREIGN_INSTANCE);
    AMCL_TEST_CHECK(render.retireSession(11,21,30)==AMCL_SDL_AUX_WRONG_THREAD);
    AMCL_TEST_CHECK(render.retireSession(12,20,30)==AMCL_SDL_AUX_WRONG_PID);
    AMCL_TEST_CHECK(render.retireSession(11,20,31)==AMCL_SDL_AUX_CHANGED);
    AMCL_TEST_CHECK(render.retireSession(11,20,30)==AMCL_SDL_AUX_READY);
    AMCL_TEST_CHECK(render.claim(11,21,20,30,200,true)==AMCL_SDL_AUX_RETIRED);
    // 无窗口制品已核身份后，首个消费线程可接管自己的 SDL；同会话的其它线程/映像始终被拒绝。
    SdlAuxRuntimePolicy controller;
    AMCL_TEST_CHECK(controller.configure(11,20,30,3,0,true)==AMCL_SDL_AUX_INVALID);
    AMCL_TEST_CHECK(controller.configure(11,20,30,3,5,true)==AMCL_SDL_AUX_FIRST);
    AMCL_TEST_CHECK(controller.configure(11,20,30,3,5,false)==AMCL_SDL_AUX_CHANGED);
    AMCL_TEST_CHECK(controller.claim(11,25,20,30,300,false)==AMCL_SDL_AUX_FIRST);
    AMCL_TEST_CHECK(controller.claim(11,20,20,30,300,false)==AMCL_SDL_AUX_WRONG_THREAD);
    AMCL_TEST_CHECK(controller.claim(11,25,20,30,301,false)==AMCL_SDL_AUX_FOREIGN_INSTANCE);
    AMCL_TEST_CHECK(controller.retireSession(11,20,30)==AMCL_SDL_AUX_READY);
    AMCL_TEST_CHECK(controller.claim(11,25,20,30,300,false)==AMCL_SDL_AUX_RETIRED);
    AmclSdlAuxResultV1 result{};render.describe(AMCL_SDL_AUX_RETIRED,result);
    AMCL_TEST_CHECK(result.abiVersion==1 && result.structSize==sizeof(result) && result.ownerThreadId==21 &&
           result.launchThreadId==20 && result.sessionId==30 && result.instanceCookie==200 && result.proofGeneration>0);
    std::puts("SDL auxiliary policy: identity, launch/render candidates, unique instance and retirement passed");
}
