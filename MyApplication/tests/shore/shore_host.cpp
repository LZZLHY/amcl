// 宿主仅替换 EGL 窗口为离屏表面。模型解包、镜头、皮肤、GLSL 和绘制路径与设备共用。
#include "shore_renderer.h"
#include "shore_session.h"
#include <thread>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <cassert>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iterator>
#include <string>
using namespace amcl::shore;
// 用天空着色器的经纬度还原月面边界。Mate 70 实测顶部按钮下沿约占全高 10.8%。
static void CheckMoonClearance(){
    for(bool boat:{false,true})for(float aspect:{.41f,1216.f/2688.f,468.f/1012.f,.5f,.56f,.625f,.75f,.84f}){
        Camera c;
        c.Set(aspect,false,0,0,1,false,boat,true);
        auto edge=[&](float dx,float dy){
            const float a=c.lightBearing+dx,b=c.moonHeight+dy;
            Vec ray{std::sin(a)*std::cos(b),std::sin(b),-std::cos(a)*std::cos(b)};
            return c.Project(c.eye+ray*100.f);
        };
        assert(edge(0,.0239f).y>.118f && edge(.0239f,0).x<.957f && edge(-.0239f,0).x>.046f);
        assert(boat?edge(.0239f,0).x<.302f:edge(-.0239f,0).x>.708f);
        Camera day,wideNight;
        day.Set(2.12f,true,0,0,1,false,boat,false);
        wideNight.Set(2.12f,true,0,0,1,false,boat,true);
        assert(day.lightBearing==wideNight.lightBearing&&day.moonHeight==wideNight.moonHeight);
    }
    std::puts("PASS portrait moon bounds, header clearance and unchanged landscape lighting");
}
static float Length(Vec v){return std::sqrt(v.Dot(v));}

// 对照同一世界点验证取景过程。朝向、光照和触摸射线必须使用同一帧，不能只给最终画面做透明度动画。
static void CheckViewMotion(const Pack& pack){
    for(bool boat:{false,true})for(float ratio:{.45238f,1.52f,2.21f}){
        Pose p;
        Input in;in.boat=boat;in.compact=ratio>2;in.lighting=3;in.still=true;
        auto advance=[&](float step){p.Sample(pack,in,ratio,2.f,step);};
        advance(0);
        const Camera home=p.camera;
        const Vec before=p.fish[0].position;
        auto toggle=[&](bool watch){
            const Camera c=p.camera;
            in.watch=watch;in.yaw=in.pitch=0;in.zoom=1;
            advance(.033f);
            assert(p.view.Moving()&&Length(p.camera.eye-c.eye)<.0001f);
            assert(std::abs(p.camera.centerX-c.centerX)<1.e-5f&&std::abs(p.camera.span-c.span)<1.e-5f);
        };
        toggle(true);
        float last=0;
        for(int i=0;i<40;++i){
            advance(1.f/60);
            const float mix=p.view.current.mix;
            assert(mix>=last&&mix-last<.047f);
            last=mix;
            const Vec mark{.5f,0,4.4f},pixel=p.camera.Project(mark);
            Vec point;
            assert(p.camera.Water(pixel.x,pixel.y,point)&&Length(point-mark)<.001f);
            assert(p.camera.moonHeight==home.moonHeight&&p.camera.lightBearing==home.lightBearing);
            if(i==16)assert(mix>.45f&&mix<.56f);
        }
        assert(!p.view.Moving()&&last==1&&std::abs(p.camera.centerX-.462f)<.00001f);
        // 大角度拖动、双指变焦后退场，并在退到一半时反向打开。
        in.yaw=-.59f;in.pitch=.19f;in.zoom=1.68f;advance(.016f);
        assert(p.view.current.yaw==in.yaw&&p.view.current.zoom==in.zoom);
        toggle(false);
        for(int i=0;i<7;++i)advance(.036f);
        assert(p.view.current.yaw<-.26f&&p.view.current.zoom>1.3f);
        toggle(true);
        for(int i=0;i<23;++i)advance(.033f);
        assert(!p.view.Moving()&&p.view.current.zoom==1);
        in.pitch=.18f;advance(.02f);
        in.pitch=0;advance(.02f);assert(p.view.Moving()&&p.view.current.pitch==.18f);
        advance(.05f);toggle(false);
        for(int i=0;i<30;++i)advance(.025f);
        assert(!p.view.Moving()&&Length(p.camera.eye-home.eye)<.0001f&&p.camera.span==home.span);
        assert(p.time==2.f&&Length(p.fish[0].position-before)==0);
    }
    std::puts("PASS both camera directions, reset, interrupted reverse, projection, still clock and moon continuity");
}

