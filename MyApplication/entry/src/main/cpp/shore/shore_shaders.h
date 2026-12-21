#pragma once
// 不拷贝浏览器的全屏后处理链。三维静景、骨骼与水面共享相机，主画面一次着色，倒影降低分辨率。
namespace amcl::shore {
constexpr const char* kMeshVS=R"GLSL(#version 300 es
precision highp float;
precision highp int;
layout(location=0) in vec3 coord;
layout(location=1) in uint joint;
layout(location=2) in vec3 axis;
layout(location=3) in uint material;
layout(location=4) in vec4 color;
layout(std140) uniform Bones { highp vec4 part[480]; };
uniform vec4 rightAxis, upAxis, forwardAxis;
uniform vec3 eye;
uniform float clock,eyeOffset;
uniform int pass;
uniform mat4 shadeVP;
out vec3 normalW, pos;
out vec4 albedo;
flat out uint typeId;
out vec4 projected;
void main(){
  int i=int(joint)*3;
  // 远山的 16 位顶点单位为 1/128，其余近景为 1/1024。
  vec3 local=coord*(material>=70u?1./128.:1./1024.);
  // 刚性零号骨骼代表整个预先合批的岸线，省去每个草叶的矩阵读取。
  vec3 p=local;
  normalW=axis;
  if(i>0){
    vec4 a=part[i],b=part[i+1],c=part[i+2];
    p=vec3(dot(a.xyz,local)+a.w,dot(b.xyz,local)+b.w,dot(c.xyz,local)+c.w);
    normalW=normalize(vec3(dot(a.xyz,axis),dot(b.xyz,axis),dot(c.xyz,axis)));
  }
  if(material>=45u&&material<=47u){
    float w=sin(p.x*.847+p.z*.413+clock*1.48)*.67+sin(p.x*1.493-p.z*.631+clock*2.49)*.33;
    p.xz+=w*clamp((p.y-.886)*.84,0.,1.24)*vec2(.116,.048);
  }
  if(material==52u)p.xy+=vec2(.48,.213)*sin(vec2(clock*.46,clock*.86)+color.a*.03125);
  typeId=material;albedo=color;pos=p;projected=shadeVP*vec4(p,1.);
  // 厚度与内壁沿用高清皮肤，按两个 16 位量解码 UV。先在顶点处解码再插值。
  if(material==15u||material==16u)albedo=vec4((color.rg+256.*color.ba)/32.,0.,0.);
  if(pass==2){gl_Position=projected;return;}
  if(pass==1)p.y=-p.y;
  if(material==40u||material==41u)p.y*=.354;
  vec3 d=p-eye;
  float z=dot(d,forwardAxis.xyz);
  gl_Position=vec4(dot(d,rightAxis.xyz)*rightAxis.w+forwardAxis.w*z,
    dot(d,upAxis.xyz)*upAxis.w+(1.-2.*eyeOffset)*z,1.0134228*z-4.0268456,z);
}
)GLSL";
constexpr const char* kMeshFS=R"GLSL(#version 300 es
precision highp float;
precision highp int;
in vec3 pos,normalW;
in vec4 albedo,projected;
flat in uint typeId;
uniform sampler2D skin;
uniform highp sampler2DShadow shadowMap;
uniform vec3 sun,ambient,keyLight,air;
uniform vec3 eye,lamp,celestial;
uniform int boating,lightMode;
uniform int pass;
uniform float clock;
out vec4 outputColor;
float hash(vec3 v){
 vec3 p=fract(v*.1031);p+=dot(p,p.yzx+33.33);return fract((p.x+p.y)*p.z);
}
void main(){
 uint kind=typeId;
 if(pos.y<-.016&&kind!=40u&&kind!=41u&&kind!=31u)discard;
 vec3 base=albedo.rgb/255.;
 bool player=kind>=13u&&kind<=16u;
 float opacity=1.;
 bool night=lightMode==3;
 bool dusk=lightMode==1;
 if(kind>=70u){
   // 四层山脊的山肩、雾带和松林剪影保留原型网格的深度与坡向。日月附近降低远景对比。
   float layer=smoothstep(70.,73.8,float(kind));
   float relief=(albedo.r-127.)/126.+.166*(albedo.b-127.)/126.;
   float fog=pow(max(.0,1.-base.g),1.64);
   float shaft=exp(-abs(atan(pos.x-eye.x,eye.z-pos.z)-celestial.x)*5.28);
   float nearSlope=pow(layer,.754);
   vec3 farTone=dusk?vec3(.894,.586,.576):vec3(.561,.778,.805);
   vec3 nearTone=dusk?vec3(.194,.169,.237):vec3(.119,.368,.412);
   vec3 land=mix(farTone,nearTone,nearSlope);
   float ridge=.935+.041*sin(pos.x*.43+pos.z*.331)+.022*sin(pos.x*1.083-pos.y*.86);
   land=land*ridge+vec3(.106,.105,.094)*relief*(1.-layer*.33);
   vec3 fogTone=dusk?vec3(1.,.764,.518):vec3(.812,.898,.826);
   land=mix(land,fogTone,(.119+.231*fog)*(1.-layer*.681)+shaft*(dusk?.448:.125));
   if(dusk)land+=vec3(.12,.038,.025)*shaft;
   if(lightMode==2)land=mix(land,vec3(.712,.701,.764)+vec3(.171,.125,.094)*fog-.247*nearSlope,.643);
   if(night)land=mix(vec3(.164,.261,.447),vec3(.032,.074,.143),nearSlope)+
        vec3(.083,.123,.184)*(.073+.53*fog+shaft*.813+relief*.176);
   outputColor=vec4(land,1.);return;
 }
 if(kind>=64u){
   vec3 haze=night?vec3(.095,.165,.315):dusk?vec3(.722,.464,.387):vec3(.464,.641,.691);
   vec3 coast=base*(.671+.392*max(.0,dot(normalize(normalW),sun))+.081*normalW.y);
   coast=mix(coast*(night?.374:1.),haze,lightMode==2?.432:.355);
   if(kind==66u){
     float watts=(night?1.:dusk?.62:0.)*albedo.a/32.;
     coast=mix(vec3(.257,.218,.201),vec3(1.18,.922,.429),min(1.,watts*1.421));
   }
   outputColor=vec4(coast,1.);return;
 }
 if(player){
   vec4 s=texture(skin,albedo.rg/64.);
   if(kind==13u){
     base=mix(vec3(.635,.466,.32),s.rgb,s.a);
   }else{
     // 半透明层保留原图覆盖率，不向空白区域填肤色，也不把玻璃当作实心遮光体。
     if(s.a==0.||(pass==2&&s.a<.5))discard;
     opacity=s.a;
     base=albedo.b>.5?min(s.rgb/s.a,vec3(1.)):s.rgb;
   }
 }
 if(pass==2){
   if(kind==52u||kind==30u||kind==62u)discard;
   outputColor=vec4(1.);return;
 }
 vec3 n=normalize(normalW);
 vec3 sh=projected.xyz*.5+.5;
 float diffuse=max(.0,dot(n,sun));
 float shadow=1.;
 if(all(greaterThan(sh,vec3(.001)))&&all(lessThan(sh,vec3(.999)))){
   shadow=texture(shadowMap,vec3(sh.xy,sh.z-.00076-.00136*(1.-diffuse)));
   shadow=mix(shadow,1.,smoothstep(.421,.496,max(abs(sh.x-.5),abs(sh.y-.5))));
 }
 float up=.5+.5*n.y;
 vec3 warm=keyLight*diffuse*(.09+.91*shadow);
 float flicker=sin(pos.x*6.8+pos.z*4.2+clock*.96)+sin(pos.y*7.8+pos.x*3.5-clock*.871);
 vec3 reflected=vec3(.122,.178,.141)*(.79-.394*n.y)+vec3(.058,.124,.115)*max(0.,1.-.38*pos.y)*(.61+.26*flicker);
 vec3 c;
 if(kind>=42u){
   float patchy=hash(floor(pos*6.7))-.5;
   float fine=hash(floor(pos*22.1))-.5;
   vec3 light=ambient*(.603+.314*up)+warm*.91+vec3(.099,.135,.088);
   float field=.948+.049*sin(pos.x*1.75+pos.z*2.154+sin(pos.x*2.3));
   if(kind==52u&&night)discard;
   if(kind==46u||kind==47u||kind>=50u){
     c=base*(.603*light+.407);
     if(kind==52u)c=base*1.18;
     if(kind==54u)c=base*(light*.565+.493)+vec3(.026,.015,.011);
   }else{
     c=(base+.089*patchy+.044*fine)*light*field;
     if(kind==42u||kind==48u)c+=vec3(.036,.057,.084)*(1.-shadow*diffuse);
     if(kind==44u||kind==45u)c+=base*vec3(.113,.087,.019)*shadow;
     if(kind==49u)c+=vec3(.062,.088,.033);
     c*=.816+.184*smoothstep(-.11,.978,pos.y);
   }
 }else{
   if(!player)base+=(hash(floor(pos*12.3))-.5)*.058;
   if(kind>=32u&&kind<=35u){
     float longitudinal=pos.x*.889-pos.z*.453;
     float band=kind==34u?pos.x+pos.z:pos.y+pos.z*.079;
     float grain=hash(floor(vec3(longitudinal*3.4,band*27.,pos.z*2.6)));
     base+=vec3(.112,.092,.061)*(grain-.5);
     base*=.64+.36*smoothstep(-.021,.28,pos.y);
   }
   c=base*(ambient*(.76+.359*up)+warm+reflected);
   c+=vec3(.026,.04,.053)*(1.-diffuse*shadow);
   if(player){
     // 深色皮肤的基色接近零，只有乘性照明时手掌与躯干会连成一片。
     // 仅给暗面增加天空、湖水和侧逆光的反射，保留原贴图的黑色与饱和图案。
     c+=base*vec3(.174,.152,.107)+vec3(.035,.019,.012);
     float dark=1.-smoothstep(.025,.28,dot(base,vec3(.213,.715,.072)));
     float rim=1.-abs(dot(n,normalize(eye-pos)));
     c+=dark*(vec3(.046,.077,.096)*(.36+.64*up+.51*rim*rim)+keyLight*(.019+.103*diffuse*shadow));
   }
   if(kind==28u||kind==31u)c=mix(c,base*1.18,.352);
   if(kind==30u)c=vec3(.294,.21,.159);
   if(kind==40u||kind==41u){
     float depth=clamp(-pos.y,.0,.91);
     c=mix(base*(.895+.128*up)+.047*flicker,vec3(.036,.423,.473),clamp(depth*1.11,.164,.818));
   }
 }
 float dist=length(pos-eye);
 if(night){
   // 冷色天光保留暗色皮肤的轮廓，近水物体再补一层蓝色反射。
   vec3 shade=vec3(.132,.184,.328)*(.48+.52*up)+vec3(.032,.083,.13)*(1.-smoothstep(.07,.98,-n.y));
   shade+=vec3(.049,.076,.118)*exp(-abs(pos.y)*1.49);
   float rim=pow(max(0.,1.-clamp(dot(normalize(eye-pos),n),0.,1.)),2.74);
   c=base*(shade+vec3(.393,.535,.786)*diffuse*(.065+.935*shadow))+vec3(.007,.026,.057);
   c+=vec3(.155,.303,.48)*rim*shadow*(.048+.46*diffuse);
   if(kind>=43u&&kind<=49u)c=c*vec3(.638,.876,1.02)+vec3(.003,.022,.056);
   if(kind==46u||kind==54u||kind==55u)c+=base*vec3(.115,.151,.188);
   if(player){
     // 深色像素不能只乘光色。朝月面的轮廓、向上的受光面和靠灯的一侧分开补光，保留皮肤花纹。
     float dark=1.-smoothstep(.041,.269,dot(base,vec3(.213,.715,.072)));
     float facing=max(0.,dot(n,normalize(lamp-pos)));
     float proximity=1./(1.+.366*dot(pos-lamp,pos-lamp));
     c+=base*vec3(.151,.194,.246)+vec3(.022,.028,.048);
     c+=dark*(vec3(.081,.139,.203)*(.121+.42*up*up+.663*rim+.447*diffuse*shadow)
       +vec3(.258,.123,.047)*facing*proximity);
   }
   if(kind==30u||kind==31u)c+=vec3(.139,.179,.219);
   if(kind==40u||kind==41u)c=mix(c,base*vec3(.62,.59,.514),.618);
   float distant=smoothstep(1.68,12.63,-pos.z);
   c=mix(c,vec3(.076,.146,.239)+vec3(.081,.126,.181)*distant,distant*.853);
 }else if(kind!=56u&&kind!=52u)c=mix(c,air,smoothstep(23.65,34.5,dist)*.695);
 if(night||(boating==1&&dusk)){
   float power=night?1.:.477;
   // 风灯来自真实世界坐标。小舟只有一盏，花岸的第二盏只影响右岸附近。
   vec3 warmLamp=vec3(0.);
   int count=boating==1?1:2;
   for(int j=0;j<count;++j){
     vec3 lightPos=j==0?lamp:vec3(4.354,1.408,.926);
     vec3 v=lightPos-pos;
     float r2=dot(v,v);
     if(r2<72.){
       vec3 dir=v*inversesqrt(max(.015,r2));
       float facing=max(.0,dot(n,dir));
       float intensity=(j==0?5.6:2.88)/(1.+.898*r2);
       float spec=pow(max(.0,dot(n,normalize(dir+normalize(eye-pos)))),13.);
       warmLamp+=vec3(1.38,.764,.294)*intensity*(base*(.136+.864*facing)+.059*spec+.017);
     }
   }
   float k=dot(warmLamp,vec3(.31,.576,.114));
   float cover=player?1.:kind>=43u&&kind<=49u?.486:.755;
   c+=power*warmLamp*cover/(1.+k*(player?.724:1.084));
   if(player)c+=base*vec3(.243,.132,.058)*power*exp(-abs(pos.x+.511)*.68);
 }
 // 凹处的环境光略弱于外表面，顶部仍吃到日光与船灯。色相来自对应的真实皮肤像素。
 if(kind==16u)c*=.83;
 if(kind==15u)c*=.91+.09*up;
 if(kind==62u)c=night||dusk?base*vec3(1.94,1.58,.971):vec3(.39,.397,.35)+base*vec3(.34,.298,.197);
 if(kind==63u)c=base*(.397+.32*up+.13*diffuse)+.13*vec3(1.,.491,.167);
 c=c/(1.+.48*max(c-.833,vec3(0.)));
 outputColor=vec4(c,opacity);
}
)GLSL";
constexpr const char* kBackdropVS=R"GLSL(#version 300 es
out vec2 uv;
void main(){
  uv=vec2(float((gl_VertexID<<1)&2),float(gl_VertexID&2));
  gl_Position=vec4(uv*2.-1.,.9999,1.);
}
)GLSL";
constexpr const char* kBackdropFS=R"GLSL(#version 300 es
precision highp float;
in vec2 uv;
uniform vec4 rightAxis,upAxis,forwardAxis;
uniform vec3 eye;
uniform float eyeOffset,clock;
uniform vec3 crest,basin,deepWater,tint;
uniform vec4 bob,touch;
uniform sampler2D day,evening,mirrorTex,noiseTex;
uniform int lightMode,boating;
uniform vec3 celestial,lamp;
uniform vec4 deck[3];
out vec4 pixel;
// 天球和水面使用相同的日月方位。天空只在像素可见的一段采样，夜空不需要远端天气贴图。
vec3 nightSky(vec2 uv){
  float h=uv.y+(boating==1?0.:.103);
  float fog=1.-smoothstep(-.002,.179,h);
  vec3 sky=mix(vec3(.029,.052,.159),vec3(.131,.347,.576),fog);
  sky=mix(sky,vec3(.255,.471,.588),1.-smoothstep(-.06,.035,h));
  vec2 cell=uv*74.;
  float r=textureLod(noiseTex,(floor(cell)+.5)/128.,0.).r;
  vec2 dotAt=fract(cell)-.5+.427*(fract(r*vec2(43.77,113.25))-.5);
  float stars=step(.873,r)*(1.-smoothstep(.013,.082,length(dotAt)));
  sky+=vec3(.661,.826,1.)*stars*(.661+.303*cos(clock*.88+r*86.079));
  vec2 m=(uv-celestial.xy)/.0239;
  vec2 g=floor(m*8.+.5)/8.;
  float d=length(m);
  float maria=step(.87,length(g))*.123;
  maria+=.196*step(length(g-vec2(-.38,.245)),.272)+.163*step(length(g-vec2(.348,-.294)),.243);
  maria+=.087*step(length(g-vec2(-.08,-.53)),.113)+.099*step(length(g-vec2(.55,.269)),.151);
  sky+=vec3(.254,.396,.524)*(.874*exp(-d)+.557*exp(-.119*d*d));
  vec2 wisps=uv*vec2(.099,.437)+vec2(clock*.000042,.0);
  float low=textureLod(noiseTex,wisps,0.).r*.67+textureLod(noiseTex,2.69*wisps,0.).r*.33;
  sky+=vec3(.084,.094,.169)*smoothstep(.36,.911,low)*(1.-smoothstep(.0,.168,h));
  return mix(sky,vec3(.934,1.016,1.086)-vec3(1.26,.937,.43)*maria,step(length(g),.994));
}
vec3 lakeSky(vec2 uv){
  if(lightMode==1){
    vec2 p=vec2(.6718+(uv.x-celestial.x)/1.365,.7525-(uv.y-.046-.014*celestial.z)/.452);
    p.x=1.-abs(1.-mod(p.x,2.));
    vec3 gold=texture(evening,clamp(p,.001,.999)).rgb;
    float d=length(uv-vec2(celestial.x,.046+.014*celestial.z));
    return gold+vec3(1.,.698,.382)*(.179*exp(-d*8.)+.464*exp(-d*44.)+.51*(1.-smoothstep(.015,.018,d)));
  }
  vec2 p=vec2(.514+(uv.x-.336)/1.083,.735-(uv.y-.022)/.368);
  p.x=1.-abs(1.-mod(p.x,2.));
  vec3 spring=texture(day,clamp(p,.001,.999)).rgb;
  return lightMode==2?mix(spring*vec3(.672,.817,.948),vec3(1.,.762,.719),.472-.33*smoothstep(.01,.268,uv.y)):spring;
}
// 船灯和木桩的暖色倒影仅限光源到相机之间，波纹扰动来自水面的同一组采样。
vec3 lampPath(vec2 xy,vec3 src,float a,float b,float c){
  vec2 origin=src.xz-eye.xz,r=xy-eye.xz;
  float full=length(origin);
  vec2 dir=origin/max(.1,full);
  float gap=full-dot(r,dir);
  float width=.136+max(0.,gap)*.092;
  float x=dot(r,vec2(-dir.y,dir.x))/width+(a-.5)*1.7+(b-.5)*.4;
  float bits=smoothstep(.477,.743,.22*a+.54*b+.24*c);
  float range=smoothstep(-.34,.23,gap)*(1.-smoothstep(2.98,9.1,gap));
  return vec3(1.,.576,.248)*exp(-.93*x*x)*range*(.067+.24*bits+bits*bits*.527);
}
float ripple(vec2 p,float t,float range){
  float age=fract(t),r=length(p);
  return (1.-smoothstep(.004,.029,abs(r-.072-age*range)))*pow(1.-age,1.53)*smoothstep(.0,.112,age);
}
void main(){
 vec2 q=uv*2.-1.;
 vec3 d=normalize(forwardAxis.xyz+rightAxis.xyz*((q.x-forwardAxis.w)/rightAxis.w)+upAxis.xyz*((q.y-(1.-2.*eyeOffset))/upAxis.w));
 bool night=lightMode==3,boat=boating==1;
 if(d.y>-.004||(!boat&&eye.z+eye.y*d.z/(-d.y)<-4.6)){
   vec2 angle=vec2(atan(d.x,-d.z),asin(clamp(d.y,-1.,1.)));
   if(night){pixel=vec4(nightSky(angle),1.);return;}
   if(boat){pixel=vec4(lakeSky(angle),1.);return;}
   vec2 p=vec2(.628+angle.x/.984,.688+angle.y/.263);
   p.x=1.-abs(1.-mod(p.x,2.));
   vec3 sky=texture(day,vec2(p.x,clamp(1.-p.y,.003,.997))).rgb;
   if(lightMode==1)sky=texture(evening,vec2(1.-p.x,clamp(.434-asin(d.y)/.325,.003,.997))).rgb;
   if(lightMode==2)sky=mix(sky*vec3(1.01,.918,.968),vec3(.998,.84,.922),.483);
   sky=mix(sky,crest,.17*(1.-smoothstep(-.186,.176,d.y)));
   pixel=vec4(sky,1.);return;
 }
 vec2 xy=eye.xz-d.xz*eye.y/d.y;
 float t=clock;
 // 小尺寸无缝噪声只上传一次。三组不同波长与相位同时为水面高光和倒影提供扰动。
 vec2 a=xy+vec2(.178*sin(xy.y*1.23-t*.34),.049*sin(xy.x*1.44+t*.615));
 float b=texture(noiseTex,a*vec2(.013,.067)+t*vec2(.002,-.004)).r;
 float r=texture(noiseTex,a*vec2(.039,.17)+t*vec2(-.007,.005)+b*.008).r;
 float f=texture(noiseTex,a*vec2(.081,.338)+t*vec2(.009,.007)).r;
 float w=(b-.5)*.67+(r-.5)*.399+(f-.5)*.191;
 vec2 wake=xy-bob.xz;
 float ring=bob.y>.5?0.:ripple(wake,t/2.43,1.)+ripple(wake,t/2.43+.471,.87);
 float lap=0.;
 if(boat){
   vec4 p=vec4(xy.x,0.,xy.y,1.);
   vec2 rel=vec2(dot(deck[0],p),dot(deck[2],p));
   float x=clamp(rel.x*.24,-1.,1.),v=abs(x*x*x);
   float hullWidth=1.081-(x>0.?.926:.442)*v;
   vec2 side=vec2(max(-rel.x-4.298,rel.x-3.962),abs(rel.y+1.311)-max(.047,hullWidth));
   float edge=length(max(side,vec2(0.)))+min(0.,max(side.x,side.y));
   if(edge<1.){
      float band=edge+.046*sin(t*1.53+rel.x*3.67)+.036*(r-.5);
      lap=exp(-abs(band-.038)*17.74)*(.38+.61*f);
      float wash=(1.-smoothstep(.039,.746,edge))*smoothstep(-.086,.037,edge);
      ring+=.37*lap+.173*wash*exp(-abs(sin((band-t*.21+sin(rel.x*2.1)*.048)*13.))*8.);
      w+=wash*.093*sin(band*19.-t*3.97);
   }
 }
 float age=clock-touch.z;
 if(age>=0.&&age<4.){
   float delta=length(xy-touch.xy)-age*1.16;
   float amp=exp(-8.9*(delta+.17)*(delta+.17))*(1.-smoothstep(.38,4.,age));
   w+=amp*.19*sin(delta*31.);
   ring+=amp*(.45+.39*cos(delta*31.));
 }
 vec4 mirror=texture(mirrorTex,clamp(uv+vec2(.0067*(b-.5),.049*w),vec2(.002),vec2(.998)));
 float along=clamp(-d.y-.01*eyeOffset,.0,.9);
 vec3 water=mix(basin,deepWater,smoothstep(.113,.377,along));
 float distant=1.-smoothstep(.061,.309,along);
 if(boat){
   if(night)water=mix(deepWater,vec3(.101,.229,.443),distant*.851);
   else{
     vec3 colors=lakeSky(vec2(atan(d.x,-d.z)+.005*(b-.5),-d.y*.788+w*.069));
     water=mix(water,colors,(.122+.789*distant)*.914);
   }
 }else water=mix(water,crest,distant*(night?.147:.346));
 water+=vec3(.065,.092,.083)*w;
 water=mix(water,mirror.rgb,(boat?.47+.258*distant:.508)*mirror.a);
 float across=dot(normalize(d.xz),vec2(cos(celestial.x),sin(celestial.x)));
 float lobe=boat?exp(-pow(abs(across+.019*w)/(.043+.026*(1.-distant)),1.56)):exp(-8.5*abs(d.x-tint.z));
 float spec=smoothstep(.649,.814,b*.345+r*.396+f*.259);
 if(night){
   float moonLine=exp(-pow(abs(across+.021*w)/.049,1.36));
   water=water*vec3(.702,.839,.967)+vec3(.008,.012,.029);
   water+=vec3(.448,.712,1.)*moonLine*(.084+.883*spec+.033*w)*(1.-mirror.a*.723);
   water+=lampPath(xy,lamp,b,r,f);
   if(!boat)water+=lampPath(xy,vec3(4.354,1.408,.926),b,r,f)*.509;
 }else if(boat){
   vec3 hot=lightMode==1?vec3(1.15,.756,.363):crest;
   water+=hot*(.057*spec+(.112+spec*1.397+.181*distant)*lobe)*(1.-.911*mirror.a);
   if(lightMode==1)water+=lampPath(xy,lamp,b,r,f)*.547;
 }else water+=crest*(.195*spec+.016+.671*spec*lobe+.063*lobe)*(1.-.812*mirror.a);
 float rim=bob.y>.5?0.:.396*exp(-95.*abs(length(wake)-.115));
 water=mix(water,crest*1.14,clamp(ring*.752+rim,0.,.9));
 water+=vec3(.271,.379,.421)*lap*(night?.22:.68);
 if(!boat&&!night)water*=.745+.255*smoothstep(-.08,.22,uv.y);
 pixel=vec4(water,1.);
}
)GLSL";
constexpr const char* kFadeFS=R"GLSL(#version 300 es
precision mediump float;
in vec2 uv;
uniform sampler2D previous;
uniform float weight;
out vec4 pixel;
void main(){ pixel=vec4(texture(previous,uv).rgb,weight); }
)GLSL";
// 以世界坐标绘制小范围灯晕和花间微光，避免给整个首页加模糊后处理。
constexpr const char* kGlowVS=R"GLSL(#version 300 es
precision highp float;
uniform vec4 rightAxis,upAxis,forwardAxis;
uniform vec3 eye,lamp;
uniform float clock,eyeOffset,vpHeight;
uniform int lightMode;
out vec2 glow;
float rnd(float n){return fract(sin(n*31.78+18.937)*4187.544);}
void main(){
  float id=float(gl_VertexID);
  vec3 p=gl_VertexID==0?lamp:vec3(4.354,1.408,.926);
  float size=id<.5?2.425:1.884;
  float amount=lightMode==3?(id<.5?.938:.694):.566;
  if(id>1.5){
    float a=rnd(id)*16.773;
    p=vec3(-7.63+17.492*rnd(id+5.)+.486*sin(clock*.917+a),
       .668+1.914*rnd(id+8.)+.334*cos(.646*clock+a*1.557),-1.321+4.531*rnd(id+3.)+.338*cos(clock*.873+a));
    size=.138+.144*rnd(id+6.);
    amount=.029+.937*pow(.5+.5*sin(clock*1.713+a),2.);
    if(abs(p.x)<1.24)amount=0.;
  }
  vec3 d=p-eye;
  float z=dot(d,forwardAxis.xyz);
  gl_Position=vec4(dot(d,rightAxis.xyz)*rightAxis.w+forwardAxis.w*z,
     dot(d,upAxis.xyz)*upAxis.w+(1.-2.*eyeOffset)*z,1.0134228*z-4.0268456-(id<1.5?.172:0.),z);
  gl_PointSize=clamp(size*vpHeight*.5*upAxis.w/max(1.,z),1.,192.);
  glow=vec2(id,amount);
}
)GLSL";
constexpr const char* kGlowFS=R"GLSL(#version 300 es
precision highp float;
in vec2 glow;
out vec4 outputColor;
void main(){
  float d=length(gl_PointCoord*2.-1.);
  if(d>=1.)discard;
  vec3 c=glow.x<1.5?vec3(1.,.541,.169)*(.372*exp(-5.6*d*d)+.141*exp(-2.44*d*d)-.014):
    vec3(1.,.957,.443)*(1.71*(1.-smoothstep(.071,.239,d))+.455*exp(-4.*d*d)-.008);
  outputColor=vec4(c*glow.y,0.);
}
)GLSL";
} // namespace amcl::shore
