#pragma once
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstddef>
#include <vector>

// 贴图、UI、计时与设备 API 都留在边界层。该模块也在宿主直接执行，验证三维方向与生命周期。
namespace amcl::shore {
struct Vec {
    float x{}, y{}, z{};
    Vec operator+(Vec v) const { return {x+v.x,y+v.y,z+v.z}; }
    Vec operator-(Vec v) const { return {x-v.x,y-v.y,z-v.z}; }
    Vec operator*(float k) const { return {x*k,y*k,z*k}; }
    Vec Cross(Vec v) const { return {y*v.z-z*v.y,z*v.x-x*v.z,x*v.y-y*v.x}; }
    float Dot(Vec v) const { return x*v.x+y*v.y+z*v.z; }
    Vec Unit() const { return *this * (1.f/std::sqrt(std::max(.000001f,Dot(*this)))); }
};
struct Transform {
    // 三行仿射矩阵与 GPU 的 vec4 数组一一对应，省去逐帧转置和对象分配。
    float m[12]{1,0,0,0, 0,1,0,0, 0,0,1,0};
    Vec Dir(Vec v) const;
    Vec Point(Vec v) const { return Dir(v)+Vec{m[3],m[7],m[11]}; }
    Transform operator*(const Transform& b) const;
    Transform InverseRotation() const;
    static Transform At(Vec p);
    static Transform Basis(Vec x, Vec y, Vec z, Vec p={});
    static Transform Rotate(float x,float y,float z,bool yxz=false);
};
struct Camera {
    Vec eye, right, up, forward;
    float aspect{}, span{}, centerX{}, centerY{};
    void Set(float aspectRatio, bool compact, float drag, float tilt, float zoom, float framing, bool boat, bool night);
    // 在相同取景和缩放下确定水天主光方向，手动转镜不改变世界中的星月和反光方位。
    float lightBearing{}, moonHeight{};
    Vec Project(Vec point) const;
    bool Water(float x,float y,Vec& result) const;
};
struct Vertex {
    int16_t x,y,z;
    uint16_t bone;
    int8_t nx,ny,nz;
    uint8_t kind,r,g,b,aux;
};
static_assert(sizeof(Vertex)==16 && sizeof(Transform)==48);
constexpr unsigned kRig=13, kMaxJoints=160, kBatches=5;
constexpr size_t kMaxArchive=5*1024*1024;
constexpr unsigned kHull=157, kBeacon=158, kLakeBatches=4;
constexpr size_t kMaxLakeBytes=1024*1024;
struct Slice { unsigned start{},count{}; };
// 增量网格使用独立签名和严格分组，原包的天空、人物和骨骼轨道只加载一次。
struct LakeMesh {
    std::vector<uint8_t> data;
    std::array<Slice,kLakeBatches> ranges{};
    unsigned vertices{},indices{};
    bool Load(const uint8_t* source,size_t bytes);
};
// shore-v1 每条鱼顺序包含 13 节脊柱与两对胸鳍。加载时验证轨道分组，保留原有尺寸。
struct FishRig {
    unsigned base{};
    float size{};
};
struct Pack {
    // 仅初始化上传时保留解压区，上传后只常驻骨骼关键帧和默认皮肤。
    std::vector<uint8_t> decoded;
    std::vector<int16_t> poses;
    std::array<uint8_t,kMaxJoints> type{};
    std::array<unsigned,kBatches> batches{};
    std::array<FishRig,2> carp{};
    // 原动态批次内的连续子区间，避免船景和夜景提交整片花岸的顶点。
    Slice leaves,gulls,birds,flies,floatMesh;
    unsigned vertices{}, indices{}, bones{}, frames{}, seconds{}, skyWidth{}, skyHeight{};
    const uint8_t *mesh{}, *elements{}, *sky{};
    std::array<uint8_t,64*64*4> fallback{};
    bool Load(const uint8_t* source,size_t bytes);
    void DropUpload();
};
enum class Gesture : int { None, Salute, Tug, Bird, Ripple, Startle };
struct Input {
    // 相机、主题和服装均按最新值覆盖；手势另有单调序号，不积压历史帧。
    float yaw{},pitch{},zoom{1},x{},y{};
    int lighting{};
    bool boat{};
    bool compact{},watch{},slim{},willow{},baseOnly{},still{},hidePlayer{};
    uint64_t event{};
};
// 观景取景与手动旋转共用同一组连续参数，退场时以最后一次实际画面为起点。
struct ViewMotion {
    struct Framing { float mix{},yaw{},pitch{},zoom{1}; };
    Framing current,origin;
    float progress{1};
    bool initialized{},watch{},manual{};
    bool Moving() const { return progress<1; }
    void Advance(const Input& input,float dt);
};
// 鱼的姿态独立于水纹寿命。输入只改变目标，位置只能由前进速度和转向积分得到。
struct Swimmer {
    Vec position{},target{};
    float heading{},turn{},speed{},dive{},phase{};
    float interest{},alarm{},coast{};
    bool ready{};
    void Startle(Vec source);
    void Advance(const Pack& pack,const FishRig& rig,float time,float dt,float narrow,int index,Vec avoidance);
    void Articulate(Transform* joints,float size) const;
};
struct Pose {
    std::array<Transform,kMaxJoints> bones{};
    Camera camera;
    ViewMotion view;
    Vec hand,elbow,tip,bob,splash,lamp;
    // 船体变换是玩家、钓具、风灯和水线的唯一空间基准。
    Transform toDeck;
    bool afloat{};
    float time{},narrow{},nibble{},touched{-100},greet{-100},tug{-100},hop{-100};
    std::array<Swimmer,2> fish{};
    uint64_t event{};
    Gesture tap{Gesture::None};
    void Sample(const Pack& model,const Input& input,float aspect,float clock,float viewDelta=-1.f);
    void Trigger(const Pack& pack,const Input& input);
};
// 基础层、原图外层、立体轮廓按顺序排列。任何细节取舍都不能截断前两段，关节共享原骨骼。
constexpr unsigned kBaseSkinIndices=360,kPlainQuads=120,kReliefQuads=3072;
struct SkinLayout {
    unsigned flatIndices{},raisedParts{},flatParts{};
    bool translucent{};
};
SkinLayout SkinMesh(bool slim,bool baseOnly,const uint8_t* pixels,int size,
                    std::vector<Vertex>& vertices,std::vector<uint32_t>& elements,bool premultiplied=false);
// 浮漂共用骨骼 2，顶端和钓线连接点来自同一局部坐标。网格只在上传场景时构造。
constexpr float kFloatEye=188.f/1024.f;
void FloatMesh(std::vector<Vertex>& vertices,std::vector<uint32_t>& elements);
struct Budget { int width,height; };
Budget BufferSize(int width,int height);
int IntervalMs(bool visible,bool still,bool dirty,float sinceInput,float meanCost);
} // namespace amcl::shore