// 测试真实水面射线和骨骼位置。连点时仍然要限速、沿脊柱前进，不接受通过禁用交互来消除跳变。
static void CheckSwimmers(const Pack& pack){
    for(bool boat:{false,true})for(float ratio:{.45238f,2.21f}){
        Pose p;
        Input in;in.boat=boat;in.compact=ratio>2;
        float time=.195f;
        auto sample=[&](float dt){
            const auto previous=p.fish;
            time+=dt;p.Sample(pack,in,ratio,time);
            for(int k=0;k<2;++k){
                const auto& fish=p.fish[k];
                const unsigned root=pack.carp[k].base;
                Vec delta=fish.position-previous[k].position;
                assert(Length(delta)<=2.48f*dt+.0001f);
                assert(std::abs(std::remainder(fish.heading-previous[k].heading,6.2831853f))<=2.74f*dt+.0001f);
                const auto center=p.bones[root+7].Point({});
                assert(Length(center-fish.position)<.0001f&&fish.position.y<0);
                Vec nose=p.bones[root].Point({})-center;
                nose.y=delta.y=0;
                if(Length(delta)>.001f)assert(nose.Unit().Dot(delta.Unit())>.79f);
            }
        };
        auto click=[&](Vec world){
            const Vec pixel=p.camera.Project(world);
            ++in.event;in.x=pixel.x;in.y=pixel.y;sample(0);
        };
        p.Sample(pack,in,ratio,time);
        const Vec start=p.fish[0].position;
        Vec hit=start;hit.y*=.354f;
        click(hit);
        assert(p.tap==Gesture::Startle&&p.fish[0].alarm>0&&p.fish[1].alarm==0);
        const float speed=p.fish[0].speed;
        for(int i=0;i<24;++i){
            sample(1.f/60);
            if(i==6){
                const float remaining=p.fish[0].alarm;
                Vec repeat=p.fish[0].position;repeat.y*=.354f;click(repeat);
                assert(p.fish[0].alarm==remaining);
            }
        }
        assert(p.fish[0].speed>speed&&p.fish[0].position.y<start.y-.07f);
        for(int i=0;i<68;++i)sample(1.f/60);
        assert(p.fish[0].alarm==0);
        // 不同帧率、隔帧重画、波纹中途改点、数次穿过原轨迹的 27 秒循环接缝。
        int attracted=0;
        for(int i=0;i<2400;++i){
            if(i%19==0&&i<600){
                const Vec point{1.67f*std::sin(i*.051f),0,4.2f+1.48f*std::cos(i*.173f)};
                click(point);
                if(p.tap==Gesture::Ripple&&(p.fish[0].interest>0||p.fish[1].interest>0))++attracted;
            }
            sample(i%67==0?.11f:i%2?1.f/30:1.f/60);
            if(i%43==0)sample(0);
        }
        assert(attracted>=12&&p.fish[0].interest==0&&p.fish[1].interest==0);
        // 点空水面要能引导附近的鱼，接近后减速并自然回游。
        Pose follow;
        in.event=0;follow.Sample(pack,in,ratio,.195f);
        // 贴水的竖屏小舟把前后距离压得很短，取两种取景下均未落在鱼身上的水点。
        const Vec target{.058f,0,6.54f},uv=follow.camera.Project(target);
        in.event=1;in.x=uv.x;in.y=uv.y;follow.Sample(pack,in,ratio,.195f);
        assert(follow.tap==Gesture::Ripple&&Length(follow.splash-target)<.001f);
        const int k=follow.fish[0].interest>0?0:1;
        assert(follow.fish[k].interest>0);
        float distance=10;
        for(int i=1;i<=300;++i){
            follow.Sample(pack,in,ratio,.195f+i/60.f);
            Vec gap=follow.fish[k].position-target;gap.y=0;
            distance=std::min(distance,Length(gap));
        }
        assert(distance<.61f&&follow.fish[k].interest==0);
        // 交叉场景从真实的前进状态开始。两鱼迎面接近时应各自转开，不能挤在同一点再弹开。
        Pose pass;
        in.event=0;pass.Sample(pack,in,ratio,.195f);
        for(int i=0;i<2;++i){
            auto& f=pass.fish[i];
            f.position={i?.94f:-.94f,-.37f,4.f};
            f.heading=i?3.141593f:0;f.speed=1.1f;
            f.target={-f.position.x*2,0,4.f};f.interest=3;
        }
        for(int i=1;i<=100;++i){
            pass.Sample(pack,in,ratio,.195f+i/60.f);
            assert(Length(pass.fish[0].position-pass.fish[1].position)>.36f);
        }
        assert(pass.fish[0].position.x>pass.fish[1].position.x);
    }
    std::puts("PASS startle, dive, ripple approach, rapid retargets, forward motion and continuous return");
}

static Vec LocalPoint(const Vertex& v){return {v.x/1024.f,v.y/1024.f,v.z/1024.f};}

