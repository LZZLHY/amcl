/** 真Core/adapter/backend有序消费证明physical一次事实加工；不替代真实硬件Gate0或游戏tick。 */
#include "../../input/delivery/look_execution.h"
#include "../../input/input_look_core_hook.h"
#include "../../input/input_state_core.h"
#include "../../input/input_interaction_order.h"
#include "../../input/amcl_input_host_descriptor.h"
#include "../../input/adapters/glfw_input_adapter.h"
#include "../../input/adapters/backend_input_bridge.h"
#include "../../platform/source_look_processor.h"
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <limits>
#include <vector>
#include <new>
// 仅在一次生产提交内计数/注入分配失败。测试验证成本不随积压线性增长，且失败不会
// 留下半份Core或Look接受；测量不包含fixture构值、诊断读取或consumer callback。
static bool counting=false;static size_t allocations=0;static int failAfter=-1;
void* operator new(std::size_t bytes){if(counting)++allocations;
    if(failAfter==0){failAfter=-1;throw std::bad_alloc();}if(failAfter>0)--failAfter;
    void* p=std::malloc(bytes?bytes:1);if(!p)throw std::bad_alloc();return p;}
void operator delete(void* p) noexcept {std::free(p);}
void operator delete(void* p,std::size_t) noexcept {std::free(p);}
#define CHECK(v) do{if(!(v)){std::fprintf(stderr,"LOOK PHYSICAL FAIL %d: %s\n",__LINE__,#v);std::exit(1);}}while(false)
using namespace amcl::input;
GlfwInputAdapter glfw;
std::vector<GlfwRelativeSinkEvent> moves;
void relative(void*,const GlfwRelativeSinkEvent& event){moves.push_back(event);}
AmclInputEvent event(uint32_t type,uint64_t epoch){AmclInputEvent value{};value.header.abiVersion=1;
    value.header.structSize=sizeof(value);value.header.eventType=type;value.header.sessionEpoch=epoch;
    value.header.source=AMCL_INPUT_SOURCE_MOUSE;value.header.deviceId=8;value.header.deviceClass=AMCL_INPUT_DEVICE_CLASS_MOUSE;return value;}
void drain(uint32_t backend){AmclBackendInputEvent out{};for(unsigned i=0;i<64;++i){const int result=amclBackendInputNextThrough(backend,&out,UINT64_MAX);
    CHECK(result>=0);if(!result)return;}CHECK(false);}
