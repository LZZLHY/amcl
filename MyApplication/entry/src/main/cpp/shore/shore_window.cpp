// 该库只由首页后台线程在取得自有 surfaceId 后加载。禁止交换游戏的 NativeWindow、
// 修改系统符号查找顺序，或在析构时 eglTerminate 同进程仍可能使用的默认 display。
#include "shore_session.h"
#include "shore_renderer.h"
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <native_window/external_window.h>
#include <hilog/log.h>
#include <pthread.h>

namespace amcl::shore {
namespace {
using Clock=std::chrono::steady_clock;
using Ms=std::chrono::milliseconds;
float Seconds(Clock::duration dt){return std::chrono::duration<float>(dt).count();}
struct Window {
    OHNativeWindow* window{};
    EGLDisplay display{EGL_NO_DISPLAY};
    EGLContext context{EGL_NO_CONTEXT};
    EGLSurface surface{EGL_NO_SURFACE};
    EGLConfig config{};
    Renderer renderer;
    bool current{};

    bool Connect(uint64_t id){
        if(OH_NativeWindow_CreateNativeWindowFromSurfaceId(id,&window)!=0||!window)return false;
        display=eglGetDisplay(EGL_DEFAULT_DISPLAY);
        if(display==EGL_NO_DISPLAY||!eglInitialize(display,nullptr,nullptr)||!eglBindAPI(EGL_OPENGL_ES_API))return false;
        const EGLint attrs[]={EGL_SURFACE_TYPE,EGL_WINDOW_BIT,EGL_RENDERABLE_TYPE,EGL_OPENGL_ES3_BIT_KHR,
            EGL_RED_SIZE,8,EGL_GREEN_SIZE,8,EGL_BLUE_SIZE,8,EGL_ALPHA_SIZE,8,EGL_DEPTH_SIZE,16,EGL_NONE};
        EGLint n=0;
        if(!eglChooseConfig(display,attrs,&config,1,&n)||!n)return false;
        const EGLint es[]={EGL_CONTEXT_CLIENT_VERSION,3,EGL_NONE};
        context=eglCreateContext(display,config,EGL_NO_CONTEXT,es);
        return context!=EGL_NO_CONTEXT;
    }
    // 只在首帧、尺寸失效或交换后尚未收敛时调用。GET 参数顺序是高、宽，SET 则是宽、高。
    bool Size(const State& state,bool retry){
        const Budget sz=BufferSize(state.width,state.height);
        if(!sz.width||!sz.height)return false;
        int32_t w=0,h=0;
        const bool known=OH_NativeWindow_NativeWindowHandleOpt(window,GET_BUFFER_GEOMETRY,&h,&w)==0;
        if(retry||!known||w!=sz.width||h!=sz.height){
            if(OH_NativeWindow_NativeWindowHandleOpt(window,SET_BUFFER_GEOMETRY,sz.width,sz.height)!=0)return false;
            OH_LOG_Print(LOG_APP,LOG_INFO,0x0000,"AMCL.Shore",
                "fit queue=%{public}dx%{public}d target=%{public}dx%{public}d retry=%{public}d",
                w,h,sz.width,sz.height,int(retry));
        }
        return renderer.Resize(sz.width,sz.height);
    }
    // 驱动可能到交换后才换用新缓冲。实际尺寸仍旧时重提一次，读不到有效值不猜测屏幕大小。
    bool MatchesSurface() const {
        EGLint w=0,h=0;
        if(!eglQuerySurface(display,surface,EGL_WIDTH,&w)||!eglQuerySurface(display,surface,EGL_HEIGHT,&h))return false;
        OH_LOG_Print(LOG_APP,LOG_INFO,0x0000,"AMCL.Shore",
            "fit drawable=%{public}dx%{public}d viewport=%{public}dx%{public}d",w,h,renderer.width,renderer.height);
        return w==renderer.width&&h==renderer.height;
    }
    ~Window(){
        if(current){renderer.Release();eglMakeCurrent(display,EGL_NO_SURFACE,EGL_NO_SURFACE,EGL_NO_CONTEXT);}
        if(surface!=EGL_NO_SURFACE)eglDestroySurface(display,surface);
        if(context!=EGL_NO_CONTEXT)eglDestroyContext(display,context);
        if(display!=EGL_NO_DISPLAY)eglReleaseThread();
        if(window)OH_NativeWindow_DestroyNativeWindow(window);
    }
};
bool DrawLoop(Session& s){
    pthread_setname_np(pthread_self(),"AMCL.Shore");
    State state;
    {std::lock_guard<std::mutex> guard(s.lock);state=s.latest;}
    const auto opening=Clock::now();
    Window host;
    if(s.closing||!host.Connect(s.surface))return false;
    const Budget initial=BufferSize(state.width,state.height);
    if(!initial.width||!initial.height)return false;
    if(OH_NativeWindow_NativeWindowHandleOpt(host.window,SET_BUFFER_GEOMETRY,initial.width,initial.height)!=0)return false;
    host.surface=eglCreateWindowSurface(host.display,host.config,reinterpret_cast<EGLNativeWindowType>(host.window),nullptr);
    if(host.surface==EGL_NO_SURFACE||!eglMakeCurrent(host.display,host.surface,host.surface,host.context))return false;
    host.current=true;
    if(s.closing||!host.renderer.Create(s.archive.data(),s.archive.size(),s.lake.data(),s.lake.size()))return false;
    std::vector<uint8_t>().swap(s.archive);
    std::vector<uint8_t>().swap(s.lake);
    auto previous=Clock::now(),interaction=previous-Ms(3000),deadline=previous,earliest=previous;
    float elapsed=.195f,mean=0;
    State drawn;bool first=true;
    bool waitingForFirst=true;
    // 只记录尺寸同步和可见周期的关键事件。计时含交换缓冲，不冒充 GPU 时间。
    unsigned frames=0;
    float submitMs=0;
    bool sleeping=false,retrySize=false;
    while(s.Next(state,first,deadline,earliest,retrySize||host.renderer.pose.view.Moving())){
        const bool changed=first||state.serial!=drawn.serial;
        if(!state.visible){
            if(!sleeping&&!waitingForFirst)OH_LOG_Print(LOG_APP,LOG_INFO,0x0000,"AMCL.Shore",
                "pause frames=%{public}u meanSubmitMs=%{public}.2f",frames,submitMs/std::max(1u,frames));
            host.renderer.EndFade();
            retrySize=false;sleeping=true;previous=Clock::now();first=false;continue;
        }
        const auto start=Clock::now();
        const bool resumed=sleeping;
        if(sleeping){previous=start;sleeping=false;}
        if(changed)interaction=start;
        // 动画与镜头共用一个时钟源。暂停、切页期间的墙钟时间不累加到鱼群或镜头。
        const float dt=first||resumed?0.f:std::min(.123f,Seconds(start-previous));
        if(!state.input.still&&!drawn.input.still)elapsed+=dt;
        previous=start;
        const bool syncSize=state.surfaceDirty||retrySize;
        if(syncSize&&!host.Size(state,retrySize&&!state.surfaceDirty))return false;
        // 显示开关只改索引范围，主题、光照和挥竿都不应重做外层网格。
        // 等待网络皮肤时可以提前画湖景，但不为看不见的人物构造默认网格。
        const bool entering=drawn.input.hidePlayer&&!state.input.hidePlayer;
        const bool skinChanged=!state.input.hidePlayer&&(waitingForFirst||entering||
            state.skin!=drawn.skin||state.input.slim!=drawn.input.slim);
        const bool appearanceChanged=skinChanged||state.input.hidePlayer!=drawn.input.hidePlayer||
            state.input.baseOnly!=drawn.input.baseOnly;
        if(!appearanceChanged&&!resumed&&!syncSize&&drawn.visible&&!state.input.still&&mean<28.f&&
           drawn.width==state.width&&drawn.height==state.height&&
           (drawn.input.boat!=state.input.boat||drawn.input.lighting!=state.input.lighting)){
            host.renderer.BeginFade(drawn.input,elapsed);
        }
        if(skinChanged){
            host.renderer.Skin(state.skin?state.skin->pixels.data():nullptr,state.skin?state.skin->size:0,
                               state.skin&&state.input.slim,false,state.skin&&state.skin->premultiplied);
            // 慢网时只从已显示的纯湖景过渡到本人。开屏遮挡、暂停、载荷过高或尺寸变化时省去复制。
            if(entering&&state.skin&&host.renderer.skinCount&&drawn.visible&&!resumed&&!syncSize&&
               !drawn.input.still&&!state.input.still&&mean<28.f&&drawn.input.boat==state.input.boat&&
               drawn.input.lighting==state.input.lighting){
                host.renderer.BeginFade(drawn.input,elapsed);
            }
        }
        if(s.closing)break;
        host.renderer.Render(state.input,elapsed,changed,dt);
        if(s.closing||!eglSwapBuffers(host.display,host.surface))return false;
        // 静态壁纸也必须能补交一帧。持续异常最多重试一次，避免轮询使暂停状态空转。
        const bool fits=!syncSize||host.MatchesSurface();
        retrySize=!fits&&state.surfaceDirty;
        // 只有真正交换过、尺寸对齐的当前快照能触发交接。静止预绘完成后 Next 直接休眠。
        if(fits&&(changed||syncSize)){
            s.Presented(state,!state.input.hidePlayer&&host.renderer.skinCount>0);
        }
        const auto end=Clock::now();
        const float cost=1000*Seconds(end-start);
        ++frames;submitMs+=cost;
        // 只在首帧或用户切换时记录已交换的主题与时段，不输出皮肤和账号标识。
        if(waitingForFirst||drawn.input.boat!=state.input.boat||drawn.input.lighting!=state.input.lighting){
            OH_LOG_Print(LOG_APP,LOG_INFO,0x0000,"AMCL.Shore",
                "scene=%{public}s light=%{public}d still=%{public}d compact=%{public}d",
                state.input.boat?"boat":"meadow",state.input.lighting,int(state.input.still),int(state.input.compact));
        }
        if(waitingForFirst){
            const auto buffer=BufferSize(state.width,state.height);
            OH_LOG_Print(LOG_APP,LOG_INFO,0x0000,"AMCL.Shore",
                "firstMs=%{public}.2f buffer=%{public}dx%{public}d still=%{public}d player=%{public}d fit=%{public}d",
                1000*Seconds(end-opening),buffer.width,buffer.height,int(state.input.still),
                int(!state.input.hidePlayer&&host.renderer.skinCount>0),int(fits));
        }
        first=false;waitingForFirst=false;drawn=state;
        mean=.826f*mean+.174f*cost;
        const int gap=IntervalMs(true,false,false,Seconds(start-interaction),mean);
        // 高刷新率屏的触摸事件可远多于每秒 30 次。高负载时，交互也遵守降档后的预算。
        earliest=std::max(start+Ms(IntervalMs(true,false,false,0,mean)),end+Ms(2));
        deadline=std::max(start+Ms(gap),earliest);
    }
    OH_LOG_Print(LOG_APP,LOG_INFO,0x0000,"AMCL.Shore",
        "release frames=%{public}u meanSubmitMs=%{public}.2f",frames,submitMs/std::max(1u,frames));
    return true;
}
}
extern "C" __attribute__((visibility("default"))) void AmclShoreRunV1(Session* session){
    if(!DrawLoop(*session)&&!session->closing){
        OH_LOG_Print(LOG_APP,LOG_WARN,0x0000,"AMCL.Shore","scene unavailable, EGL %{public}x",eglGetError());
    }
    session->status=-1;
}
} // namespace amcl::shore
