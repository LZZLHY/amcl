#include "shore_model.h"
#include <new>
namespace amcl::shore {
namespace {
struct Box {
    int bone, u, v, outerU, outerV, width, height, depth;
    float y;
    int start, end;
};
// x/y/z 各面按标准展开图读取，右臂对应正视时的左侧。手肘和膝盖的切面只取关节边缘像素。
constexpr Box parts[] = {
    {3,16,16,16,32,8,12,4,6,0,12},{4,0,0,32,0,8,8,8,4,0,8},
    {5,40,16,40,32,4,12,4,-1,0,6},{6,40,16,40,32,4,12,4,-3,6,12},
    {7,32,48,48,48,4,12,4,-1,0,6},{8,32,48,48,48,4,12,4,-3,6,12},
    {9,0,16,0,32,4,12,4,-3,0,6},{10,0,16,0,32,4,12,4,-3,6,12},
    {11,16,48,0,48,4,12,4,-3,0,6},{12,16,48,0,48,4,12,4,-3,6,12}
};
constexpr Vec normals[]={{1,0,0},{-1,0,0},{0,1,0},{0,-1,0},{0,0,1},{0,0,-1}};
constexpr Vec across[]={{0,0,-1},{0,0,1},{1,0,0},{1,0,0},{1,0,0},{-1,0,0}};
constexpr Vec above[]={{0,1,0},{0,1,0},{0,0,-1},{0,0,1},{0,1,0},{0,1,0}};

// 在不改变皮肤展开图的前提下，为每个面建立「左上角、向右、向下」的局部坐标系。
// 接缝判断使用同一个关节的三维位置，不能直接取 PNG 上紧邻的色块。
struct Face {
    Vec corner,right,down,normal;
    int u,v,w,h;
    bool flip,cut;
    float depth;
    Vec Point(float x,float y) const { return corner+right*(x/w)+down*(y/h); }
    float V(float y) const { return v+(flip?h-y:y); }
};
// 索引方向要跟随真实法线，内壁和漂身底面仍使用场景默认的背面剔除。
void AddQuad(std::vector<uint32_t>& indices,unsigned first,Vec a,Vec b,Vec normal){
    constexpr unsigned outside[]={0,1,2,2,1,3},inside[]={0,2,1,1,2,3};
    const auto& order=a.Cross(b).Dot(normal)>0?outside:inside;
    for(unsigned i:order)indices.push_back(first+i);
}

struct Surface {
    const uint8_t* pixels;
    int size;
    bool premultiplied;
    std::vector<Vertex>& vertices;
    std::vector<uint32_t>& indices;