// 使用程序化的开口冠齿、玻璃、噪声图和单像素装饰。测试不带有真实账号贴图。
static void CheckOuterLayer(){
    std::vector<Vertex> vertices,base;
    std::vector<uint32_t> indices,plain;
    auto verify=[&](){
        assert(indices.size()%6==0&&vertices.size()*3==indices.size()*2);
        assert(vertices.size()<=(kPlainQuads+kReliefQuads)*4);
        assert(std::equal(plain.begin(),plain.end(),indices.begin()));
        assert(!std::memcmp(base.data(),vertices.data(),base.size()*sizeof(Vertex)));
        for(unsigned i=0;i<indices.size();i+=3){
            const auto& v=vertices.at(indices[i]);
            const Vec a=LocalPoint(vertices.at(indices[i+1]))-LocalPoint(v);
            const Vec b=LocalPoint(vertices.at(indices[i+2]))-LocalPoint(v);
            assert(a.Cross(b).Dot({float(v.nx),float(v.ny),float(v.nz)})>0);
        }
    };
    for(int n:{64,128,192,256,512,1024})for(bool slim:{false,true}){
        const int m=n/64;
        std::vector<uint8_t> image(n*n*4);
        auto alpha=[&](int x,int y)->uint8_t&{return image.at(4*(n*y+x)+3);};
        SkinMesh(slim,true,image.data(),n,base,plain);
        assert(plain.size()==kBaseSkinIndices);
        SkinMesh(slim,false,image.data(),n,vertices,indices);verify();
        assert(indices==plain&&base[48].bone==5&&std::abs(base[48].x)==(slim?1536:2048));
        for(int u=32*m;u<64*m;++u)for(int y=0;y<4*m;++y)
            if(y>=2*m||(u/m)%4==0)alpha(u,8*m+y)=255;
        // 左右臂与关节的边界要用原图行，手肘人工切面不能复制出一片外层。
        alpha(44*m,41*m)=255;
        const auto original=image;
        const auto crown=SkinMesh(slim,false,image.data(),n,vertices,indices);verify();
        assert(crown.raisedParts==2&&!crown.flatParts&&!crown.translucent&&image==original);
        unsigned caps=0,inside=0,back=0;
        for(const auto& v:vertices){
            if(v.bone==4&&v.kind==15&&v.ny>0)++caps;
            if(v.bone==4&&v.kind==16){
                ++inside;
                if(v.nz>0&&v.z==-4096)++back;
            }
            if(v.bone==5&&v.kind==14)assert(v.ny==0);
            if(v.kind>=15){
                const unsigned u=v.r+256u*v.b,w=v.g+256u*v.aux;
                assert(u<=2048&&w<=2048);
            }
        }
        assert(caps>0&&inside==16&&back==4);
        // 同一条直线上的相邻像素共享一个壁面。放大原图不能使这种皮肤的几何数量随分辨率增长。
        assert(indices.size()<1350);
        alpha(44*m,41*m)=113;
        const auto glass=SkinMesh(slim,false,image.data(),n,vertices,indices);
        verify();assert(glass.translucent&&glass.flatParts==1&&glass.raisedParts==1);
        for(const auto& v:vertices)if(v.bone==5)assert(v.kind<=14);
        if(n>=256){
            // 单部位过于复杂时，只允许留下完整原图外层，禁止半截侧壁或跨部位损坏。
            for(int y=8*m;y<16*m;++y)for(int x=32*m;x<64*m;++x)alpha(x,y)=(x+y)%2?255:0;
            alpha(44*m,41*m)=255;
            auto noisy=SkinMesh(slim,false,image.data(),n,vertices,indices);
            verify();assert(noisy.flatParts==1&&noisy.raisedParts==1);
            unsigned flatHead=0;for(const auto& v:vertices)if(v.bone==4){
                assert(v.kind<15);if(v.kind==14)++flatHead;
            }
            assert(flatHead==16);
        }
        std::fill(image.begin(),image.end(),0);
        // 两个贴图面在前上棱相接。只有真正的外边界露出，衔接处不能有重复的共面墙。
        alpha(43*m,8*m)=alpha(43*m,8*m-1)=255;
        SkinMesh(slim,false,image.data(),n,vertices,indices);
        verify();unsigned walls=0;
        for(const auto& v:vertices)if(v.bone==4&&v.kind==15)++walls;
        assert(walls==6*4);
    }
    SkinMesh(false,false,nullptr,64,vertices,indices);assert(indices.empty()&&vertices.empty());
    std::puts("PASS 64-1024 classic/slim, exact base, hollow crown, alpha, joined edge and bounded fallback");
}