// 模拟系统窗口和原始抓取意图。路由、窗口捕获判定、聚合句柄及视角回执均使用生产代码。
#include "../../input/adapters/glfw_backend_lifecycle.h"
#include "../../input/adapters/glfw_source_plane_aggregate.h"
#include "../../input/adapters/glfw_typed_look_route.h"
#include <atomic>
#include <climits>
#define AMCL_EXTERNAL_LOG_W(...) ((void)0)
#define AMCL_EXTERNAL_LOG_E(...) ((void)0)
namespace capture {
struct GLFWwindow {
    uint64_t windowId=42;
    double cursorX=0,cursorY=0;
    GlfwBackendCaptureState inputCapture{};
    void (*cursorPosCb)(GLFWwindow*,double,double)=nullptr;
};
GLFWwindow* g_currentWindow=nullptr;
GlfwSourcePlaneAggregate g_sourcePlaneAggregate;
GlfwTypedLookRoute g_typedLookRoute;
struct Absolute {void CancelAuthorization(){}} g_typedAbsoluteRoute;
std::atomic<uint64_t> g_typedRelativeDroppedCount{0};
bool inputBridge_isGrabbing(){return true;}
void resolveTypedLookRoute(){CHECK(false);}
#include "glfw_physical.inc"
// 冷启动和已运行时分别跨过整个共享容量，捕获恢复后首笔必须交付，兄弟后端仍能读原位移。
void exercise(const AmclInputHostApiV1* api,uint64_t epoch,const AmclLookExecutionPortV1* look){
    GLFWwindow window{};
    GlfwInputAdapter adapter;
    GlfwInputSink sink{};sink.relative=typedRelativeSink;sink.capture=typedCaptureSink;
    CHECK(look->setBackendActive(1,1)==0);
    CHECK(adapter.Open(api,GlfwOhosInputMapper(),sink)==GlfwAdapterStatus::kOk);
    auto motion=event(AMCL_INPUT_EVENT_POINTER_RELATIVE,epoch);
    motion.payload.pointerRelative.rawDx=1;
    auto capture=event(AMCL_INPUT_EVENT_CAPTURE_CHANGED,epoch);
    capture.header.source=AMCL_INPUT_SOURCE_SYNTHETIC;capture.payload.capture.requested=1;
    auto pump=[&](const AmclInputEvent& item){
        CHECK(api->submitEvent(&item)==0);
        CHECK(adapter.Pump().status==GlfwAdapterStatus::kOk);
    };
    pump(capture);
    for(int i=0;i<2100;++i)pump(motion);
    CHECK(g_typedRelativeDroppedCount==2100);
    g_currentWindow=&window;
    // 窗口存在但捕获暂挂，保留 SDL 的同一笔输入，不能全局丢弃或移除同键盘资源。
    uint64_t sibling=0;
    const auto* control=amclControlDeliveryGetPortV1();
    CHECK(control->open(3,42,&sibling)==0&&look->setBackendActive(3,1)==0);
    CHECK(look->bindConsumer(sibling,0,0)==0);
    amclBackendInputSetActive(3,1);drain(3);pump(motion);
    AmclBackendInputEvent received{};
    CHECK(amclBackendInputNextThrough(3,&received,UINT64_MAX)==1&&received.eventType==AMCL_BACKEND_INPUT_EVENT_RELATIVE);
    uint64_t token=0;AmclLookEmissionV1 other{};
    CHECK(look->physicalPrefixByOrder(received.sequence,&token)==1&&look->prepare(sibling,token,&other)==1);
    CHECK(look->claim(&other)==1&&other.dx==1);
    CHECK(look->abandonPrefix(sibling,token)==AMCL_LOOK_NOT_READY);
    CHECK(look->complete(&other,AMCL_CONTROL_STATE_FINAL)==0);
    amclBackendInputSetActive(3,0);look->closeConsumer(sibling);
    CHECK(look->setBackendActive(3,0)==0);control->close(sibling);
    for(int i=0;i<2100;++i)pump(motion);
    capture.payload.capture.active=1;capture.payload.capture.reason=AMCL_INPUT_CAPTURE_REASON_GRANTED;
    pump(capture);pump(motion);CHECK(window.cursorX==1);
    window.inputCapture.rawMouseMotion=true;
    for(int i=0;i<2100;++i)pump(motion);
    CHECK(g_typedRelativeDroppedCount==6301&&window.cursorX==1);
    window.inputCapture.rawMouseMotion=false;
    pump(motion);CHECK(window.cursorX==2);
    // 模式退休已在 owner 侧撤旧前缀，再绑定同一窗口不应清空刚生成的新首帧。
    CHECK(look->publishMode(1,2,0)==0&&look->publishMode(1,3,1)==0);
    pump(motion);CHECK(window.cursorX==3);
    // 旧窗已经有基准，控制代次先变化，新窗口暂时没有捕获。这里最容易遗漏旧
    // consumer 的接收位，直到 2049 笔才会暴露。三个真实退休入口分别执行。
    for(int transition=0;transition<3;++transition){
        capture.payload.capture.active=0;capture.payload.capture.reason=AMCL_INPUT_CAPTURE_REASON_NONE;
        pump(capture);
        if(transition==0)g_sourcePlaneAggregate.BindTarget(++window.windowId);
        if(transition==1){
            CHECK(look->setBackendActive(1,0)==0);
            g_sourcePlaneAggregate.Abandon();
            CHECK(look->setBackendActive(1,1)==0);
        }
        if(transition==2)g_sourcePlaneAggregate.ClearAll({});
        const double basis=window.cursorX=100*(transition+1);
        for(int i=0;i<2100;++i)pump(motion);
        CHECK(window.cursorX==basis);
        capture.payload.capture.active=1;capture.payload.capture.reason=AMCL_INPUT_CAPTURE_REASON_GRANTED;
        pump(capture);pump(motion);CHECK(window.cursorX==basis+1);
    }
    // 真实回调允许同步换窗。在旧票返回前先给同一个控制句柄绑定新窗，
    // 迟到的确认只能结束旧调用，不能把新光标写回旧位置。
    AmclControlSnapshotV1 original{};CHECK(g_sourcePlaneAggregate.Snapshot(original));
    CHECK(api->submitEvent(&motion)==0);
    CoreObservabilityV1 queued{};CHECK(HostInputStateCore().GetObservability(&queued)==0);
    CHECK(look->physicalPrefix(queued.lastSequence,&token)==1);
    AmclLookEmissionV1 pending{};
    CHECK(look->prepare(original.consumer,token,&pending)==1&&look->claim(&pending)==1);
    g_sourcePlaneAggregate.BindTarget(++window.windowId);
    AmclLookSnapshotV1 after{};after.size=sizeof(after);
    CHECK(look->snapshot(original.consumer,&after)==AMCL_LOOK_STALE);
    CHECK(look->bindConsumer(original.consumer,777,88)==0);
    CHECK(look->validate(&pending)==AMCL_LOOK_STALE);
    CHECK(look->complete(&pending,AMCL_CONTROL_STATE_FINAL)==AMCL_LOOK_STALE);
    CHECK(look->snapshot(original.consumer,&after)==0&&after.x==777&&after.y==88&&after.stale==1);
    CHECK(adapter.Pump().status==GlfwAdapterStatus::kOk);
    pump(motion);CHECK(window.cursorX==778);
    CHECK(adapter.Close()==GlfwAdapterStatus::kOk);
    AmclControlSnapshotV1 facts{};CHECK(g_sourcePlaneAggregate.Snapshot(facts));
    look->closeConsumer(facts.consumer);CHECK(look->setBackendActive(1,0)==0);
    g_currentWindow=nullptr;
    std::puts("GLFW physical capture PASS: cold/denied/regrab/rebind/abandon/clear/late receipt");
}
}
int main(){
    const auto* api=amclInputGetHostApiV1();CHECK(amclInputHostDescriptorPublishV1(api)==0);
    uint64_t epoch=0;CHECK(api->beginSession(&epoch)==0&&api->publishFocus(1)==0);
    AmclInputSurfacePayload surface{};surface.active=1;surface.widthPx=640;surface.heightPx=480;surface.density=1;
    surface.validFields=AMCL_INPUT_SURFACE_FIELD_ALL;surface.publicationGeneration=1;CHECK(api->publishSurface(&surface)==0);
    auto context=event(AMCL_INPUT_EVENT_SURFACE_CONTEXT_CHANGED,epoch);context.header.source=AMCL_INPUT_SOURCE_SYNTHETIC;
    context.payload.surfaceContext.generation=1;context.payload.surfaceContext.windowId=42;context.payload.surfaceContext.displayId=1;
    context.payload.surfaceContext.widthPx=640;context.payload.surfaceContext.heightPx=480;context.payload.surfaceContext.density=1;
    context.payload.surfaceContext.validFields=AMCL_INPUT_SURFACE_CONTEXT_FIELD_WINDOW|AMCL_INPUT_SURFACE_CONTEXT_FIELD_DISPLAY|
        AMCL_INPUT_SURFACE_CONTEXT_FIELD_RECT|AMCL_INPUT_SURFACE_CONTEXT_FIELD_DENSITY|AMCL_INPUT_SURFACE_CONTEXT_FIELD_TRANSFORM;
    CHECK(api->submitEvent(&context)==0);
    const auto* control=amclControlDeliveryGetPortV1();CHECK(control&&amclControlDeliveryBindSessionV1(1)==0);
    const auto* look=amclLookExecutionGetPortV1();CHECK(look->bindSession(1)==0&&look->publishMode(1,1,1)==0);
    amclLookExecutionPublishV1();CHECK(amclInputOwnerLookCommitReadyV1());
    capture::exercise(api,epoch,look);
    uint64_t consumers[3]{};for(uint32_t backend=1;backend<=3;++backend){CHECK(control->open(backend,42,&consumers[backend-1])==0);
        CHECK(look->bindConsumer(consumers[backend-1],0,0)==0&&look->setBackendActive(backend,1)==0&&look->bindConsumer(consumers[backend-1],0,0)==0);}
    GlfwInputSink sink{};sink.relative=relative;const GlfwInputMapper mapper=GlfwOhosInputMapper();
    CHECK(glfw.Open(api,mapper,sink)==GlfwAdapterStatus::kOk);
    amclBackendInputSetActive(2,1);amclBackendInputSetActive(3,1);drain(2);drain(3);glfw.Pump();
    auto capture=event(AMCL_INPUT_EVENT_CAPTURE_CHANGED,epoch);capture.header.source=AMCL_INPUT_SOURCE_SYNTHETIC;
    capture.payload.capture.requested=1;capture.payload.capture.active=1;capture.payload.capture.reason=AMCL_INPUT_CAPTURE_REASON_GRANTED;
    CHECK(api->submitEvent(&capture)==0);
    glfw.Pump();drain(2);drain(3);
    const AmclLookPolicyV1 policy{sizeof(policy),1,2,.1,.5};CHECK(look->applyPolicy(3,&policy)==0);
    // 制造Coreseq/order真实分歧：private lookup绝不凭相同数值猜二者同域。
    for(unsigned i=0;i<9;++i)(void)amclInputNextInteractionOrder();
    auto motion=event(AMCL_INPUT_EVENT_POINTER_RELATIVE,epoch);motion.payload.pointerRelative.rawDx=10;motion.payload.pointerRelative.rawDy=3;
    const auto before=SourceLookPipelineSnapshot();CHECK(api->submitEvent(&motion)==0);
    const auto accepted=SourceLookPipelineSnapshot();CHECK(accepted.accepted==before.accepted+1);
    CHECK(glfw.Pump().status==GlfwAdapterStatus::kOk&&moves.size()==1);
    uint64_t token=0;CHECK(look->physicalPrefix(moves.back().sequence,&token)==1&&token);
    AmclBackendInputEvent sdl{},l2{};CHECK(amclBackendInputNextThrough(3,&sdl,UINT64_MAX)==1&&sdl.eventType==AMCL_BACKEND_INPUT_EVENT_RELATIVE);
    CHECK(amclBackendInputNextThrough(2,&l2,UINT64_MAX)==1&&l2.eventType==AMCL_BACKEND_INPUT_EVENT_RELATIVE);
    uint64_t sdlToken=0,l2Token=0;CHECK(sdl.sequence==l2.sequence&&sdl.sequence!=moves.back().sequence);
    CHECK(look->physicalPrefixByOrder(sdl.sequence,&sdlToken)==1&&look->physicalPrefixByOrder(l2.sequence,&l2Token)==1&&sdlToken==token&&l2Token==token);
    CHECK(sdl.wheelX==10&&sdl.wheelY==3&&moves.back().dx==10&&moves.back().dy==3); // 原公开raw字段保全
    CHECK(SourceLookPipelineSnapshot().accepted==accepted.accepted); // 三端领取不二次加工/推进accelerator clock
    for(uint32_t backend=1;backend<=3;++backend){AmclLookEmissionV1 out{};CHECK(look->prepare(consumers[backend-1],token,&out)==1);
        CHECK(std::abs(out.dx-20)<1e-8&&std::abs(out.dy+6)<1e-8); // physical alpha1，不继承触控滑条
        CHECK(look->claim(&out)==1&&look->complete(&out,AMCL_CONTROL_STATE_FINAL)==0);}
    // 私有memo/float边界拒绝整Core接受批，不留下前一条数学或source时钟。
    CoreObservabilityV1 coreBefore{};CHECK(HostInputStateCore().GetObservability(&coreBefore)==0);
    const auto mathBefore=SourceLookPipelineSnapshot();auto huge=motion;huge.payload.pointerRelative.rawDx=std::numeric_limits<float>::max();
    const AmclInputEvent batch[]{motion,huge};CHECK(api->submitBatch(batch,2)==AMCL_INPUT_ERROR_INVALID_ARGUMENT);
    CoreObservabilityV1 coreAfter{};CHECK(HostInputStateCore().GetObservability(&coreAfter)==0);
    CHECK(coreBefore.lastSequence==coreAfter.lastSequence&&coreBefore.accepted==coreAfter.accepted&&SourceLookPipelineSnapshot().accepted==mathBefore.accepted);
    // device removal在Core接受点立即撤原尚未cache贡献；同id新事实不认旧handle。
    CHECK(api->submitEvent(&motion)==0);CHECK(glfw.Pump().status==GlfwAdapterStatus::kOk&&moves.size()==2);
    CHECK(look->physicalPrefix(moves.back().sequence,&token)==1);
    CHECK(api->publishDeviceChange(8,AMCL_INPUT_DEVICE_REMOVED,AMCL_INPUT_DEVICE_CAP_POINTER_RELATIVE)==0);
    AmclLookEmissionV1 dropped{};CHECK(look->prepare(consumers[0],token,&dropped)==1&&dropped.dx==0&&dropped.dy==0);
    CHECK(look->claim(&dropped)==1&&look->complete(&dropped,AMCL_CONTROL_STATE_FINAL)==0);
    CHECK(api->publishDeviceChange(8,AMCL_INPUT_DEVICE_ADDED,AMCL_INPUT_DEVICE_CAP_POINTER_RELATIVE)==0);
    CHECK(api->submitEvent(&motion)==0);CHECK(glfw.Pump().status==GlfwAdapterStatus::kOk&&moves.size()==3);
    CHECK(look->physicalPrefix(moves.back().sequence,&token)==1&&look->prepare(consumers[0],token,&dropped)==1&&dropped.dx>0);
    // 单样本常见路径拒绝必须回滚，与上面的多记录batch同口径。
    CHECK(HostInputStateCore().GetObservability(&coreBefore)==0);
    const auto singleMath=SourceLookPipelineSnapshot();CHECK(api->submitEvent(&huge)==AMCL_INPUT_ERROR_INVALID_ARGUMENT);
    CHECK(HostInputStateCore().GetObservability(&coreAfter)==0);
    CHECK(coreBefore.lastSequence==coreAfter.lastSequence&&coreBefore.accepted==coreAfter.accepted&&
        SourceLookPipelineSnapshot().accepted==singleMath.accepted);
    allocations=0;counting=true;const int thinResult=api->submitEvent(&motion);counting=false;CHECK(thinResult==0);
    const size_t thin=allocations;
    for(int i=0;i<32;++i)CHECK(api->submitEvent(&motion)==0);
    allocations=0;counting=true;const int loadedResult=api->submitEvent(&motion);counting=false;CHECK(loadedResult==0);
    const size_t loaded=allocations;CHECK(loaded<=thin+4);
    // 每个实际分配点逐一失败；下一次正常样本仍可用，不借全局RESET掩盖半提交。
    size_t failurePoints=0;
    for(size_t point=0;point<loaded+4;++point){
        CHECK(HostInputStateCore().GetObservability(&coreBefore)==0);const auto originalMath=SourceLookPipelineSnapshot();
        failAfter=static_cast<int>(point);int result=0;
        try{result=api->submitEvent(&motion);}catch(...){failAfter=-1;CHECK(false);}
        const bool injected=failAfter==-1;failAfter=-1;
        // deque跨块分配数会比相邻一次多一项；实际没有触发故障时正常提交，不误报算法失败。
        if(!injected){CHECK(result==0);break;}
        if(result!=AMCL_INPUT_ERROR_RESOURCE_EXHAUSTED)std::fprintf(stderr,"injected point=%zu result=%d\n",point,result);
        CHECK(result==AMCL_INPUT_ERROR_RESOURCE_EXHAUSTED);++failurePoints;
        CHECK(HostInputStateCore().GetObservability(&coreAfter)==0);
        CHECK(coreBefore.lastSequence==coreAfter.lastSequence&&coreBefore.accepted==coreAfter.accepted&&
            SourceLookPipelineSnapshot().accepted==originalMath.accepted);
    }
    CHECK(api->submitEvent(&motion)==0);
    CHECK(failurePoints>0);
    std::printf("single MOVE allocations: light=%zu queued=%zu; failure points=%zu\n",thin,loaded,failurePoints);
    // 建立另一只鼠标的流后，交替送入两只鼠标。积压变大不能导致逐样本复制历史 prefix。
    auto second = motion; second.header.deviceId = 9;
    CHECK(api->submitEvent(&second) == AMCL_INPUT_OK);
    // 通过与真实 IME 两键/L2 单键共用的 batch 入口，独立计数并在每个分配点拒绝一次；
    // 试验前后的 held、已接收数和队列应成组提交，不能泄露已入队的第一条。
    auto down = event(AMCL_INPUT_EVENT_PHYSICAL_KEY,epoch);
    down.header.source=AMCL_INPUT_SOURCE_KEYBOARD;down.header.deviceClass=AMCL_INPUT_DEVICE_CLASS_UNKNOWN;
    down.payload.physicalKey.physicalKey=65;down.payload.physicalKey.action=AMCL_INPUT_ACTION_DOWN;
    auto up=down;up.payload.physicalKey.action=AMCL_INPUT_ACTION_UP;
    const AmclInputEvent tap[]={down,up};
    allocations=0;counting=true;const int tapStatus=api->submitBatch(tap,2);counting=false;
    CHECK(tapStatus==0);const size_t tapLight=allocations;
    for(size_t point=0;point<tapLight+3;++point){
        CHECK(HostInputStateCore().GetObservability(&coreBefore)==0);
        failAfter=static_cast<int>(point);const int status=api->submitBatch(tap,2);
        failAfter=-1;
        if(status==0)break;
        CHECK(status==AMCL_INPUT_ERROR_RESOURCE_EXHAUSTED);
        CHECK(HostInputStateCore().GetObservability(&coreAfter)==0);
        CHECK(coreBefore.lastSequence==coreAfter.lastSequence && coreBefore.accepted==coreAfter.accepted);
        CHECK(coreBefore.heldControlCount==coreAfter.heldControlCount);
    }
    allocations=0;counting=true;const auto dualBefore=api->submitEvent(&motion);counting=false;
    CHECK(dualBefore==0);const size_t dualLight=allocations;
    for(int i=0;i<24;++i)CHECK(api->submitEvent(i%2?&second:&motion)==0);
    allocations=0;counting=true;const auto dualAfter=api->submitEvent(&second);counting=false;
    CHECK(dualAfter==0 && allocations<=dualLight+4);
    std::printf("two physical streams MOVE allocations: first=%zu queued=%zu\n",dualLight,allocations);
    allocations=0;counting=true;const int tapLoaded=api->submitBatch(tap,2);counting=false;
    CHECK(tapLoaded==0 && allocations<=tapLight+4);
    std::printf("two key edges allocations: first=%zu queued=%zu\n",tapLight,allocations);
    // 三只实体指针交替输入，检查真实消费者每次收到当前设备的位移，覆盖不同归约顺序。
    const AmclLookPolicyV1 neutral{sizeof(neutral),0,1,1,0};
    CHECK(look->applyPolicy(3,&neutral)==0);
    for (const uint64_t id : {10u,8u,9u,10u}) {
        auto sample=motion;sample.header.deviceId=id;
        sample.payload.pointerRelative.rawDx=static_cast<double>(id);
        sample.payload.pointerRelative.rawDy=-static_cast<double>(id);
        CHECK(api->submitEvent(&sample)==0);
        CHECK(HostInputStateCore().GetObservability(&coreAfter)==0 && look->physicalPrefix(coreAfter.lastSequence,&token)==1);
        AmclLookEmissionV1 output{};
        CHECK(look->prepare(consumers[0],token,&output)==1 && output.dx==id && output.dy==-static_cast<double>(id));
        CHECK(look->claim(&output)==1 && look->complete(&output,AMCL_CONTROL_STATE_FINAL)==0);
    }
    // 新inactive surface即便保留metadata也不能登记新的look流，capture不代理活surface。
    surface.active=0;CHECK(api->publishSurface(&surface)==0);AmclInputLookCoreResourceV1 unavailable{};
    CHECK(amclInputOwnerReadLookResourceV1(&unavailable)==0);
    std::puts("LOOK PHYSICAL PASS: actual Core+three adapters/order-vs-core/memo once/batch rollback/device/inactive surface");
}