    uint8_t Alpha(const Face& f,int x,int y) const {
        const int row=f.v+(f.flip?f.h-1-y:y);
        return pixels[(row*size+f.u+x)*4+3];
    }
    // 原有顶点布局保留 16 字节。将精细轮廓的 UV 分成高低字节，可表示 1024 贴图的半像素。
    void Quad(int bone,const Face& f,Vec offset,Vec a,Vec b,Vec normal,int kind,
              float x,float y,float dx,float dy,bool wall=false){
        const auto first=static_cast<uint32_t>(vertices.size());
        for(unsigned j=0;j<4;++j){
            const Vec pos=offset+a*float(j&1)+b*float(j>>1);
            const float u=f.u+x+dx*float(j&1),v=f.V(y+dy*float(wall?(j&1):(j>>1)));
            const int scale=kind>=15?32:1;
            const unsigned tx=unsigned(std::round(u*64.f*scale/size)),ty=unsigned(std::round(v*64.f*scale/size));
            vertices.push_back({int16_t(std::round(pos.x*1024)),int16_t(std::round(pos.y*1024)),int16_t(std::round(pos.z*1024)),
                uint16_t(bone),int8_t(normal.x*127),int8_t(normal.y*127),int8_t(normal.z*127),uint8_t(kind),
                uint8_t(tx),uint8_t(ty),uint8_t(kind>=15?tx>>8:premultiplied),uint8_t(kind>=15?ty>>8:0)});
        }
        AddQuad(indices,first,a,b,normal);
    }
};

using Faces=std::array<Face,6>;
Faces Unfold(const Box& b,bool slim,int scale,bool outer){
    const int w=slim&&b.bone>=5&&b.bone<=8?3:b.width,d=b.depth,h=b.end-b.start;
    const int left[]={d+w,0,d,d+w,d,d*2+w},top[]={d,d,0,0,d,d};
    const float extra=outer?(b.bone==4?.624f:.234f):0;
    const float t=b.start==0?extra:0,bottom=b.end==b.height?extra:0;
    const Vec center{0,b.y+(t-bottom)*.5f,0},radius{w*.5f+extra,(h+t+bottom)*.5f,d*.5f+extra};
    auto scaled=[&](Vec q){return Vec{q.x*radius.x,q.y*radius.y,q.z*radius.z};};
    Faces faces;
    for(int f=0;f<6;++f){
        const int ox=outer?b.outerU:b.u,oy=outer?b.outerV:b.v;
        const bool cap=f==2||f==3,cut=(f==2&&b.start>0)||(f==3&&b.end<b.height);
        const int u=ox+(cut?d:left[f]),v=oy+(cut?d+(f==2?b.start:b.end-1):top[f]+(cap?0:b.start));
        const int tw=f<2?d:w,th=cut?1:cap?d:h;
        faces[f]={center+scaled(normals[f]-across[f]+above[f]),scaled(across[f])*2,scaled(above[f])*(-2),
                  normals[f],u*scale,v*scale,tw*scale,th*scale,f==3&&!cut,cut,cut?0.f:extra};
    }
    return faces;
}

// 从物理棱边落回相邻面的本地格。共边方向可能翻转，底面还需要一次 V 翻转。
bool Covered(const Surface& s,const Faces& faces,Vec point,Vec outward){
    for(const auto& next:faces)if(next.normal.Dot(outward)>.5f){
        if(next.cut)return false;
        const Vec q=point-next.corner;
        const int col=std::clamp(int(std::round(q.Dot(next.right)*next.w/next.right.Dot(next.right)-.5f)),0,next.w-1);
        const int row=std::clamp(int(std::round(q.Dot(next.down)*next.h/next.down.Dot(next.down)-.5f)),0,next.h-1);
        return s.Alpha(next,col,row)==255;
    }
    return false;
}

// 扫描透明区和实心区之间的分界，沿每条直线合并连续像素。侧壁在原图上沿边缘行或列采色，
// 即使高清贴图中相邻像素颜色不同，也无需拆成许多小方块或降采样贴图。
bool Relief(Surface& s,int bone,const Faces& faces,const bool present[6],size_t end){
    for(int face=0;face<6;++face){
        const Face& f=faces[face];
        if(!present[face]||f.cut)continue;
        bool exposed=false;
        const Vec inward=f.normal*(-f.depth);
        for(bool horizontal:{true,false}){
            const int length=horizontal?f.w:f.h,rows=horizontal?f.h:f.w;
            const Vec direction=(horizontal?f.down:f.right).Unit();
            for(int y=0;y<=rows;++y){
                auto boundary=[&](int x){
                    if(x==length)return 0;
                    auto solid=[&](int row){return s.Alpha(f,horizontal?x:row,horizontal?row:x)==255;};
                    const bool a=y>0&&solid(y-1),b=y<rows&&solid(y);
                    if(a==b)return 0;
                    const int sign=a?1:-1;
                    if(y==0||y==rows){
                        const Vec at=horizontal?f.Point(x+.5f,y):f.Point(y,x+.5f);
                        if(Covered(s,faces,at,direction*float(sign)))return 0;
                    }
                    return sign;
                };
                int start=0,side=0;
                for(int i=0;i<=length;++i){
                    const int now=boundary(i);
                    if(now==side)continue;
                    if(side){
                        if(s.indices.size()+6>end)return false;
                        const Vec p=horizontal?f.Point(start,y):f.Point(y,start);
                        const Vec q=horizontal?f.Point(i,y):f.Point(y,i);
                        const float sample=y-.5f*side;
                        s.Quad(bone,f,p,q-p,inward,direction*float(side),15,
                               horizontal?start:sample,horizontal?sample:start,
                               horizontal?i-start:0,horizontal?0:i-start,true);
                        exposed=true;
                    }
                    start=i;side=now;
                }
            }
        }
        // 在基础面位置封住外层的反面。头顶和外圈之间露出的部分是真内壁，
        // 被头、衣服、腿实际挡住的像素仍由深度测试剔除，不能全局关闭背面剔除。
        if(exposed){
            if(s.indices.size()+6>end)return false;
            s.Quad(bone,f,f.corner+inward,f.right,f.down,f.normal*(-1.f),16,0,0,f.w,f.h);
        }
    }
    return true;
}
} // namespace

SkinLayout SkinMesh(bool slim,bool baseOnly,const uint8_t* pixels,int size,
                    std::vector<Vertex>& vertices,std::vector<uint32_t>& elements,bool premultiplied){
    vertices.clear();elements.clear();
    SkinLayout result{};
    if(!pixels||size<64||size>1024||size%64!=0)return result;
    vertices.reserve(kPlainQuads*4);elements.reserve(kPlainQuads*6);
    Surface s{pixels,size,premultiplied,vertices,elements};
    // 无论高清外层有多复杂，最前面始终是相同 UV 的完整基础皮肤。没有外层时到此结束。
    for(auto b:parts)for(const auto& f:Unfold(b,slim,size/64,false))
        s.Quad(b.bone,f,f.corner,f.right,f.down,f.normal,13,0,0,f.w,f.h);
    result.flatIndices=elements.size();
    if(baseOnly)return result;
    struct Coverage { bool face[6]{};bool any{},soft{}; };
    Coverage masks[std::size(parts)]{};
    for(unsigned i=0;i<std::size(parts);++i){
        const Box& b=parts[i];
        const auto faces=Unfold(b,slim,size/64,true);
        auto& mask=masks[i];
        for(int side=0;side<6;++side){
            const auto& f=faces[side];
            // 原图没有肘、膝切面的第二层。不要将衣袖正面的一条像素放大铺满整个关节。
            if(f.cut)continue;
            for(int y=0;y<f.h;++y)for(int x=0;x<f.w;++x){
                const auto alpha=s.Alpha(f,x,y);
                if(!alpha)continue;
                mask.any=mask.face[side]=true;
                if(alpha!=255)mask.soft=result.translucent=true;
            }
            if(mask.face[side])s.Quad(b.bone,f,f.corner,f.right,f.down,f.normal,14,0,0,f.w,f.h);
        }
    }
    result.flatIndices=elements.size();
    // 按部位独立核算。半透明饰品保留准确的原图轮廓，不造不透明侧墙。
    // 复杂噪声贴图触顶时整段撤回，已完成的其他部位和原始外层均不受影响。
    for(unsigned i=0;i<std::size(parts);++i){
        const auto& mask=masks[i];
        if(!mask.any)continue;
        const auto& b=parts[i];
        const size_t begin=elements.size(),limit=begin+(b.bone==4?1024u:b.bone==3?512u:192u)*6;
        bool complete=false;
        if(!mask.soft){
            // 平面段已完全构造。内存受限时放弃未完成的侧壁，后续不会把残缺索引传入 GPU。
            try {
                complete=Relief(s,b.bone,Unfold(b,slim,size/64,true),mask.face,limit);
            }catch(const std::bad_alloc&){
                vertices.resize(begin/6*4);elements.resize(begin);
                ++result.flatParts;
                break;
            }
        }
        if(!complete){
            elements.resize(begin);vertices.resize(begin/6*4);
            ++result.flatParts;
        }else if(elements.size()>begin)++result.raisedParts;
    }
    return result;
}

// 用阶梯式方截面表现漂身。各色段之间共用接触面，宽度变化处只留露出的台阶。
void FloatMesh(std::vector<Vertex>& vertices,std::vector<uint32_t>& elements){
    struct Band { float bottom,top,half; uint8_t r,g,b; };
    constexpr Band bands[]={
        {-.058f,.001f,.055f,255,244,208},
        {.001f,.044f,.055f,241,54,32}, {.044f,.067f,.034f,255,91,42},
        {.067f,.128f,.009f,59,39,35}, {.128f,.162f,.012f,248,62,23},
        {.162f,kFloatEye,.012f,255,244,185}
    };
    vertices.clear();elements.clear();
    auto quad=[&](const Band& band,Vec n,Vec p,Vec a,Vec b){
        const auto first=static_cast<uint32_t>(vertices.size());
        for(int j=0;j<4;++j){
            const Vec x=p+a*(j&1?1.f:-1.f)+b*(j&2?1.f:-1.f);
            vertices.push_back({int16_t(std::round(x.x*1024)),int16_t(std::round(x.y*1024)),int16_t(std::round(x.z*1024)),
                2,int8_t(n.x*127),int8_t(n.y*127),int8_t(n.z*127),31,band.r,band.g,band.b,0});
        }
        AddQuad(elements,first,a,b,n);
    };
    for(unsigned i=0;i<std::size(bands);++i){
        const auto& band=bands[i];
        const float r=band.half;
        for(int face:{0,1,4,5}){
            const Vec n=normals[face];
            quad(band,n,n*r+Vec{0,(band.bottom+band.top)*.5f,0},across[face]*r,{0,(band.top-band.bottom)*.5f,0});
        }
        for(int sign:{-1,1}){
            const float adjacent=sign>0?(i+1<std::size(bands)?bands[i+1].half:0):(i?bands[i-1].half:0);
            if(adjacent>=r)continue;
            const Vec n{0,float(sign),0},p{0,sign>0?band.top:band.bottom,0};
            if(!adjacent){quad(band,n,p,{r,0,0},{0,0,r});continue;}
            const float inset=(r+adjacent)*.5f,edge=(r-adjacent)*.5f;
            for(float side:{-1.f,1.f}){
                quad(band,n,p+Vec{0,0,side*inset},{r,0,0},{0,0,edge});
                quad(band,n,p+Vec{side*inset,0,0},{edge,0,0},{0,0,adjacent});
            }
        }
    }
}
} // namespace amcl::shore