// 漂身已替换专属区间。竿尖线不再固定接到世界坐标，随漂尖倾斜一起运动。
static void CheckFloat(const Pack& pack){
    std::vector<Vertex> mesh;std::vector<uint32_t> indices;
    FloatMesh(mesh,indices);
    assert(indices.size()==pack.floatMesh.count&&indices.size()<492&&mesh.size()<182);
    int top=0;bool red=false,white=false;
    for(const auto& v:mesh){
        assert(v.bone==2&&v.kind==31&&std::abs(v.nx)+std::abs(v.ny)+std::abs(v.nz)==127);
        top=std::max(top,int(v.y));red|=v.r>200&&v.g<100;white|=v.g>200;
    }
    assert(red&&white&&top==int(kFloatEye*1024));
    for(unsigned i=0;i<pack.floatMesh.count;++i){
        uint32_t j;std::memcpy(&j,pack.elements+(i+pack.floatMesh.start)*4,4);
        assert(j<pack.vertices&&indices[i]<mesh.size());
        assert(!std::memcmp(pack.mesh+j*sizeof(Vertex),&mesh[indices[i]],sizeof(Vertex)));
    }
    std::puts("PASS stepped float, uploaded indices and tip height");
}

// 直接读回 GLES 结果，验证半透明颜色、高清细节、开关复用和复杂图案的逐部位退让。
static void CheckSkinRendering(Renderer& r,int width,int height){
    Input in;
    const int n=1024;
    std::vector<uint8_t> image(n*n*4,0);
    auto patch=[&](int x,int y,int w,int h,int red,int green,int blue,int alpha){
        for(int j=y;j<y+h;++j)for(int i=x;i<x+w;++i){
            auto* rgba=&image[(j*n+i)*4];
            rgba[0]=uint8_t(red);rgba[1]=uint8_t(green);rgba[2]=uint8_t(blue);rgba[3]=uint8_t(alpha);
        }
    };
    // 蓝底和红色玻璃覆盖半张脸。预乘和非预乘源的渲染结果应该一致。
    patch(0,0,32*16,16*16,12,39,185,255);
    auto render=[&](){
        r.pose=Pose{};r.Render(in,.195f,true);
        std::vector<uint8_t> pixels(width*height*4);
        glReadPixels(0,0,width,height,GL_RGBA,GL_UNSIGNED_BYTE,pixels.data());
        assert(glGetError()==GL_NO_ERROR&&!glIsEnabled(GL_BLEND));
        return pixels;
    };
    r.Skin(image.data(),n,false,false);
    const auto base=render();assert(r.skinCount==kBaseSkinIndices);
    patch(40*16,8*16,4*16,8*16,255,0,0,128);
    r.Skin(image.data(),n,false,false);
    const auto straight=render();
    assert(r.skinLayout.translucent&&r.skinLayout.flatParts==1&&r.skinLayout.raisedParts==0);
    patch(40*16,8*16,4*16,8*16,128,0,0,128);
    r.Skin(image.data(),n,false,false,true);
    const auto premul=render();assert(straight==premul&&straight!=base);
    const auto previous=r.skin.vao;
    in.baseOnly=true;assert(render()==base);
    in.baseOnly=false;assert(render()==straight&&r.skin.vao==previous);
    // 故意让某个面的图案超过预算。表面保留原始像素，另外的简单部位仍可立体化。
    for(int row=128;row<256;++row)for(int col=640;col<768;++col)
        patch(col,row,1,1,255,229,12,(row+col)%2?255:0);
    patch(16*20,16*39,12,24,36,205,40,255);
    r.Skin(image.data(),n,false,false);
    assert(r.skinLayout.flatParts==1&&r.skinLayout.raisedParts==1&&r.skinCount>r.skinLayout.flatIndices);
    assert(render()!=base);
    // 以可见的实心冠齿检验侧壁数超过旧缓冲区的路径，同时核实多次开关只改变绘制范围。
    std::fill(image.begin(),image.end(),0);
    for(int i=0;i<32;++i)patch((32+i)*16,8*16+(i%3)*13,16,60-(i%3)*13,249,173,39,255);
    r.Skin(image.data(),n,false,false);
    assert(r.skinCount>720&&r.skinCapacity>=r.skinCount/6&&r.skinCapacity<=kPlainQuads+kReliefQuads);
    const auto full=render();
    auto vao=r.skin.vao;
    in.baseOnly=true;assert(render()!=full);
    in.baseOnly=false;assert(render()==full&&r.skin.vao==vao);
    r.Skin(nullptr,0,false,false);
    std::puts("PASS GLES full-size skin, straight/premultiplied glass, base switch and isolated fallback");
}

