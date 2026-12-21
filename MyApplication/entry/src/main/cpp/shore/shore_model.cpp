#include "shore_model.h"
#include <cstring>
#include <zlib.h>
namespace amcl::shore {
namespace {
float Blend(float a,float b,float t){ return a+(b-a)*t; }
float Smooth(float t){ t=std::clamp(t,0.f,1.f); return t*t*(3-2*t); }
float Wave(float t,float length){
    if(t<0||t>=length)return 0;
    const float s=std::sin(3.14159265f*t/length);
    return s*s;
}
float Distance(Vec a,Vec b){return std::hypot(a.x-b.x,a.z-b.z);}
}
Vec Transform::Dir(Vec v) const {
    return {m[0]*v.x+m[1]*v.y+m[2]*v.z,m[4]*v.x+m[5]*v.y+m[6]*v.z,m[8]*v.x+m[9]*v.y+m[10]*v.z};
}
Transform Transform::Basis(Vec x,Vec y,Vec z,Vec p){
    return {{x.x,y.x,z.x,p.x,x.y,y.y,z.y,p.y,x.z,y.z,z.z,p.z}};
}
Transform Transform::At(Vec p){return Basis({1,0,0},{0,1,0},{0,0,1},p);}
Transform Transform::InverseRotation() const {
    return Basis({m[0],m[1],m[2]},{m[4],m[5],m[6]},{m[8],m[9],m[10]});
}
Transform Transform::Rotate(float x,float y,float z,bool yxz){
    const float a=std::cos(x),b=std::sin(x),c=std::cos(y),d=std::sin(y),e=std::cos(z),f=std::sin(z);
    const Transform X{{1,0,0,0, 0,a,-b,0, 0,b,a,0}},Y{{c,0,d,0, 0,1,0,0, -d,0,c,0}},Z{{e,-f,0,0, f,e,0,0, 0,0,1,0}};
    return (yxz?Y*X:X*Y)*Z;
}
Transform Transform::operator*(const Transform& b) const {
    Transform out;
    for(int row=0;row<12;row+=4)for(int c=0;c<4;++c)
        out.m[row+c]=m[row]*b.m[c]+m[row+1]*b.m[c+4]+m[row+2]*b.m[c+8]+(c==3?m[row+3]:0);
    return out;
}
void ViewMotion::Advance(const Input& input,float dt){
    const bool moved=input.watch&&(input.yaw!=0||input.pitch!=0||input.zoom!=1);
    const Framing goal=input.watch?Framing{1,input.yaw,input.pitch,input.zoom}:Framing{};
    if(!initialized){
        // 重建纹理时直接使用已确认的构图，避免冷启出现一次多余的推镜。
        current=goal;initialized=true;
    }else if(watch!=input.watch||(manual&&!moved)){
        // 再次开关或双击回正时从屏上实际位置接续；不能先应用 ArkTS 刚清零的旋转。
        origin=current;progress=0;
    }else if(Moving()){
        progress=std::min(1.f,progress+std::clamp(dt,0.f,.064f)/.56f);
    }
    watch=input.watch;manual=moved;
    if(!Moving()){current=goal;return;}
    const float k=Smooth(progress);
    current.mix=Blend(origin.mix,goal.mix,k);
    current.yaw=Blend(origin.yaw,goal.yaw,k);
    current.pitch=Blend(origin.pitch,goal.pitch,k);
    current.zoom=Blend(origin.zoom,goal.zoom,k);
}
void Camera::Set(float ratio,bool compact,float drag,float tilt,float zoom,float framing,bool boat,bool night){
    aspect=std::clamp(ratio,.30f,4.f);
    const bool tall=aspect<=1.035f;
    const float q=Smooth((.835f-aspect)/.392f);
    const float d=boat?Blend(17.92f,19.4f,q):Blend(22.46f,22.96f,q);
    const float yaw=drag-(boat?.123f:.018f);
    const float incline=boat?Blend(.053f,.063f,q):Blend(.166f,.181f,q);
    const float angle=incline+tilt;
    forward={-std::sin(yaw)*std::cos(angle),-std::sin(angle),-std::cos(yaw)*std::cos(angle)};
    right={std::cos(yaw),0,-std::sin(yaw)};up=right.Cross(forward);
    float y=tall?Blend(.675f,.392f,q):compact?1.474f:1.574f;
    float extent=tall?Blend(10.49f,12.91f,q):compact?9.99f:9.43f;
    if(tall&&aspect<.444f)extent*=std::pow(.444f/aspect,.69f);
    if(!tall&&aspect<1.394f)extent+=1.422f*(1.394f-aspect)/.37f;
    centerX=tall?Blend(.429f,.452f,q):compact?std::clamp(.326f-.062f*(2.1f-ratio),.299f,.354f):
        .387f-.055f*std::clamp((1.61f-aspect)/.47f,0.f,1.f);
    centerY=tall?.5f:compact?.496f:.508f;
    if(boat){
        // 横屏把船和鱼漂留在面板左侧。竖屏把倒影留给启动卡后方，按取景反求日月的方位。
        const float pinch=Smooth((.898f-aspect)/.465f);
        centerX=tall?Blend(.449f,.467f,pinch):(compact?.309f:.353f)+std::max(0.f,1.91f-aspect)*.071f;
        centerY=.5f;
        extent=Blend(9.456f,13.458f,pinch)+std::max(0.f,.447f-aspect)*11.2f;
        if(!tall&&aspect<1.53f)extent+=std::min(2.5f,(1.53f-aspect)*5.1f);
        if(compact&&!tall)extent=std::max(extent,14.84f/aspect);
        y=Blend(1.748f,.332f,pinch);
    }
    // 月亮、太阳和水中反光固定在同一世界方位。变焦和移镜只改变它们在屏幕上的投影。
    if(night&&tall){
        // 竖屏的外观、消息和头像占用上方一行。按默认镜头反投影月心，
        // 花岸避开竿尖，船上留出摇摆范围，月光落在船灯一侧。
        const float wide=Smooth((aspect-.49f)/.24f);
        const float x=boat?Blend(.166f,.217f,wide):Blend(.842f,.813f,wide);
        const float h=boat?Blend(.177f,.194f,wide):Blend(.174f,.184f,wide);
        const float dx=(x-centerX)*aspect*extent/d,dy=(centerY-h)*extent/d;
        const float c=std::cos(incline),s=std::sin(incline),depth=c+dy*s;
        lightBearing=(boat?.123f:.018f)+std::atan2(dx,depth);
        moonHeight=std::atan2(dy*c-s,std::sqrt(depth*depth+dx*dx));
    }else if(boat){
        const float place=tall?.794f+.096f*Smooth((aspect-.504f)/.196f):compact?.581f:.668f;
        lightBearing=.123f+std::atan((place-centerX)*aspect*extent/d);
        moonHeight=tall?std::atan(.386f*extent/d)-incline:.085f;
    }else{
        lightBearing=.177f-.085f*q;
        moonHeight=-.006f+.019f*q;
    }
    // 插值光轴位置、注视高度和视野，旋转仍按角度构造正交基。水面拾取也使用这一帧的镜头。
    centerX=Blend(centerX,.462f,framing);
    y=Blend(y,tall?1.271f:1.601f,framing);
    extent*=Blend(1.f,.958f,framing);
    eye=Vec{0,y,.42f}-forward*d;
    span=extent/(d*std::clamp(zoom,.86f,1.80f));
}
Vec Camera::Project(Vec point) const {
    Vec delta=point-eye;
    float z=std::max(.1f,forward.Dot(delta));
    return {centerX+right.Dot(delta)/(span*aspect*z),centerY-up.Dot(delta)/(span*z),z};
}
bool Camera::Water(float x,float y,Vec& result) const {
    Vec ray=forward+right*((x-centerX)*span*aspect)+up*((centerY-y)*span);
    if(ray.y>=-.005f)return false;
    result=eye+ray*(-eye.y/ray.y);
    return result.z>.62f&&result.z<13.f&&std::abs(result.x)<16.f;
}
// 两份资源的下标独立校验，畸形元素不能跨组借用人物骨骼或触发越界绘制。
bool LakeMesh::Load(const uint8_t* src,size_t bytes){
    if(!src||bytes<=4||bytes>kMaxLakeBytes)return false;
    uint32_t size=0;std::memcpy(&size,src,4);
    uint32_t h[8]{};
    if(size<=sizeof(h)||size>4*1024*1024)return false;
    data.resize(size);uLongf out=size;
    if(uncompress(data.data(),&out,src+4,bytes-4)!=Z_OK||out!=size)return false;
    std::memcpy(h,data.data(),sizeof(h));
    if(h[0]!=0x314b414c||h[1]!=1||!h[2]||h[2]>150000||!h[3]||h[3]>450000)return false;
    vertices=h[2];indices=h[3];
    if(sizeof(h)+vertices*sizeof(Vertex)+indices*4!=size)return false;
    const auto* mesh=data.data()+sizeof(h);
    const auto* elements=mesh+vertices*sizeof(Vertex);
    unsigned start=0;
    constexpr uint16_t allowed[]={0,kHull,kBeacon,0};
    for(unsigned group=0;group<kLakeBatches;++group){
        const unsigned count=h[group+4];
        if(!count||count%3||count>indices-start)return false;
        ranges[group]={start,count};
        for(unsigned j=start;j<start+count;++j){
            uint32_t index;std::memcpy(&index,elements+j*4,4);
            if(index>=vertices)return false;
            const auto* v=mesh+index*sizeof(Vertex);
            uint16_t bone;std::memcpy(&bone,v+6,2);
            if(bone!=allowed[group]||(group==3)!=(v[11]>=70))return false;
        }
        start+=count;
    }
    return start==indices;
}

bool Pack::Load(const uint8_t* src,size_t bytes){
    if(!src||bytes<=4||bytes>kMaxArchive)return false;
    uint32_t size=0;std::memcpy(&size,src,4);
    if(size<56||size>16*1024*1024)return false;
    decoded.resize(size);uLongf out=size;
    if(uncompress(decoded.data(),&out,src+4,bytes-4)!=Z_OK||out!=size)return false;
    uint32_t h[14];std::memcpy(h,decoded.data(),sizeof(h));
    if(h[0]!=0x314c4853||h[1]!=1)return false;
    vertices=h[2];indices=h[3];bones=h[4];frames=h[5];seconds=h[6];skyWidth=h[7];skyHeight=h[8];
    if(!vertices||vertices>480000||!indices||indices>1600000||!bones||bones>kHull-kRig||
       frames<2||frames>720||!seconds||seconds>120||skyWidth!=768||skyHeight!=432)return false;
    unsigned sum=0;
    for(unsigned i=0;i<kBatches;++i){
        if(h[9+i]>indices||h[9+i]%3!=0)return false;
        sum+=batches[i]=h[9+i];
    }
    if(sum!=indices)return false;
    size_t sampleBytes=size_t(bones)*frames*24;
    if(sizeof(h)+bones+sampleBytes+vertices*sizeof(Vertex)+indices*4+fallback.size()+skyWidth*skyHeight*4!=size)return false;
    auto p=decoded.data()+sizeof(h);
    std::memcpy(type.data()+kRig,p,bones);p+=bones;
    poses.resize(sampleBytes/2);std::memcpy(poses.data(),p,sampleBytes);p+=sampleBytes;
    // 脊柱和鳍的索引属于 v1 资源约定。拒绝缺节、交叉分组或零尺度后才允许按相对下标驱动。
    for(unsigned index=0;index<carp.size();++index){
        unsigned first=0,count=0;
        for(unsigned j=kRig;j<kRig+bones;++j)if(type[j]==index+1){
            if(!count)first=j;
            if(j!=first+count)return false;
            ++count;
        }
        if(count!=17)return false;
        const auto* basis=&poses[(first-kRig)*12];
        const Vec axis{basis[0]/8192.f,basis[4]/8192.f,basis[8]/8192.f};
        const float scale=std::sqrt(axis.Dot(axis));
        if(scale<.5f||scale>1.5f)return false;
        carp[index]={first,scale};
    }
    auto* vertexData=p;mesh=p;p+=vertices*sizeof(Vertex);
    auto* indexData=p;elements=p;p+=indices*4;
    std::memcpy(fallback.data(),p,fallback.size());sky=p+fallback.size();
    // 本地只读网格仍需约束矩阵下标和索引，解包失败直接保留 ArkUI 静帧。
    unsigned floatFirst=vertices,floatVertices=0;
    for(unsigned i=0;i<vertices;i++){
        uint16_t b;std::memcpy(&b,mesh+i*sizeof(Vertex)+6,2);
        if(b>=bones+kRig)return false;
        if(b==2){
            if(!floatVertices)floatFirst=i;
            if(i!=floatFirst+floatVertices)return false;
            ++floatVertices;
        }
    }
    // 读取已有轨道类别划分连续区间。原岸景包保持原字节，切主题不重新上传鱼群或钓具。
    leaves=gulls=birds=flies=floatMesh={};
    for(unsigned i=0;i<indices;i++){
        uint32_t k;std::memcpy(&k,elements+i*4,4);if(k>=vertices)return false;
        if(i<batches[0]||i>=batches[0]+batches[1]){
            if(k>=floatFirst&&k<floatFirst+floatVertices)return false;
            continue;
        }
        uint16_t id;std::memcpy(&id,mesh+k*sizeof(Vertex)+6,2);
        const auto kind=type[id];
        Slice* section=id==2?&floatMesh:kind==6?&leaves:kind==3?&gulls:kind==4?&birds:kind==5?&flies:nullptr;
        if(!section)return false;
        if(!section->count)section->start=i;
        if(section->start+section->count!=i)return false;
        ++section->count;
    }
    for(auto s:{leaves,gulls,birds,flies,floatMesh})if(!s.count||s.count%3)return false;
    // v1 漂身有独占的顶点和索引区。在一次性解包区换为方块截面，不修改资源原件或增加绘制批次。
    std::vector<Vertex> bobVertices;
    std::vector<uint32_t> bobIndices;
    FloatMesh(bobVertices,bobIndices);
    if(bobVertices.size()<=floatVertices&&bobIndices.size()<=floatMesh.count){
        for(auto& index:bobIndices)index+=floatFirst;
        std::memcpy(vertexData+floatFirst*sizeof(Vertex),bobVertices.data(),bobVertices.size()*sizeof(Vertex));
        std::memcpy(indexData+floatMesh.start*4,bobIndices.data(),bobIndices.size()*4);
        floatMesh.count=bobIndices.size();
    }
    return true;
}
void Pack::DropUpload(){std::vector<uint8_t>().swap(decoded);mesh=elements=sky=nullptr;}

namespace {
// 轨迹只提供巡游引导点。取中段躯干的中心，在窄屏收紧水域，但不压扁鱼身或改变其朝向。
Vec Course(const Pack& pack,const FishRig& rig,float time,float narrow){
    const float f=std::fmod(time,float(pack.seconds))*pack.frames/pack.seconds;
    const unsigned i=std::min(unsigned(f),pack.frames-1);
    auto point=[&](unsigned frame){
        const auto* b=&pack.poses[(frame*pack.bones+rig.base-kRig+7)*12];
        return Vec{b[3]/1536.f*(1-.47f*narrow),b[7]/1536.f,b[11]/1536.f-.236f*narrow};
    };
    const Vec from=point(i);
    return from+(point((i+1)%pack.frames)-from)*(f-i);
}
float Approach(float value,float target,float step){
    return value+std::clamp(target-value,-step,step);
}
constexpr unsigned spine[]={0,1,2,3,6,7,8,9,12,13,14,15,16};
}
void Swimmer::Startle(Vec source){
    if(alarm>0)return;
    // 先沿着原来的游向向前蹿，受击的一侧决定避让方向，连点不叠加冲量。
    const Vec forward{std::cos(heading),0,std::sin(heading)};
    const Vec lateral{-forward.z,0,forward.x};
    const float side=(source-position).Dot(lateral)>0?-1.f:1.f;
    target=position+forward*1.8f+lateral*(side*1.14f);
    alarm=1.28f;interest=coast=0;
}
void Swimmer::Advance(const Pack& pack,const FishRig& rig,float time,float dt,float narrow,int index,Vec avoidance){
    if(!ready){
        position=Course(pack,rig,time,narrow);
        const Vec tangent=Course(pack,rig,time+.19f,narrow)-position;
        heading=std::atan2(tangent.z,tangent.x);
        speed=std::clamp(std::hypot(tangent.x,tangent.z)/.19f,.33f,1.5f);
        phase=index*1.59f;ready=true;
        return;
    }
    // 慢帧拆成有界的小步，补画同一时刻的旧帧不会重复推进。只沿鱼头切线前进，没有横向位置插值。
    const int steps=std::clamp(int(std::ceil(dt*32)),1,4);
    const float h=dt/steps;
    for(int j=0;j<steps&&h>0;++j){
        const Vec guide=Course(pack,rig,time-dt+h*(j+1)+.78f,narrow);
        alarm=std::max(0.f,alarm-h);
        interest=std::max(0.f,interest-h);
        coast=std::max(0.f,coast-h);
        const float burst=Smooth((alarm-.35f)/.6f);
        if(interest>0&&Distance(position,target)<.58f){
            // 游近波纹后略减速滑过，避免追逐已经从身下经过的点来回原地掉头。
            interest=0;coast=.72f;
        }
        const bool visiting=interest>0;
        Vec aim=(visiting||alarm>.41f)?target:guide;
        const Vec forward{std::cos(heading),0,std::sin(heading)};
        if(coast>0)aim=position+forward*.35f;
        aim=aim+avoidance;
        // 在岸线前开始转弯。边界只影响舵向和速度，不能强行把鱼拉回某个坐标。
        const Vec ahead=position+forward*(.37f+.44f*speed);
        if(ahead.z<1.43f)aim.z=std::max(aim.z,2.76f);
        if(ahead.z>7.18f)aim.z=std::min(aim.z,5.82f);
        if(std::abs(ahead.x)>5.92f)aim.x=std::clamp(aim.x,-4.38f,4.38f);
        const Vec delta=aim-position;
        const float distance=std::hypot(delta.x,delta.z);
        float error=std::atan2(forward.x*delta.z-forward.z*delta.x,forward.Dot(delta));
        if(std::abs(error)>2.82f&&std::abs(turn)>.26f)error=std::copysign(std::abs(error),turn);
        const float limit=2.12f+.61f*burst;
        turn=Approach(turn,std::clamp(error*3.62f,-limit,limit),h*(7.65f+5.3f*burst));
        const float cruising=std::clamp(distance*(visiting?.93f:1.27f),.32f,visiting?1.59f:1.51f);
        const float desired=Blend(cruising,2.37f,burst)*(1-.67f*Smooth(std::abs(error)/2.12f));
        speed=Approach(speed,desired,h*(1.96f+4.4f*burst));
        const float mid=heading+turn*h*.5f;
        heading=std::remainder(heading+turn*h,6.2831853f);
        position.x+=speed*std::cos(mid)*h;
        position.z+=speed*std::sin(mid)*h;
        const float depth=alarm>0?-.79f:visiting?-.247f:guide.y;
        dive=Approach(dive,std::clamp((depth-position.y)*2.38f,-.62f,.29f),h*2.13f);
        position.y+=dive*h;
        phase=std::fmod(phase+h*(3.95f+2.87f*speed+1.27f*burst),6.2831853f);
    }
}
void Swimmer::Articulate(Transform* joints,float size) const {
    // 腰部为运动原点，转弯时鱼头先行、尾部滞后。振幅从头到尾递增，随实际游速加快摆尾。
    const float bank=-.089f*turn+.044f*std::sin(phase);
    const float incline=std::clamp(dive*.49f,-.24f,.16f);
    const Transform base=Transform::At(position)*Transform::Rotate(bank,-heading,incline,true)*
        Transform::Basis({size,0,0},{0,size,0},{0,0,size});
    const float beat=.62f+.48f*speed;
    Vec axis[13],points[13]{};
    for(unsigned j=0;j<13;++j){
        const float u=j/12.f;
        const float wave=(.046f+.534f*u*u)*beat*std::sin(phase-4.1f*u);
        const float bend=wave+turn*(.257f-.586f*u);
        axis[j]={std::cos(bend),0,std::sin(bend)};
    }
    // 相邻骨节共用接缝，胸鳍锚在对应躯干节上；沿曲线转向时不拆散原有方块模型。
    for(int i=4;i>=0;--i)points[i]=points[i+1]+(axis[i]+axis[i+1])*.044f;
    for(int i=6;i<13;++i)points[i]=points[i-1]-(axis[i-1]+axis[i])*.044f;
    for(unsigned i=0;i<13;++i){
        const Vec x=axis[i];
        joints[spine[i]]=base*Transform::Basis(x,{0,1,0},{-x.z,0,x.x},points[i]);
    }
    for(unsigned j:{4u,8u}){
        const auto& body=joints[spine[j]];
        const float span=j==4?.211f:.166f,scale=j==4?1.f:.64f;
        for(int side:{-1,1}){
            const auto fin=Transform::At({0,-.038f,side*span*.806f})*
                Transform::Rotate(side*(.13f+.26f*std::sin(phase+j)),side*(-.216f+.246f*std::cos(phase+j)),0);
            joints[spine[j]-(side<0?2:1)]=body*fin*Transform::Basis({scale,0,0},{0,scale,0},{0,0,scale});
        }
    }
}

void Pose::Trigger(const Pack& pack,const Input& in){
    if(event==in.event)return;
    event=in.event;tap=Gesture::None;
    auto hit=[&](Vec p,float radius){
        const Vec uv=camera.Project(p);
        return std::hypot((uv.x-in.x)*camera.aspect,uv.y-in.y)<radius;
    };
    if(!in.hidePlayer&&hit(bones[4].Point({0,4,0}),.103f)){greet=time;tap=Gesture::Salute;return;}
    if(!in.boat&&in.lighting!=3&&(hit({-1.79f,1.86f,.45f},.061f)||hit({4.34f,1.41f,.94f},.058f))){
        hop=time;tap=Gesture::Bird;return;
    }
    // 浮漂保留易点的热区，但只有正中浮漂时才优先于紧挨着的鱼身。
    const bool nearBob=!in.hidePlayer&&hit(bob,.059f);
    Vec target;
    bool water=camera.Water(in.x,in.y,target);
    if(water&&afloat){
        const Vec p=toDeck.Point(target);
        if(p.x> -4.36f&&p.x<4.18f&&std::abs(p.z+1.31f)<1.32f)water=false;
    }
    if(!water&&!nearBob)return;
    // 鱼在水下按 0.354 的折射高度绘制。沿实际脊柱拾取，近景、变焦和俯视时都与触点同步。
    int struck=-1;
    if(water&&!(nearBob&&hit(bob,.018f))){
        float nearest=1.f;
        for(unsigned index=0;index<fish.size();++index){
            const auto& rig=pack.carp[index];
            for(unsigned joint:spine){
                Vec p=bones[rig.base+joint].Point({});
                p.y*=.354f;
                const Vec uv=camera.Project(p);
                const float radius=.008f+.158f*rig.size/(camera.span*uv.z);
                const float distance=std::hypot((uv.x-in.x)*camera.aspect,uv.y-in.y)/radius;
                if(distance<nearest){nearest=distance;struck=int(index);}
            }
        }
    }
    touched=time;
    if(struck>=0){
        auto& hitFish=fish[struck];
        // 将水面交点沿相机射线延伸到鱼身高度；在鱼背两侧点击应朝不同方向避让。
        const float depth=-hitFish.position.y*.354f/std::max(.1f,camera.eye.y);
        hitFish.Startle(target+(target-camera.eye)*depth);
        tap=Gesture::Startle;splash=target;
        return;
    }
    if(nearBob){tug=time;splash=bob;tap=Gesture::Tug;}
    else{splash=target;tap=Gesture::Ripple;}
    // 浮漂和水纹都只吸引附近的一条鱼。远处只荡开水波，受惊状态不被下一次点水打断。
    if(splash.z<1.43f||splash.z>7.16f||std::abs(splash.x)>5.88f)return;
    const float a=Distance(splash,fish[0].position),b=Distance(splash,fish[1].position);
    auto& visitor=fish[a<=b?0:1];
    if(std::min(a,b)>5.6f||visitor.alarm>0)return;
    for(auto& swimmer:fish)swimmer.interest=0;
    visitor.target=splash;visitor.coast=0;visitor.interest=std::min(6.2f,2.35f+std::min(a,b));
}
void Pose::Sample(const Pack& pack,const Input& in,float aspect,float clock,float viewDelta){
    if(afloat!=in.boat){
        // 不把上一场景的岸边点按、鱼群目标或跳跃带到新场景。
        afloat=in.boat;tap=Gesture::None;hop=tug=touched=-100.f;
        for(auto& swimmer:fish)swimmer.interest=swimmer.alarm=swimmer.coast=0;
    }
    const float dt=std::clamp(clock-time,0.f,.123f);
    time=clock;
    view.Advance(in,viewDelta<0?dt:viewDelta);
    const auto& v=view.current;
    camera.Set(aspect,in.compact,v.yaw,v.pitch,v.zoom,v.mix,in.boat,in.lighting==3);
    narrow=aspect<=1.035f?Smooth((.835f-aspect)/.392f):.44f*std::clamp((1.61f-aspect)/.47f,0.f,1.f)+.025f;
    const float frame=std::fmod(clock,float(pack.seconds))*pack.frames/pack.seconds;
    const unsigned start=std::min(unsigned(frame),pack.frames-1),next=(start+1)%pack.frames;
    // 鱼群独立推进，其他景物保留原关键帧。只改已有骨骼常量，不重建网格或 ArkUI 状态。
    for(unsigned i=0;i<pack.bones;++i){
        auto& b=bones[kRig+i];
        const auto type=pack.type[kRig+i];
        if(type==1||type==2||(in.boat&&type>=4)||(in.lighting==3&&type>=3&&type<=5))continue;
        const auto from=&pack.poses[(start*pack.bones+i)*12],to=&pack.poses[(next*pack.bones+i)*12];
        for(int k=0;k<12;k++)b.m[k]=Blend(from[k],to[k],frame-start)/(k%4==3?1536.f:8192.f);
        if(type==3){
            b.m[3]*=1-.472f*narrow;
            if(in.boat){
                // 小舟的地平线更低。将同一群海鸥移向远岸，避免翼尖被顶部裁切。
                b.m[3]+=6.2f;b.m[7]-=1.32f;b.m[11]-=7.65f;
            }
        }
        if(type==4)b.m[7]+=.398f*Wave(time-hop,.96f);
    }
    // 预判两条鱼的交会，只对航向加一点相反的避让量。先同时取样，更新次序不能影响另一条鱼。
    Vec avoid{};
    if(fish[0].ready&&fish[1].ready){
        const Vec delta=fish[0].position-fish[1].position;
        if(delta.Dot(delta)<4.f){
            auto velocity=[](const Swimmer& f){return Vec{std::cos(f.heading)*f.speed,0,std::sin(f.heading)*f.speed};};
            const Vec closing=velocity(fish[0])-velocity(fish[1]);
            const float ahead=std::clamp(-delta.Dot(closing)/std::max(.001f,closing.Dot(closing)),0.f,.62f);
            Vec nearest=delta+closing*ahead;
            const float clearance=std::sqrt(nearest.Dot(nearest));
            if(clearance<.86f){
                nearest.y=0;
                const Vec side{-delta.z,0,delta.x};
                avoid=(nearest+side*.16f).Unit()*(1.76f*Smooth(1-clearance/.86f));
            }
        }
    }
    for(unsigned i=0;i<fish.size();++i){
        const auto& rig=pack.carp[i];
        fish[i].Advance(pack,rig,time,dt,narrow,int(i),i?avoid*(-1.f):avoid);
        fish[i].Articulate(&bones[rig.base],rig.size);
    }
    const float t=time,breath=std::sin(t*1.43f),salute=Wave(time-greet,2.6f);
    const float idleBite=Wave(t-std::floor(t/27)*27-8.45f,1.892f);
    nibble=std::max(idleBite,Wave(time-tug,2.3f))*(.714f+.236f*std::cos(t*11.4f));
    using M=Transform;
    M body=M::At({0,1.06f,.036f})*M::Rotate(0,.041f,0)*M::Basis({.15f,0,0},{0,.15f,0},{0,0,.15f});
    lamp={-1.796f,1.865f,.448f};
    if(in.boat){
        const float roll=.0134f*std::sin(t*1.071f+.416f)+.0063f*std::sin(t*1.923f);
        const float tide=.037f*std::sin(t*1.459f)+.018f*std::sin(t*.69f+.717f);
        const float nod=.0136f*std::sin(t*1.47f+.253f)+.0068f*std::cos(.693f*t);
        const M hull=M::At({.069f*std::sin(.344f*t),tide,.044f*std::cos(.646f*t)})*
            M::Rotate(nod,.025f*std::sin(.43f*t),roll,true);
        bones[kHull]=hull;
        const M deck=hull*M::Rotate(0,.475f,0);
        lamp=deck.Point({-2.307f,1.878f,-.143f});
        toDeck=deck.InverseRotation()*M::At(deck.Point({})*(-1.f));
        const float edge=std::clamp((aspect-1.34f)/.67f,0.f,1.f);
        const float theta=in.compact?.605f:Blend(.483f,.605f,edge);
        bones[kBeacon]=M::At({-2.17f+43.16f*std::sin(theta),0,18.267f-43.16f*std::cos(theta)})*
            M::Rotate(0,-theta,0)*M::Basis({.814f,0,0},{0,.814f,0},{0,0,.814f});
        // 人物关节继承船体的摇摆，浮漂仍然独立服从水位。
        body=hull*M::At({0,1.112f,.093f})*M::Rotate(0,.167f,0)*M::Basis({.154f,0,0},{0,.154f,0},{0,0,.154f});
    }
    const M hip=body*M::At({0,2.137f,0});
    bones[3]=hip*M::Rotate(-.064f+breath*.012f-nibble*.054f,.092f+.021f*std::sin(t*.59f),.059f);
    bones[4]=bones[3]*M::At({0,12,0})*M::Rotate(.231f+.04f*std::sin(t*.631f)-salute*.256f+.061f*nibble,
        .089f+.063f*std::sin(t*.463f)-salute*.176f+.051f*nibble,.026f*std::sin(t*.85f)-.099f-salute*.074f,true);
    // 空闲右臂沿用最初的肩、肘朝向和呼吸摆幅。仅沿躯干局部竖轴把连接点上移半个皮肤像素。
    constexpr float restingShoulder=8.483f+.5f;
    for(int i=0;i<2;++i){
        const float s=i?1.f:-1.f;
        bones[5+i*2]=bones[3]*M::At({s*(in.slim?5.5f:6.f),i?9.642f:restingShoulder,0})*
            (i?M::Rotate(-.637f+.015f*breath-nibble*.149f,-.06f,.144f,true):M::Rotate(.128f+.009f*breath,.071f,-.133f,true));
        bones[6+i*2]=bones[5+i*2]*M::At({0,-4,0})*
            (i?M::Rotate(-.762f+.021f*std::sin(t*1.012f)-nibble*.203f,.032f,-.113f,true):M::Rotate(-.207f+.011f*std::sin(t*.631f),0,-.024f));
        bones[9+i*2]=hip*M::At({s*2,0,0})*M::Rotate(i?-1.787f:-1.618f,s*.202f-.067f,0,true);
        bones[10+i*2]=bones[9+i*2]*M::At({0,-6,0})*M::Rotate((i?1.594f:1.783f)+(i?.135f:.124f)*std::sin(t*1.424f+s)+.043f*std::sin(t*2.178f+i),0,0);
    }
    elbow=bones[8].Point({});hand=bones[8].Point({.064f,-4.892f,-.09f});
    // 模型的长轴是局部 Y。以肘到掌心的水平向量为竿的正前方，提竿只改变仰角，不会横扫。
    Vec axis=hand-elbow;axis.y=0;axis=axis.Unit();
    float elevation=.878f-.045f*narrow+.295f*nibble+.019f*breath;
    float sn=std::sin(elevation),cs=std::cos(elevation),size=2.17f-.216f*narrow;
    Vec x=axis*sn+Vec{0,-cs,0},y=axis*cs+Vec{0,sn,0};
    bones[1]=M::Basis(x*size,y*size,x.Cross(y)*size,hand);
    tip=bones[1].Point({.24f,1.481f,0});
    bob={1.509f-.244f*narrow+.041f*std::sin(t*.642f),.028f+.018f*std::sin(t*2.637f)-nibble*.118f,4.694f-.211f*narrow+.032f*std::cos(t*.971f)};
    bones[2]=M::At(bob)*M::Rotate(.052f*std::sin(2.24f*t),.25f+.14f*t,.08f*std::sin(2.14f*t)-nibble*.36f)*
             M::Basis({2.02f,0,0},{0,2.02f,0},{0,0,2.02f});
    Trigger(pack,in);
}

Budget BufferSize(int w,int h){
    if(w<1||h<1||w>32768||h>32768)return {0,0};
    float r=std::min({1.f,1536.f/std::max(w,h),std::sqrt(1179648.f/(float(w)*h))});
    return {std::max(1,int(w*r)),std::max(1,int(h*r))};
}
int IntervalMs(bool visible,bool still,bool dirty,float sinceInput,float meanCost){
    if(!visible)return -1;
    if(dirty)return 0;
    if(still)return -1;
    // 动画连续播放时保持约 30 帧，观景拖动和互动优先约 60 帧。只按实际耗时降档。
    int interval=sinceInput<2.5f?17:33;
    if(meanCost>32.f)interval=std::max(interval,42);
    else if(meanCost>18.f)interval=std::max(interval,33);
    return interval;
}
} // namespace amcl::shore
