/**
 * LWJGL 现代槽位的唯一运行时契约。
 *
 * 3.4.3 原子替换原 3.4.2 现代槽位；目录仍为 lwjgl-ohos，native 仍使用无版本后缀。
 * 3.2.3（_v322）与 LWJGL2 是独立兼容槽位，不得在此清单中混入。
 *
 * SHA-256 对应 prebuilt/lwjgl3/jars 经 AMCL bridge 注入、module-info/module-packages
 * 修补与 StackBackfill 后的最终制品，而不是 Maven 原始包。
 */

export interface LwjglModernJar {
  name: string;
  size: number;
  sha256: string;
}

export const LWJGL_MODERN_VERSION = '3.4.3';
export const LWJGL_MODERN_SOURCE_COMMIT = '30fac9b95f99cda97312232be25ba55297bf9951';
export const LWJGL_MODERN_MANIFEST_SHA256 = '3e49eba23cc5662f8e210b46ed9679ccd8b47b07313063fe1c69128fbc80f8c3';
export const LWJGL_MODERN_MARKER = 'amcl.lwjgl.modern-slot\nversion=3.4.3\nsource=30fac9b95f99cda97312232be25ba55297bf9951\nmanifest=3e49eba23cc5662f8e210b46ed9679ccd8b47b07313063fe1c69128fbc80f8c3\n';

export const LWJGL_MODERN_JARS: LwjglModernJar[] = [
  { name: 'lwjgl-egl.jar', size: 156721, sha256: '8836b3e7450228ed308d839f6396acbba03dd455c0d087eb7a29093632a89c68' },
  { name: 'lwjgl-freetype.jar', size: 480074, sha256: '7017e7dfdb89971e31049bf57f0449c68da103863aa75cfeef361d59c5ad5d90' },
  { name: 'lwjgl-glfw.jar', size: 160081, sha256: '29600e92e46a1246163760393c6eef842a5ee2a382990bb4b998a8022d8995fb' },
  { name: 'lwjgl-jemalloc.jar', size: 50281, sha256: 'a7fabf4332838a53cbf66d78a403f3029545cb1520d9b772f39378e5abbf78be' },
  { name: 'lwjgl-nanovg.jar', size: 84000, sha256: '1b62d7f08308d822c02ff214428011d9742d62233f0f499fb0a875492e089411' },
  { name: 'lwjgl-openal.jar', size: 155021, sha256: '8a74f73879c9c34fc94d19e3f120c873281bcf08bddd045836c9a4afa8443e30' },
  { name: 'lwjgl-opengl.jar', size: 954155, sha256: 'fe2c71b7570f5786ad58d3cb9026244f9703a13e959dd0ee66687a1dcb182b7d' },
  { name: 'lwjgl-opengles.jar', size: 377961, sha256: 'b1a9782964ac0432fecb3d5b3fe253f12a53a030543b75d031c7404b755e0a55' },
  { name: 'lwjgl-sdl.jar', size: 1007130, sha256: '03602db0c97207e97b9d8290ea7253a378aa1265e58a44faeb574a2cbf990418' },
  { name: 'lwjgl-shaderc.jar', size: 158422, sha256: 'c7f4e5792b6f8ff06bd8bd5018c9b3bade7f776808b32f7fea743aad1bd9e6e3' },
  { name: 'lwjgl-spng.jar', size: 124030, sha256: '5e7230e083f0d46a5f755f4ec3227da1fdbc36cf1938762ae73bfa2bb70eead1' },
  { name: 'lwjgl-spvc.jar', size: 155681, sha256: 'dfab92f12255a026bb879c3058b622c4cd43a3f4a8946de539bf292e6583a1d4' },
  { name: 'lwjgl-stb.jar', size: 149344, sha256: '1ef1000e939a8dc4cd6276831f64e412eefd6f5fb0d8101a4717796f5ac52a96' },
  { name: 'lwjgl-tinyfd.jar', size: 16339, sha256: 'c845f99e7cadd69b346927f6d3b9126c7739a6afa338bc928b44e7638d882904' },
  { name: 'lwjgl-vma.jar', size: 113452, sha256: 'fb4888998a460bd7899b260945c2ceb89f40b696a12978ba02117dee6361914c' },
  { name: 'lwjgl-vulkan.jar', size: 9188143, sha256: '85639bbcac27a5d476a806e326127e600007e25561886de3447c40191ea8e967' },
  { name: 'lwjgl.jar', size: 1274323, sha256: '25c4e24cdb42e9773a5e5ebbaf7f3faa432df94edca51e2e23cc0a8fc8bc2a05' },
];