// 最早的自然垂臂让袖口贴着裤腿。检验基础肢体分离，同时约束完整衣物包围盒不能比原姿态更深入。
static float ArmClearance(const Pose& pose,bool slim,float outer,float lift){
    const auto& arm=pose.bones[6];
    const auto& leg=pose.bones[9];
    const Vec delta=arm.Point({0,-3,0})-leg.Point({0,-3,0})+pose.bones[3].Dir({0,lift,0});
    const Vec axes[]={{1,0,0},{0,1,0},{0,0,1}};
    const float radius[]={2+outer,3+outer,2+outer};
    float best=-100.f;
    auto test=[&](Vec axis){
        if(axis.Dot(axis)<1.e-8f)return;
        axis=axis.Unit();
        float gap=std::abs(delta.Dot(axis));
        for(unsigned j=0;j<3;++j){
            gap-=std::abs(arm.Dir(axes[j]).Dot(axis))*(radius[j]-(slim&&j==0?.5f:0.f));
            gap-=std::abs(leg.Dir(axes[j]).Dot(axis))*radius[j];
        }
        best=std::max(best,gap);
    };
    for(Vec axis:axes){
        test(arm.Dir(axis));test(leg.Dir(axis));
        for(Vec b:axes)test(arm.Dir(axis).Cross(leg.Dir(b)));
    }
    return best;
}

// 重放 Mate 70 离开首页后的方向往返。使用实际单槽快照，既覆盖逐次唤醒，也覆盖多次更新只读到末态。
static void CheckSurfaceResume(){
    using Clock=std::chrono::steady_clock;
    for(bool landscape:{true,false})for(bool still:{false,true})for(bool coalesced:{false,true}){
        Session session;
        State sample;
        const int w=landscape?2688:1216,h=landscape?1216:2688;
        auto publish=[&](int x,int y,bool visible){
            session.Offer([&](State& s){s.width=x;s.height=y;s.visible=visible;s.input.still=still;});
        };
        auto take=[&](){
            const auto now=Clock::now();
            assert(session.Next(sample,false,now,now));
        };
        publish(w,h,true);take();
        assert(sample.visible&&sample.surfaceDirty);
        const auto pixels=BufferSize(sample.width,sample.height);
        assert(pixels.width==(landscape?1536:694)&&pixels.height==(landscape?694:1536));
        publish(w,h,true);take();assert(!sample.surfaceDirty);
        publish(w,h,false);
        for(int i=0;i<4;++i){
            publish(i%2?w:h,i%2?h:w,false);
            if(!coalesced){take();assert(!sample.visible);}
        }
        publish(w,h,true);take();
        assert(sample.visible&&sample.width==w&&sample.height==h&&sample.surfaceDirty);
        session.Offer([](State& s){s.input.yaw=.1f;});take();
        assert(!sample.surfaceDirty);
        // 即使主页没被隐藏，快速的两次旋转也可能在同一次 Next 中合并，不能被相同终点吞掉。
        publish(h,w,true);publish(w,h,true);take();assert(sample.surfaceDirty);
        publish(w,h,false);publish(w,h,true);take();assert(sample.surfaceDirty);
        publish(h,w,true);take();assert(sample.surfaceDirty&&sample.width==h&&sample.height==w);
    }
    std::puts("PASS surface resume, four rotations, coalesced updates, still and moving");
}

// 首帧回执必须绑定真实快照。换肤、转屏和前后台切换都可能与交换缓冲同时发生。
static void CheckOpeningFrame(){
    Session session;
    auto next=[&](){
        State frame;
        const auto now=Session::Time::clock::now();
        assert(session.Next(frame,true,now,now));
        return frame;
    };
    session.Offer([](State& s){s.width=1216;s.height=2688;s.input.still=true;s.visible=true;});
    auto first=next();assert(session.FrameStatus()==0);
    session.Offer([](State& s){std::swap(s.width,s.height);});
    session.Presented(first,true);assert(session.FrameStatus()==0);
    auto turned=next();assert(turned.surfaceDirty);
    session.Presented(turned,false);assert(session.FrameStatus()==2);
    session.Offer([](State& s){s.skin=std::make_shared<Skin>();s.input.slim=true;});
    auto current=next();assert(session.FrameStatus()==0);
    session.Presented(turned,true);assert(session.FrameStatus()==0);
    session.Presented(current,true);assert(session.FrameStatus()==1);
    session.Offer([](State& s){s.visible=false;});
    session.Presented(next(),true);assert(session.FrameStatus()==0);
    session.Close();assert(session.FrameStatus()==-1);
    std::puts("PASS first frame identity, scenery, stale swap and shutdown");
}

