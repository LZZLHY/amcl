#include "shore_renderer.h"
#include "shore_shaders.h"
#include <cstdio>
#include <cstring>
#ifdef __OHOS__
#include <hilog/log.h>
#endif
namespace amcl::shore {
namespace {
constexpr int kShadow=1024, kSegments=36;
struct Light { Vec sun, ambient, key, crest, water, deep; float streak; };
constexpr Light looks[]={
    {{-.819f,1.073f,.507f},{.591f,.663f,.737f},{.944f,.841f,.626f},{.968f,.973f,.863f},{.137f,.706f,.715f},{.048f,.329f,.439f},-.4f},
    {{-.96f,.508f,-.427f},{.491f,.466f,.574f},{1.201f,.771f,.391f},{1.036f,.837f,.671f},{.232f,.549f,.584f},{.067f,.208f,.271f},-.22f},
    {{.642f,.546f,-.354f},{.617f,.596f,.736f},{1.165f,.877f,.684f},{1.048f,.936f,.932f},{.419f,.604f,.721f},{.151f,.248f,.371f},.25f},
    {{.353f,.748f,-.83f},{.147f,.212f,.384f},{.437f,.557f,.808f},{.364f,.591f,.774f},{.055f,.24f,.343f},{.026f,.104f,.185f},.176f}
};
void Error(const char* info){
#ifdef __OHOS__
    OH_LOG_Print(LOG_APP,LOG_ERROR,0x0000,"AMCL.Shore","%{public}s",info);
#else
    std::fprintf(stderr,"shore: %s\n",info);
#endif
}
GLuint Program(const char* vs,const char* fs){
    const GLuint program=glCreateProgram();
    for(int stage:{GL_VERTEX_SHADER,GL_FRAGMENT_SHADER}){
        GLuint shader=glCreateShader(stage);
        const char* source=stage==GL_VERTEX_SHADER?vs:fs;
        glShaderSource(shader,1,&source,nullptr);glCompileShader(shader);
        GLint ok=0;glGetShaderiv(shader,GL_COMPILE_STATUS,&ok);
        if(!ok){
            char log[1024]{};glGetShaderInfoLog(shader,sizeof(log),nullptr,log);Error(log);
            glDeleteShader(shader);glDeleteProgram(program);return 0;
        }
        glAttachShader(program,shader);glDeleteShader(shader);
    }
    glLinkProgram(program);
    GLint linked=0;glGetProgramiv(program,GL_LINK_STATUS,&linked);
    if(!linked){char log[1024]{};glGetProgramInfoLog(program,sizeof(log),nullptr,log);Error(log);glDeleteProgram(program);return 0;}
    return program;
}
void Uniform(GLint location,Vec value){glUniform3f(location,value.x,value.y,value.z);}
void GeometryInit(Renderer::Geometry& g,const void* vertices,size_t vs,const void* indices,size_t is){
    glGenVertexArrays(1,&g.vao);glBindVertexArray(g.vao);
    glGenBuffers(1,&g.vbo);glBindBuffer(GL_ARRAY_BUFFER,g.vbo);
    glBufferData(GL_ARRAY_BUFFER,vs,vertices,vertices?GL_STATIC_DRAW:GL_DYNAMIC_DRAW);
    glGenBuffers(1,&g.ebo);glBindBuffer(GL_ELEMENT_ARRAY_BUFFER,g.ebo);
    glBufferData(GL_ELEMENT_ARRAY_BUFFER,is,indices,indices?GL_STATIC_DRAW:GL_DYNAMIC_DRAW);
    for(int i=0;i<5;++i)glEnableVertexAttribArray(i);
    glVertexAttribPointer(0,3,GL_SHORT,GL_FALSE,16,nullptr);
    glVertexAttribIPointer(1,1,GL_UNSIGNED_SHORT,16,reinterpret_cast<void*>(6));
    glVertexAttribPointer(2,3,GL_BYTE,GL_TRUE,16,reinterpret_cast<void*>(8));
    glVertexAttribIPointer(3,1,GL_UNSIGNED_BYTE,16,reinterpret_cast<void*>(11));
    glVertexAttribPointer(4,4,GL_UNSIGNED_BYTE,GL_FALSE,16,reinterpret_cast<void*>(12));
    glBindVertexArray(0);
}
void Texture(GLuint id,int unit,int w,int h,GLint internal,GLenum format,GLenum type,const void* data,GLenum filter=GL_LINEAR){
    glActiveTexture(GL_TEXTURE0+unit);glBindTexture(GL_TEXTURE_2D,id);
    glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MIN_FILTER,filter);glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MAG_FILTER,filter);
    glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_WRAP_S,unit==4?GL_REPEAT:GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_WRAP_T,unit==4?GL_REPEAT:GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D,0,internal,w,h,0,format,type,data);
}
}
void Renderer::Uniforms::Bind(GLuint id){
    program=id;glUseProgram(id);
    auto get=[id](const char* k){return glGetUniformLocation(id,k);};
    right=get("rightAxis");up=get("upAxis");forward=get("forwardAxis");eye=get("eye");offset=get("eyeOffset");
    time=get("clock");pass=get("pass");sun=get("sun");ambient=get("ambient");key=get("keyLight");air=get("air");vp=get("shadeVP");
    crest=get("crest");water=get("basin");deep=get("deepWater");tint=get("tint");bob=get("bob");touch=get("touch");light=get("lightMode");
    boating=get("boating");lamp=get("lamp");celestial=get("celestial");deck=get("deck");vpHeight=get("vpHeight");
    int unit=0;
    for(const char* k:{"skin","day","evening","mirrorTex","noiseTex","shadowMap"})glUniform1i(get(k),unit++);
}
void Renderer::Uniforms::CameraData(const Pose& pose) const {
    const Camera& c=pose.camera;
    glUniform4f(right,c.right.x,c.right.y,c.right.z,2/(c.aspect*c.span));
    glUniform4f(up,c.up.x,c.up.y,c.up.z,2/c.span);
    glUniform4f(forward,c.forward.x,c.forward.y,c.forward.z,2*c.centerX-1);
    Uniform(eye,c.eye);glUniform1f(offset,c.centerY);glUniform1f(time,pose.time);
    glUniform1i(boating,pose.afloat?1:0);Uniform(lamp,pose.lamp);
    glUniform3f(celestial,c.lightBearing,c.moonHeight,pose.narrow);
    if(deck>=0)glUniform4fv(deck,3,pose.toDeck.m);
}
bool Renderer::Create(const uint8_t* data,size_t bytes,const uint8_t* supplement,size_t supplementBytes){
    if(!pack.Load(data,bytes)){Error("invalid shore archive");return false;}
    LakeMesh assets;
    if(!assets.Load(supplement,supplementBytes)){Error("invalid lake archive");return false;}
    lakeParts=assets.ranges;
    GLint blockSize=0;glGetIntegerv(GL_MAX_UNIFORM_BLOCK_SIZE,&blockSize);
    if(blockSize<int(kMaxJoints*sizeof(Transform)))return false;
    GLuint a=Program(kMeshVS,kMeshFS);
    if(!a)return false;
    mesh.Bind(a);
    GLuint b=Program(kBackdropVS,kBackdropFS);if(!b)return false;
    sky.Bind(b);
    GLuint c=Program(kGlowVS,kGlowFS);if(!c)return false;
    halo.Bind(c);
    fadeProgram=Program(kBackdropVS,kFadeFS);
    if(fadeProgram){
        glUseProgram(fadeProgram);
        glUniform1i(glGetUniformLocation(fadeProgram,"previous"),6);
        fadeWeight=glGetUniformLocation(fadeProgram,"weight");
    }
    const uint8_t* extra=assets.data.data()+32;
    GeometryInit(lake,extra,assets.vertices*sizeof(Vertex),extra+assets.vertices*sizeof(Vertex),assets.indices*4);
    glGenBuffers(1,&bones);glBindBuffer(GL_UNIFORM_BUFFER,bones);
    glBufferData(GL_UNIFORM_BUFFER,kMaxJoints*sizeof(Transform),nullptr,GL_DYNAMIC_DRAW);
    glBindBufferBase(GL_UNIFORM_BUFFER,0,bones);
    glUniformBlockBinding(a,glGetUniformBlockIndex(a,"Bones"),0);
    for(unsigned i=1;i<kBatches;i++)pointers[i]=pointers[i-1]+pack.batches[i-1]*4;
    GeometryInit(scenery,pack.mesh,pack.vertices*16,pack.elements,pack.indices*4);
    GeometryInit(skin,nullptr,skinCapacity*4*sizeof(Vertex),nullptr,skinCapacity*6*sizeof(uint32_t));
    std::array<uint32_t,kSegments*6> idx{};
    for(unsigned j=0;j<kSegments;j++){
        unsigned k=j*2;
        const uint32_t local[]={k,k+1,k+2,k+2,k+1,k+3};
        std::copy(local,local+6,idx.data()+j*6);
    }
    GeometryInit(line,nullptr,(kSegments+1)*32,idx.data(),sizeof(idx));
    glGenTextures(6,textures);
    glPixelStorei(GL_UNPACK_ALIGNMENT,1);
    // 天空用 RGB565，只有皮肤保留原始 RGBA。原始解压区在首帧前回收。
    for(int j=0;j<2;j++)Texture(textures[1+j],1+j,pack.skyWidth,pack.skyHeight,GL_RGB565,GL_RGB,
        GL_UNSIGNED_SHORT_5_6_5,pack.sky+j*pack.skyWidth*pack.skyHeight*2);
    std::array<uint8_t,128*128> noise{};
    uint32_t rnd=341665;
    for(auto& v:noise){rnd=rnd*1664525+1013904223;v=uint8_t(rnd>>24);}
    Texture(textures[4],4,128,128,GL_R8,GL_RED,GL_UNSIGNED_BYTE,noise.data());
    Texture(textures[5],5,kShadow,kShadow,GL_DEPTH_COMPONENT16,GL_DEPTH_COMPONENT,GL_UNSIGNED_SHORT,nullptr);
    glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_COMPARE_MODE,GL_COMPARE_REF_TO_TEXTURE);
    glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_COMPARE_FUNC,GL_LEQUAL);
    glGenFramebuffers(1,&shadow);glBindFramebuffer(GL_FRAMEBUFFER,shadow);
    glFramebufferTexture2D(GL_FRAMEBUFFER,GL_DEPTH_ATTACHMENT,GL_TEXTURE_2D,textures[5],0);
    const GLenum none=GL_NONE;glDrawBuffers(1,&none);glReadBuffer(GL_NONE);
    if(glCheckFramebufferStatus(GL_FRAMEBUFFER)!=GL_FRAMEBUFFER_COMPLETE)return false;
    glGenFramebuffers(1,&mirror);glGenRenderbuffers(1,&depth);
    glBindFramebuffer(GL_FRAMEBUFFER,0);pack.DropUpload();
    // 第一次可见快照由 DrawLoop 按真实身份上传皮肤。建窗口时不再额外生成一套默认网格。
    initialized=glGetError()==GL_NO_ERROR;
    return initialized;
}
void Renderer::Skin(const uint8_t* rgba,int size,bool slim,bool baseOnly,bool premultiplied){
    if(!rgba||size<64||size>1024||size%64){rgba=pack.fallback.data();size=64;slim=false;premultiplied=false;}
    EndFade();
    skinLayout=SkinMesh(slim,baseOnly,rgba,size,skinVertices,skinElements,premultiplied);
    Texture(textures[0],0,size,size,GL_RGBA8,GL_RGBA,GL_UNSIGNED_BYTE,rgba,GL_NEAREST);
    // 纹理身份不可串用。分配原图失败时，先禁止提交旧人物及钓具，等待下次成功换肤。
    if(glGetError()!=GL_NO_ERROR){
        skinCount=0;
        Error("skin texture upload failed");
        return;
    }
    // 仅在换肤且容量不足时扩容。旧缓冲始终能容纳基础与完整平面外层，分配失败也保留同一张皮肤。
    const unsigned quads=skinElements.size()/6;
    if(quads>skinCapacity){
        Geometry grown;
        const unsigned capacity=std::min(kPlainQuads+kReliefQuads,(quads+63u)&~63u);
        GeometryInit(grown,nullptr,capacity*4*sizeof(Vertex),nullptr,capacity*6*sizeof(uint32_t));
        if(glGetError()==GL_NO_ERROR){
            std::swap(skin,grown);
            skinCapacity=capacity;
        }
        glDeleteBuffers(1,&grown.vbo);glDeleteBuffers(1,&grown.ebo);glDeleteVertexArrays(1,&grown.vao);
    }
    skinCount=quads<=skinCapacity?unsigned(skinElements.size()):skinLayout.flatIndices;
    glBindVertexArray(skin.vao);glBindBuffer(GL_ARRAY_BUFFER,skin.vbo);
    glBufferSubData(GL_ARRAY_BUFFER,0,(skinCount/6)*4*sizeof(Vertex),skinVertices.data());
    glBufferSubData(GL_ELEMENT_ARRAY_BUFFER,0,skinCount*sizeof(uint32_t),skinElements.data());
    if(glGetError()!=GL_NO_ERROR){
        skinCount=0;
        Error("skin mesh upload failed");
    }
    dirty=true;
}
bool Renderer::Resize(int w,int h){
    if(w<1||h<1)return false;
    if(width==w&&height==h)return true;
    EndFade();
    width=w;height=h;dirty=true;
    const float ratio=std::min(.5f,768.f/std::max(w,h));
    mirrorW=std::max(2,int(w*ratio));mirrorH=std::max(2,int(h*ratio));
    Texture(textures[3],3,mirrorW,mirrorH,GL_RGBA8,GL_RGBA,GL_UNSIGNED_BYTE,nullptr);
    glBindRenderbuffer(GL_RENDERBUFFER,depth);
    glRenderbufferStorage(GL_RENDERBUFFER,GL_DEPTH_COMPONENT16,mirrorW,mirrorH);
    glBindFramebuffer(GL_FRAMEBUFFER,mirror);
    glFramebufferTexture2D(GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,textures[3],0);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER,GL_DEPTH_ATTACHMENT,GL_RENDERBUFFER,depth);
    const bool ok=glCheckFramebufferStatus(GL_FRAMEBUFFER)==GL_FRAMEBUFFER_COMPLETE;
    glBindFramebuffer(GL_FRAMEBUFFER,0);return ok;
}
void Renderer::UploadLine(){
    // 一条相机朝向的窄带代替逐帧生成几十段圆柱。顶点与索引固定，只有坐标更新。
    std::array<Vertex,2*(kSegments+1)> v{};
    const Vec tie=pose.bones[2].Point({0,kFloatEye,0});
    for(unsigned i=0;i<=kSegments;i++){
        const float f=float(i)/kSegments,slack=4*f*(1-f)*(1-.55f*pose.nibble);
        const Vec p=pose.tip*(1-f)+tie*f+Vec{.099f,-.157f,.082f}*slack;
        for(unsigned side=0;side<2;side++){
            Vec pos=p+pose.camera.right*((side?1.f:-1.f)*std::max(.0078f,5.7f/height));
            v[i*2+side]={int16_t(pos.x*1024),int16_t(pos.y*1024),int16_t(pos.z*1024),0,0,0,127,30,71,52,44,0};
        }
    }
    glBindBuffer(GL_ARRAY_BUFFER,line.vbo);glBufferSubData(GL_ARRAY_BUFFER,0,sizeof(v),v.data());
}
void Renderer::Draw(int pass,const Input& in){
    glUseProgram(mesh.program);glUniform1i(mesh.pass,pass);mesh.CameraData(pose);
    glEnable(GL_DEPTH_TEST);glDepthMask(GL_TRUE);glEnable(GL_CULL_FACE);glFrontFace(pass==1?GL_CW:GL_CCW);
    glBindVertexArray(scenery.vao);
    auto draw=[&](unsigned j){glDrawElements(GL_TRIANGLES,pack.batches[j],GL_UNSIGNED_INT,reinterpret_cast<void*>(uintptr_t(pointers[j])));};
    auto range=[](Slice s){glDrawElements(GL_TRIANGLES,s.count,GL_UNSIGNED_INT,reinterpret_cast<void*>(uintptr_t(s.start)*4));};
    const bool night=in.lighting==3;
    if(in.boat){
        // 只画船和远岸，不提交花草、荷叶或木桩。远山、岛屿不参与近景阴影。
        glBindVertexArray(lake.vao);
        range(lakeParts[1]);
        if(pass!=2){range(lakeParts[2]);range(lakeParts[3]);}
        glBindVertexArray(scenery.vao);
    }else{
        draw(0);range(pack.leaves);
        if(!night){range(pack.birds);range(pack.flies);}
        else{
            glBindVertexArray(lake.vao);range(lakeParts[0]);glBindVertexArray(scenery.vao);
        }
    }
    if(!night)range(pack.gulls);
    if(!in.hidePlayer)range(pack.floatMesh);
    if(pass==0)draw(4);
    // 账号纹理不可用时只展示岸景，不将示例角色或悬空的鱼竿提交到主图、阴影和倒影。
    if(!in.hidePlayer){
        draw(in.willow?3:2);
        const bool blend=skinLayout.translucent&&!in.baseOnly&&pass!=2;
        if(blend){
            glEnable(GL_BLEND);
            glBlendFuncSeparate(GL_SRC_ALPHA,GL_ONE_MINUS_SRC_ALPHA,GL_ONE,GL_ONE_MINUS_SRC_ALPHA);
        }
        glBindVertexArray(skin.vao);
        glDrawElements(GL_TRIANGLES,in.baseOnly?std::min(skinCount,kBaseSkinIndices):skinCount,GL_UNSIGNED_INT,nullptr);
        if(blend)glDisable(GL_BLEND);
    }
    glDisable(GL_CULL_FACE);
    if(pass==0&&!in.hidePlayer){glBindVertexArray(line.vao);glDrawElements(GL_TRIANGLES,kSegments*6,GL_UNSIGNED_INT,nullptr);}
    glFrontFace(GL_CCW);
}
void Renderer::Render(const Input& input,float time,bool force,float viewDelta){
    if(!initialized||!width||!height)return;
    Input in=input;
    if(!skinCount)in.hidePlayer=true;
    // 推镜期间和最后一帧都刷新倒影，避免反射纹理沿用上一个投影。停止后恢复原来的降频。
    force=force||pose.view.Moving();
    if(previousBaseOnly!=in.baseOnly||previousHidden!=in.hidePlayer){
        // 只有上一帧完全没有人物时，才允许保留刚复制的纯湖景。换肤本身已先清掉旧过渡。
        if(in.hidePlayer||previousBaseOnly!=in.baseOnly)EndFade();
        dirty=true;previousBaseOnly=in.baseOnly;previousHidden=in.hidePlayer;
    }
    pose.Sample(pack,in,float(width)/height,time,viewDelta);
    glBindBuffer(GL_UNIFORM_BUFFER,bones);
    glBufferSubData(GL_UNIFORM_BUFFER,0,(kRig+pack.bones)*sizeof(Transform),pose.bones.data());
    if(!in.hidePlayer)UploadLine();
    if(in.boat)glBufferSubData(GL_UNIFORM_BUFFER,kHull*sizeof(Transform),2*sizeof(Transform),&pose.bones[kHull]);
    const int light=std::clamp(in.lighting,0,3),look=light+(in.boat?4:0);
    if(previousLight!=look){
        auto l=looks[light];
        if(in.boat&&light==1){l.sun={.59f,.42f,-.869f};l.water={.302f,.473f,.589f};l.deep={.052f,.181f,.232f};}
        const Vec dir=l.sun.Unit();
        Vec sx=Vec{0,1,0}.Cross(dir).Unit(),sy=dir.Cross(sx);
        const float m[]={sx.x/10,sy.x/10,-dir.x/30,0,sx.y/10,sy.y/10,-dir.y/30,0,
                         sx.z/10,sy.z/10,-dir.z/30,0,0,0,0,1};
        glUseProgram(mesh.program);glUniformMatrix4fv(mesh.vp,1,GL_FALSE,m);glUniform1i(mesh.light,light);
        Uniform(mesh.sun,dir);Uniform(mesh.ambient,l.ambient);Uniform(mesh.key,l.key);Uniform(mesh.air,l.crest*.53f+Vec{.449f,.746f,.568f}*.47f);
        glUseProgram(sky.program);Uniform(sky.crest,l.crest);Uniform(sky.water,l.water);Uniform(sky.deep,l.deep);
        glUniform3f(sky.tint,0,0,l.streak);glUniform1i(sky.light,light);
        glUseProgram(halo.program);glUniform1i(halo.light,light);
        previousLight=look;dirty=true;
    }
    if(dirty||counter%8==0){
        // 将影图从取样槽解绑定，避免同一纹理既作目标又作输入。
        glActiveTexture(GL_TEXTURE5);glBindTexture(GL_TEXTURE_2D,0);
        glBindFramebuffer(GL_FRAMEBUFFER,shadow);glViewport(0,0,kShadow,kShadow);glClear(GL_DEPTH_BUFFER_BIT);
        Draw(2,in);glBindTexture(GL_TEXTURE_2D,textures[5]);
    }
    if(dirty||force||counter%2==0){
        glBindFramebuffer(GL_FRAMEBUFFER,mirror);glViewport(0,0,mirrorW,mirrorH);
        glClearColor(0,0,0,0);glClear(GL_COLOR_BUFFER_BIT|GL_DEPTH_BUFFER_BIT);
        Draw(1,in);
        const GLenum discard=GL_DEPTH_ATTACHMENT;glInvalidateFramebuffer(GL_FRAMEBUFFER,1,&discard);
    }
    glBindFramebuffer(GL_FRAMEBUFFER,0);glViewport(0,0,width,height);
    glClear(GL_DEPTH_BUFFER_BIT);glDisable(GL_DEPTH_TEST);glDisable(GL_CULL_FACE);
    glUseProgram(sky.program);sky.CameraData(pose);
    glUniform4f(sky.bob,pose.bob.x,in.hidePlayer?1.f:0.f,pose.bob.z,pose.nibble);
    glUniform4f(sky.touch,pose.splash.x,pose.splash.z,pose.touched,0);
    glBindVertexArray(0);glDrawArrays(GL_TRIANGLES,0,3);
    Draw(0,in);
    // 只有灯亮时才绘制小范围的加色光晕。深度测试阻止灯穿过玩家，萤火虫只在花岸提交。
    if(light==3||(light==1&&in.boat)){
        glUseProgram(halo.program);halo.CameraData(pose);glUniform1f(halo.vpHeight,float(height));
        glBindVertexArray(0);glEnable(GL_BLEND);glBlendFunc(GL_ONE,GL_ONE);glDepthMask(GL_FALSE);
        glDrawArrays(GL_POINTS,0,in.boat?1:30);
        glDisable(GL_BLEND);glDepthMask(GL_TRUE);
    }
    if(frozenFrame){
        const float k=std::clamp((time-fadeStart)/.348f,0.f,1.f);
        if(k>=1.f||in.still)EndFade();
        else{
            glUseProgram(fadeProgram);glUniform1f(fadeWeight,1.f-k*k*(3.f-2.f*k));
            glBindVertexArray(0);glDisable(GL_DEPTH_TEST);glDepthMask(GL_FALSE);
            glEnable(GL_BLEND);glBlendFuncSeparate(GL_SRC_ALPHA,GL_ONE_MINUS_SRC_ALPHA,GL_ZERO,GL_ONE);
            glDrawArrays(GL_TRIANGLES,0,3);glDisable(GL_BLEND);glDepthMask(GL_TRUE);
        }
    }
    dirty=false;counter++;
}
void Renderer::EndFade(){
    if(frozenFrame){glDeleteTextures(1,&frozenFrame);frozenFrame=0;}
}
void Renderer::BeginFade(const Input& previous,float time){
    if(!initialized||!fadeProgram||!width||!height||previous.still)return;
    // EGL 不保证交换后仍有旧颜色。在切换这一刻重画上个已确认姿态一次，直接在 GPU 内复制，
    // 不逐帧回读，不启动第二个渲染器。连切时先合成未完成的过渡，再替换临时纹理。
    Render(previous,pose.time,false);
    if(!frozenFrame)glGenTextures(1,&frozenFrame);
    glActiveTexture(GL_TEXTURE6);glBindTexture(GL_TEXTURE_2D,frozenFrame);
    glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MIN_FILTER,GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MAG_FILTER,GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_WRAP_S,GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_WRAP_T,GL_CLAMP_TO_EDGE);
    // 离屏窗口可能只有 RGB 通道，混合权重由着色器单独给出，不能要求源窗口也有 alpha。
    glCopyTexImage2D(GL_TEXTURE_2D,0,GL_RGB,0,0,width,height,0);
    if(glGetError()!=GL_NO_ERROR){EndFade();Error("scene dissolve unavailable");}
    fadeStart=time-.019f;
}
void Renderer::Release(){
    EndFade();
    glDeleteProgram(fadeProgram);
    for(auto g:{scenery,skin,line,lake}){
        glDeleteBuffers(1,&g.vbo);glDeleteBuffers(1,&g.ebo);glDeleteVertexArrays(1,&g.vao);
    }
    glDeleteBuffers(1,&bones);glDeleteTextures(6,textures);glDeleteFramebuffers(1,&shadow);
    glDeleteFramebuffers(1,&mirror);glDeleteRenderbuffers(1,&depth);
    glDeleteProgram(mesh.program);glDeleteProgram(sky.program);glDeleteProgram(halo.program);initialized=false;
}
} // namespace amcl::shore
