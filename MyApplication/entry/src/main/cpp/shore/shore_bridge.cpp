// 仅对首页专用 ArkUI 控制器暴露通道，游戏 XComponent 的回调、上下文和窗口所有权完全独立。
#include "shore_session.h"
#include <napi/native_api.h>
#include <dlfcn.h>
#include <charconv>
#include <cmath>
#include <cstring>
#include <thread>
#include <unordered_map>

namespace amcl::shore {
namespace {
using Channel=std::shared_ptr<Session>;
struct Owner {napi_env env;Channel session;};
std::mutex registryLock;
std::unordered_map<uint32_t,Owner> registry;
uint32_t nextId=0;
napi_value Number(napi_env env,int value){
    napi_value n=nullptr;napi_create_int32(env,value,&n);return n;
}
double Read(napi_env env,napi_value value){
    double d=0;return value&&napi_get_value_double(env,value,&d)==napi_ok&&std::isfinite(d)?d:0;
}
bool Bytes(napi_env env,napi_value value,const uint8_t*& data,size_t& len){
    napi_typedarray_type type;void* ptr=nullptr;
    if(napi_get_typedarray_info(env,value,&type,&len,&ptr,nullptr,nullptr)!=napi_ok||
       type!=napi_uint8_array||!ptr)return false;
    data=static_cast<const uint8_t*>(ptr);return true;
}
// 注册项由渲染线程在 EGL 和 NativeWindow 析构后移除。关闭中的通道仍计入容量，不能重复绑定。
Channel Find(napi_env env,napi_value v,bool retire=false){
    uint32_t id=0;
    if(!v||napi_get_value_uint32(env,v,&id)!=napi_ok)return {};
    std::lock_guard<std::mutex> guard(registryLock);
    auto it=registry.find(id);
    if(it==registry.end()||it->second.env!=env||it->second.session->closing)return {};
    auto channel=it->second.session;
    if(retire){it->second.env=nullptr;channel->Close();}
    return channel;
}
void Cleanup(void* context){
    std::lock_guard<std::mutex> guard(registryLock);
    for(auto& pair:registry){
        if(pair.second.env!=context)continue;
        pair.second.env=nullptr;
        pair.second.session->Close();
    }
}
void ThreadMain(uint32_t token,Channel channel){
    // 延迟 dlopen；引擎仅依赖系统 EGL/GLES。常驻句柄不在游戏线程卸载，退出时仅释放自己的 GL 对象。
    static void* const library=dlopen("libamcl_shore.so",RTLD_NOW|RTLD_LOCAL);
    static const auto run=library?reinterpret_cast<Run>(dlsym(library,"AmclShoreRunV1")):nullptr;
    if(run&&!channel->closing)run(channel.get());
    channel->status=-1;
    // 这里不再访问 ArkTS 环境。迟到退出只能释放自己持有的精确通道。
    std::lock_guard<std::mutex> guard(registryLock);
    auto it=registry.find(token);
    if(it!=registry.end()&&it->second.session==channel)registry.erase(it);
}
// NAPI 只复制一次受限资源及偶发账号纹理，不持有 ArkTS 对象、像素指针或 Ability。
napi_value Open(napi_env env,napi_callback_info info){
    size_t argc=6;napi_value a[6]{};
    napi_get_cb_info(env,info,&argc,a,nullptr,nullptr);
    if(argc!=6)return Number(env,0);
    char id[32]{};size_t len=0;
    if(napi_get_value_string_utf8(env,a[0],id,sizeof(id),&len)!=napi_ok||len==0||len>20)return Number(env,0);
    uint64_t surface=0;const auto parse=std::from_chars(id,id+len,surface);
    if(parse.ec!=std::errc{}||parse.ptr!=id+len||!surface)return Number(env,0);
    const uint8_t* ptr=nullptr;size_t bytes=0;
    if(!Bytes(env,a[1],ptr,bytes)||bytes<56||bytes>kMaxArchive)return Number(env,0);
    const uint8_t* lake=nullptr;size_t lakeBytes=0;
    if(!Bytes(env,a[5],lake,lakeBytes)||lakeBytes<36||lakeBytes>kMaxLakeBytes)return Number(env,0);
    auto channel=std::make_shared<Session>();
    auto& state=channel->latest;
    state.width=int(std::clamp(Read(env,a[2]),0.,32768.));state.height=int(std::clamp(Read(env,a[3]),0.,32768.));
    if(!state.width||!state.height)return Number(env,0);
    channel->surface=surface;state.input.compact=Read(env,a[4])>0;
    uint32_t token=0;
    {
        std::lock_guard<std::mutex> guard(registryLock);
        if(registry.size()>=4)return Number(env,-2);
        for(const auto& it:registry)if(it.second.session->surface==surface)
            return Number(env,it.second.session->closing?-2:0);
        do {nextId=nextId>=INT32_MAX?1:nextId+1;token=nextId;} while(registry.count(token));
        registry.emplace(token,Owner{env,channel});
    }
    try{
        channel->archive.assign(ptr,ptr+bytes);
        channel->lake.assign(lake,lake+lakeBytes);
        std::thread(ThreadMain,token,channel).detach();
    }catch(...){
        std::lock_guard<std::mutex> guard(registryLock);registry.erase(token);return Number(env,0);
    }
    return Number(env,static_cast<int>(token));
}
napi_value Update(napi_env env,napi_callback_info info){
    size_t argc=11;napi_value a[11]{};
    napi_get_cb_info(env,info,&argc,a,nullptr,nullptr);
    if(argc!=11)return Number(env,0);
    const auto channel=Find(env,a[0]);if(!channel)return Number(env,0);
    double v[10];for(int i=0;i<10;i++)v[i]=Read(env,a[i+1]);
    if(v[0]<1||v[0]>32768||v[1]<1||v[1]>32768)return Number(env,0);
    const int flags=int(std::clamp(v[2],0.,255.));
    channel->Offer([&](State& s){
        s.width=int(v[0]);s.height=int(v[1]);s.visible=(flags&1)!=0;
        auto& p=s.input;
        p.compact=flags&2;p.watch=flags&4;p.still=flags&8;p.willow=flags&16;p.baseOnly=flags&32;
        // 沿用同一通道的最新快照，主题与光照不发起第二次纹理读取或重建窗口。
        p.hidePlayer=flags&64;p.boat=flags&128;
        p.lighting=int(std::clamp(v[3],0.,3.));p.yaw=float(std::clamp(v[4],-.74,.43));
        p.pitch=float(std::clamp(v[5],-.09,.27));p.zoom=float(std::clamp(v[6],.86,1.8));
        p.event=uint64_t(std::clamp(v[7],0.,4294967295.));p.x=float(std::clamp(v[8],0.,1.));p.y=float(std::clamp(v[9],0.,1.));
    });
    return Number(env,1);
}
napi_value ChangeSkin(napi_env env,napi_callback_info info){
    size_t argc=5;napi_value a[5]{};napi_get_cb_info(env,info,&argc,a,nullptr,nullptr);
    if(argc<4)return Number(env,0);
    auto channel=Find(env,a[0]);if(!channel)return Number(env,0);
    const int size=int(std::clamp(Read(env,a[2]),0.,2048.));const bool slim=size>0&&Read(env,a[3])>0;
    std::shared_ptr<Skin> texture;
    if(size!=0){
        const uint8_t* data=nullptr;size_t bytes=0;
        if(size<64||size>1024||size%64||!Bytes(env,a[1],data,bytes)||bytes!=size_t(size)*size*4)return Number(env,0);
        texture=std::make_shared<Skin>();texture->size=size;texture->pixels.assign(data,data+bytes);
        // 只传解码器报告的预乘标志，不在 UI 线程逐像素展开或修改共享纹理。
        texture->premultiplied=argc>=5&&Read(env,a[4])>0;
    }
    channel->Offer([&](State& state){state.skin=std::move(texture);state.input.slim=slim;});
    return Number(env,1);
}
napi_value Status(napi_env env,napi_callback_info info){
    size_t argc=1;napi_value a{};napi_get_cb_info(env,info,&argc,&a,nullptr,nullptr);
    auto channel=Find(env,a);
    return Number(env,channel?channel->FrameStatus():-1);
}
napi_value Close(napi_env env,napi_callback_info info){
    size_t argc=1;napi_value a{};napi_get_cb_info(env,info,&argc,&a,nullptr,nullptr);
    auto channel=Find(env,a,true);
    return Number(env,channel?1:0);
}
}
void Register(napi_env env,napi_value exports){
    napi_add_env_cleanup_hook(env,Cleanup,env);
    const napi_property_descriptor methods[]={
        {"shoreOpen",nullptr,Open,nullptr,nullptr,nullptr,napi_default,nullptr},
        {"shoreUpdate",nullptr,Update,nullptr,nullptr,nullptr,napi_default,nullptr},
        {"shoreSkin",nullptr,ChangeSkin,nullptr,nullptr,nullptr,napi_default,nullptr},
        {"shoreStatus",nullptr,Status,nullptr,nullptr,nullptr,napi_default,nullptr},
        {"shoreClose",nullptr,Close,nullptr,nullptr,nullptr,napi_default,nullptr}
    };
    napi_define_properties(env,exports,sizeof(methods)/sizeof(methods[0]),methods);
}
} // namespace amcl::shore