int main(int argc,char** argv){
    CheckOpeningFrame();
    CheckSurfaceResume();
    CheckOuterLayer();
    CheckMoonClearance();
    assert(argc==4);
    std::ifstream source(argv[1],std::ios::binary);
    std::vector<uint8_t> data((std::istreambuf_iterator<char>(source)),std::istreambuf_iterator<char>());
    std::ifstream lakeFile(argv[3],std::ios::binary);
    std::vector<uint8_t> lake((std::istreambuf_iterator<char>(lakeFile)),std::istreambuf_iterator<char>());
    LakeMesh bad;
    assert(!bad.Load(nullptr,0)&&!bad.Load(lake.data(),lake.size()-8));
    assert(bad.Load(lake.data(),lake.size())&&bad.ranges.back().count>0);
    Pack valid;assert(valid.Load(data.data(),data.size()));CheckFloat(valid);valid.DropUpload();
    Pack broken;
    assert(!broken.Load(nullptr,12)&&!broken.Load(data.data(),data.size()-12));
    assert(IntervalMs(false,false,true,0,0)==-1&&IntervalMs(true,true,false,0,0)==-1);
    assert(IntervalMs(true,false,false,18,5)==33&&IntervalMs(true,false,false,2,4)==17);
    assert(IntervalMs(true,false,false,1,40)>=42);
    // 一批相机输入不得抢在交互帧预算前提交。上个实现会在首个通知到达时立即返回。
    using Clock=std::chrono::steady_clock;
    using Ms=std::chrono::milliseconds;
    Session session;
    State sampled;
    assert(!sampled.visible);
    session.Offer([](State& s){s.visible=true;});
    const auto gap=Ms(IntervalMs(true,false,false,0,0));
    auto begin=Clock::now();
    std::thread pan([&](){
        for(int i=0;i<120;++i)session.Offer([i](State& s){s.input.yaw=.001f*i;});
    });
    assert(session.Next(sampled,false,begin+Ms(33),begin+gap));
    assert(Clock::now()>=begin+gap);
    pan.join();
    if(sampled.serial<121)assert(session.Next(sampled,false,Clock::now(),Clock::now()));
    assert(sampled.serial==121&&sampled.input.yaw>.118f);
    // 生态暂停时推镜仍需按预算到期送帧，完成后必须重新阻塞，随后由隐藏指令唤醒。
    session.Offer([](State& s){s.input.still=true;});
    assert(session.Next(sampled,false,Clock::now(),Clock::now())&&sampled.input.still);
    const auto due=Clock::now()+Ms(8);
    std::thread hide([&](){
        std::this_thread::sleep_until(due+Ms(125));
        session.Offer([](State& s){s.visible=false;});
    });
    assert(session.Next(sampled,false,due,due,true)&&sampled.visible&&Clock::now()>=due);
    auto later=Clock::now()+Ms(5000);
    assert(session.Next(sampled,false,later,later)&&!sampled.visible&&Clock::now()<later);
    hide.join();
    session.Close();
    assert(!session.Next(sampled,false,later,later));
    std::puts("PASS burst coalescing, visibility and exit priority");
    auto budget=BufferSize(3840,2160);
    assert(budget.width<=1536&&budget.width*budget.height<=1179648&&BufferSize(0,600).width==0);
    auto display=eglGetDisplay(EGL_DEFAULT_DISPLAY);assert(eglInitialize(display,nullptr,nullptr));
    EGLint attrs[]={EGL_SURFACE_TYPE,EGL_PBUFFER_BIT,EGL_RENDERABLE_TYPE,EGL_OPENGL_ES3_BIT_KHR,
        EGL_RED_SIZE,8,EGL_GREEN_SIZE,8,EGL_BLUE_SIZE,8,EGL_DEPTH_SIZE,16,EGL_NONE};
    EGLConfig config=nullptr;EGLint n=0;
    assert(eglChooseConfig(display,attrs,&config,1,&n)&&n>0);
    EGLint contextAttrs[]={EGL_CONTEXT_CLIENT_VERSION,3,EGL_NONE};
    auto context=eglCreateContext(display,config,EGL_NO_CONTEXT,contextAttrs);assert(context!=EGL_NO_CONTEXT);
    std::string folder=argv[2];
    Renderer renderer;
    // 同一 GL 上下文在尺寸、时段和主题之间来回切换，真实提交后检验投影与纹理归属。
    const int w[]={1320,844,468,1024,1120,1120,1120,1320,844,468,1320,1320,844,844,844,468,468,468,1024,844,1320,1320,844,468};
    const int h[]={825,390,1012,768,700,700,700,825,390,1012,825,825,390,390,390,1012,1012,1012,768,390,825,825,390,1012};
    constexpr int samples=sizeof(w)/sizeof(int);
    const int lights[]={0,0,0,1,2,0,0,3,3,3,1,3,0,1,3,0,1,3,2,3,0,1,0,3};
    static_assert(sizeof(w)==sizeof(h)&&sizeof(w)==sizeof(lights));
    for(int i=0;i<samples;i++){
        EGLint shape[]={EGL_WIDTH,w[i],EGL_HEIGHT,h[i],EGL_NONE};
        auto surface=eglCreatePbufferSurface(display,config,shape);assert(surface!=EGL_NO_SURFACE);
        assert(eglMakeCurrent(display,surface,surface,context));
        if(i==0){
            std::printf("%s / %s\n",glGetString(GL_RENDERER),glGetString(GL_VERSION));
            assert(renderer.Create(data.data(),data.size(),lake.data(),lake.size()));
            // 未收到角色快照时不应先分配及上传默认人物。
            assert(renderer.pack.decoded.empty()&&renderer.skinCount==0);
            // 没有皮肤纹理也能先画岸景，不能依赖一次隐式的默认上传。
            assert(renderer.Resize(w[i],h[i]));
            Input empty;empty.hidePlayer=true;
            renderer.Render(empty,.195f,true);
            assert(renderer.skinCount==0&&glGetError()==GL_NO_ERROR);
            CheckViewMotion(renderer.pack);
            CheckSwimmers(renderer.pack);
            std::vector<uint8_t> base(64*64*4,0);
            for(int k=0;k<64*32;k++)base[4*k+3]=255;
            for(int y=0;y<16;y++)for(int x=32;x<64;x++)base[(64*y+x)*4+3]=0;
            renderer.Skin(base.data(),64,false,false);assert(renderer.skinCount==360);
            renderer.Skin(nullptr,0,false,false);assert(renderer.skinCount>360);
            std::printf("mesh %u, tracks %u, skin %u\n",renderer.pack.vertices,renderer.pack.bones,renderer.skinCount);
        }
        assert(renderer.Resize(w[i],h[i]));
        if(i==0)CheckSkinRendering(renderer,w[i],h[i]);
        Input in;in.compact=h[i]<=530&&w[i]>h[i];in.lighting=lights[i];in.boat=(i>=10&&i<=18)||i==21||i==23;
        in.willow=i==5;in.yaw=i==6?-.49f:0;in.watch=i==6||i==21;in.hidePlayer=i==22||i==23;
        // 每张定帧都从同一个片头时间取样。鱼、相机现在有连续状态，不能把上一条已播放 25 秒
        // 的运动带回片头。GL 上下文与纹理照常复用，连续输入另由下方逐帧用例覆盖。
        renderer.pose=Pose{};
        renderer.Render(in,.195f,true);
        assert(glGetError()==GL_NO_ERROR);
        const auto& p=renderer.pose;
        auto hand=p.camera.Project(p.hand),tip=p.camera.Project(p.tip),floatPoint=p.camera.Project(p.bob);
        if(!in.hidePlayer){
            // 直接核对已上传的线尾顶点，漂体倾斜时也要连接局部漂尖。
            glBindBuffer(GL_ARRAY_BUFFER,renderer.line.vbo);
            GLint bytes=0;glGetBufferParameteriv(GL_ARRAY_BUFFER,GL_BUFFER_SIZE,&bytes);
            assert(bytes>=int(2*sizeof(Vertex)));
            const auto* last=static_cast<const Vertex*>(glMapBufferRange(GL_ARRAY_BUFFER,
                bytes-2*sizeof(Vertex),2*sizeof(Vertex),GL_MAP_READ_BIT));
            assert(last);
            const Vec lineEnd=(LocalPoint(last[0])+LocalPoint(last[1]))*.5f;
            assert(glUnmapBuffer(GL_ARRAY_BUFFER));
            assert(Length(lineEnd-p.bones[2].Point({0,kFloatEye,0}))<.002f);
        }
        std::printf("view %d, hand %.3f %.3f tip %.3f %.3f float %.3f %.3f\n",i,hand.x,hand.y,tip.x,tip.y,floatPoint.x,floatPoint.y);
        assert(floatPoint.y<.9&&tip.y>0&&tip.y<hand.y);
        std::vector<uint8_t> rgba(w[i]*h[i]*4);glReadPixels(0,0,w[i],h[i],GL_RGBA,GL_UNSIGNED_BYTE,rgba.data());
        assert(glGetError()==GL_NO_ERROR);
        std::ofstream target(folder+"/scene"+std::to_string(i)+".rgba",std::ios::binary);
        for(int y=h[i]-1;y>=0;y--)target.write(reinterpret_cast<char*>(rgba.data()+y*w[i]*4),w[i]*4);
        assert(target.good());
        if(in.boat){
            const Vec lamp=renderer.pose.toDeck.Point(p.lamp);
            assert(std::abs(lamp.x+2.307f)<.0001f&&std::abs(lamp.y-1.878f)<.0001f);
            assert(p.camera.Project(p.lamp).y>0.f&&p.camera.Project(p.lamp).y<1.f);
        }
        in.x=floatPoint.x;in.y=floatPoint.y;in.event=1;renderer.pose.event=0;
        renderer.pose.Sample(renderer.pack,in,float(w[i])/h[i],.195f);
        if(in.hidePlayer){
            // 这个初始姿态中鱼身避开了浮漂。隐藏人物后点原浮漂位置只起水纹，不能触发提竿。
            assert(renderer.pose.tap==Gesture::Ripple);
        }else assert(renderer.pose.tap==Gesture::Tug);
        for(int slim=0;slim<2;slim++)for(int frame=0;frame<240;++frame){
            in.slim=slim;renderer.pose.Sample(renderer.pack,in,float(w[i])/h[i],.2f+frame*.105f);
            // 只允许沿躯干上移半个像素，尤其不能让手肘绕前臂轴扭转，造成袖口断开。
            const float unit=in.boat?.154f:.15f;
            const Vec down=p.bones[3].Dir({0,-1,0}).Unit();
            const Vec upper=p.bones[5].Point({}),elbow=p.bones[6].Point({}),wrist=p.bones[6].Point({0,-6,0});
            const Vec original=p.bones[3].Point({in.slim?-5.5f:-6.f,8.483f,0});
            assert(Length(upper-original+down*(.5f*unit))<.0001f);
            assert(std::abs(Length(wrist-elbow)-unit*6)<.0001f);
            assert((wrist-elbow).Unit().Dot(down)>.97f);
            const Vec cuff=p.bones[5].Dir({1,0,0}).Unit(),forearm=p.bones[6].Dir({1,0,0}).Unit();
            assert(cuff.Dot(forearm)>.999f);
            assert((wrist-upper).Dot(down)>9.6f*unit&&(wrist-upper).Dot(down)<10.01f*unit);
            assert(ArmClearance(p,in.slim,0,0)>0);
            assert(ArmClearance(p,in.slim,.234f,0)>=ArmClearance(p,in.slim,.234f,-.5f)-.0001f);
            assert(Length(p.bones[5].Point({0,-4,0})-p.bones[6].Point({}))<.0001f);
            assert(Length(p.bones[2].Point({})-p.bob)<.0001f);
            const Vec arm=p.hand-p.elbow,rod=p.tip-p.hand;
            // 除了静止画面，还要覆盖船摇、抬竿时整根鱼竿扫过的区域。
            if((i==9||i==17)&&!in.watch){
                const auto& c=p.camera;
                const float a=c.lightBearing,b=c.moonHeight;
                const Vec ray{std::sin(a)*std::cos(b),std::sin(b),-std::cos(a)*std::cos(b)};
                const auto m=c.Project(c.eye+ray*100.f),h=c.Project(p.hand),t=c.Project(p.tip);
                const Vec q{(m.x-t.x)*c.aspect,m.y-t.y,0},axis{(h.x-t.x)*c.aspect,h.y-t.y,0};
                const Vec gap=q-axis*std::clamp(q.Dot(axis)/axis.Dot(axis),0.f,1.f);
                const float radius=.0239f/c.span+.008f;
                assert(gap.Dot(gap)>radius*radius);
            }
            assert(rod.z>1.1f&&p.bob.z>p.tip.z&&std::abs(arm.x*rod.z-arm.z*rod.x)<.0001f);
            assert((p.bones[1].Point({})-p.hand).Dot(p.bones[1].Point({})-p.hand)<1e-10f);
        }
        if(i==13){
            // 过渡期间只申请一张临时纹理。换皮肤、暂停或完成必须立即归还，避免旧账号闪回。
            in.slim=false;in.event=0;renderer.Render(in,30.f,true);
            renderer.BeginFade(in,30.02f);assert(renderer.frozenFrame);
            Input next=in;next.lighting=3;next.boat=false;
            renderer.Render(next,30.18f,true);assert(renderer.frozenFrame);
            renderer.BeginFade(next,30.2f);renderer.Render(in,30.3f,true);
            renderer.Render(in,30.65f,false);assert(!renderer.frozenFrame);
            renderer.BeginFade(in,30.68f);renderer.Skin(nullptr,0,false,false);assert(!renderer.frozenFrame);
            renderer.BeginFade(in,30.73f);next.still=true;
            renderer.Render(next,30.75f,true);assert(!renderer.frozenFrame&&glGetError()==GL_NO_ERROR);
            assert(renderer.pose.tap==Gesture::None);
            // 仅景物的回执不是完整首帧；网络恢复后只允许从无人的画面溶入当前角色。
            Input lakeOnly=in;lakeOnly.hidePlayer=true;
            renderer.Render(lakeOnly,31.f,true);
            renderer.Skin(nullptr,0,false,false);
            renderer.BeginFade(lakeOnly,31.1f);renderer.Render(in,31.12f,true);
            assert(renderer.frozenFrame&&glGetError()==GL_NO_ERROR);
            renderer.Render(lakeOnly,31.16f,true);assert(!renderer.frozenFrame);
            std::puts("PASS GPU crossfade, cancellation, identity and pause release");
        }
        if(i==samples-1)renderer.Release();
        eglMakeCurrent(display,EGL_NO_SURFACE,EGL_NO_SURFACE,EGL_NO_CONTEXT);eglDestroySurface(display,surface);
    }
    eglDestroyContext(display,context);eglTerminate(display);
    std::puts("PASS shore GL, reduced work, skin, framing and 11520 pose samples");
}
