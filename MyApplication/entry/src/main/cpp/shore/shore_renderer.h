#pragma once
#include "shore_model.h"
#include <GLES3/gl3.h>

namespace amcl::shore {
// 单个线程拥有所有 GL 对象。析构前调用 Release，不能触碰游戏使用的 display、surface 或 context。
struct Renderer {
    struct Geometry { GLuint vao{},vbo{},ebo{}; };
    struct Uniforms {
        GLuint program{};
        GLint right{},up{},forward{},eye{},offset{},time{},pass{},sun{},ambient{},key{},air{},vp{};
        GLint crest{},water{},deep{},tint{},bob{},touch{},light{},boating{},lamp{},celestial{},deck{},vpHeight{};
        void Bind(GLuint id);
        void CameraData(const Pose& pose) const;
    } mesh,sky,halo;
    // 每次切换只留一张旧帧，混合完成或外观换代后立即释放。
    GLuint fadeProgram{},frozenFrame{};
    GLint fadeWeight{};
    float fadeStart{};
    Geometry scenery,skin,line,lake;
    std::array<Slice,kLakeBatches> lakeParts{};
    Pack pack;
    Pose pose;
    GLuint bones{},textures[6]{},mirror{},depth{},shadow{};
    unsigned skinCount{},skinCapacity{kPlainQuads},pointers[kBatches]{};
    SkinLayout skinLayout;
    int width{},height{},mirrorW{},mirrorH{},previousLight{-1};
    unsigned counter{};
    bool initialized{},dirty{true},previousBaseOnly{},previousHidden{};
    std::vector<Vertex> skinVertices;
    std::vector<uint32_t> skinElements;
    bool Create(const uint8_t* data,size_t bytes,const uint8_t* supplement,size_t supplementBytes);
    void Skin(const uint8_t* rgba,int size,bool slim,bool baseOnly,bool premultiplied=false);
    bool Resize(int w,int h);
    void Render(const Input& input,float time,bool force,float viewDelta=-1.f);
    void BeginFade(const Input& previous,float time);
    void EndFade();
    void Release();
private:
    void Draw(int pass,const Input& input);
    void UploadLine();
};
}
