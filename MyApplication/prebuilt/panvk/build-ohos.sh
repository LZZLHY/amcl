#!/usr/bin/env bash
# 交叉编译 OHOS (aarch64-linux-ohos / musl) 版 Mesa panvk kbase 驱动。
#
# 已验证环境：Ubuntu 24.04 x86_64 + OpenHarmony 6.0 Release SDK (API 20)。
# 依赖（apt）：meson ninja-build python3-mako python3-yaml glslang-tools spirv-tools
#   llvm-19-dev libclang-19-dev libclc-19-dev libllvmspirvlib-19-dev clang-19
#   libdrm-dev libelf-dev libexpat1-dev zlib1g-dev libzstd-dev patchelf bison flex
#
# 用法：
#   OHOS_SDK_HOME=/opt/ohos-sdk/linux PANVK_WORK=/tmp/panvk-ohos ./build-ohos.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SDK="${OHOS_SDK_HOME:-/opt/ohos-sdk/linux}"
WORK="${PANVK_WORK:-/tmp/panvk-ohos}"
MESA_DIR="$WORK/mesa"
DEPS="$WORK/ohos-deps"
HOST_TOOLS="$WORK/host-tools/bin"
JOBS="${JOBS:-$(nproc)}"
MESA_COMMIT="cf5d55b6f4c7cb38a7ba1c179568f5728896c7fc"

CC="$SDK/20/native/llvm/bin/clang"
CXX="$SDK/20/native/llvm/bin/clang++"
SYSROOT="$SDK/20/native/sysroot"
LLVM_BIN="$SDK/20/native/llvm/bin"
[ -x "$CC" ] || { echo "[!] 找不到 $CC（检查 OHOS_SDK_HOME 是否指向 .../ohos-sdk/linux）" >&2; exit 1; }

mkdir -p "$WORK" "$HOST_TOOLS"

# ---------------------------------------------------------------------------
# 1. Mesa fork（Alhkxsj/mesa: Mesa 26.3 + kbase 后端，支持 CSF uAPI 到 1.38）
# ---------------------------------------------------------------------------
if [ ! -d "$MESA_DIR/.git" ]; then
  git clone https://github.com/Alhkxsj/mesa "$MESA_DIR"
fi
git -C "$MESA_DIR" fetch origin "$MESA_COMMIT" --depth 1 2>/dev/null || true
git -C "$MESA_DIR" checkout --detach "$MESA_COMMIT"
git -C "$MESA_DIR" reset --hard
git -C "$MESA_DIR" apply "$HERE/patches/0001-skip-display-wsi-when-platforms-empty.patch"
git -C "$MESA_DIR" apply "$HERE/patches/0002-kbase-mem-import-32-byte-shape.patch"

# ---------------------------------------------------------------------------
# 2. 宿主工具（mesa_clc / vtn_bindgen2 / panfrost_compile）原生构建
# ---------------------------------------------------------------------------
if [ ! -x "$HOST_TOOLS/mesa_clc" ]; then
  echo "[*] 构建宿主 Mesa 工具 ..."
  mkdir -p "$WORK/hostbin"
  [ -x /usr/bin/llvm-config-19 ] && ln -sf /usr/bin/llvm-config-19 "$WORK/hostbin/llvm-config"
  rm -rf "$WORK/mesa-host"
  PATH="$WORK/hostbin:$PATH" meson setup "$WORK/mesa-host" "$MESA_DIR" \
    -Doptimization=2 -Ddebug=false \
    -Dvulkan-drivers=panfrost -Dgallium-drivers= -Dpanfrost-kmds=kbase \
    -Dpanfrost-rust=false -Dpanfrost-disassemble=false -Dplatforms= \
    -Degl=disabled -Dglx=disabled -Dopengl=false -Dgles1=disabled -Dgles2=disabled \
    -Dllvm=enabled -Dmesa-clc=enabled -Dinstall-mesa-clc=true \
    -Dprecomp-compiler=enabled -Dinstall-precomp-compiler=true \
    -Dbuild-tests=false -Dvalgrind=disabled
  PATH="$WORK/hostbin:$PATH" ninja -C "$WORK/mesa-host" -j"$JOBS" \
    src/compiler/clc/mesa_clc src/compiler/spirv/vtn_bindgen2 src/panfrost/clc/panfrost_compile
  cp "$WORK/mesa-host/src/compiler/clc/mesa_clc" \
     "$WORK/mesa-host/src/compiler/spirv/vtn_bindgen2" \
     "$WORK/mesa-host/src/panfrost/clc/panfrost_compile" "$HOST_TOOLS/"
fi

# ---------------------------------------------------------------------------
# 3. OHOS cross file + libdrm
# ---------------------------------------------------------------------------
cat > "$WORK/ohos-cross.ini" <<EOF
[binaries]
c = '$CC'
cpp = '$CXX'
ar = '$LLVM_BIN/llvm-ar'
strip = '$LLVM_BIN/llvm-strip'
nm = '$LLVM_BIN/llvm-nm'
objcopy = '$LLVM_BIN/llvm-objcopy'
pkgconfig = '/usr/bin/pkg-config'

[built-in options]
c_args = ['--target=aarch64-linux-ohos', '--sysroot=$SYSROOT', '-D__MUSL__', '-D__OHOS__', '-fPIC']
cpp_args = ['--target=aarch64-linux-ohos', '--sysroot=$SYSROOT', '-D__MUSL__', '-D__OHOS__', '-fPIC']
c_link_args = ['--target=aarch64-linux-ohos', '--sysroot=$SYSROOT', '-fuse-ld=lld', '-L$DEPS/lib', '-Wl,-rpath-link,$DEPS/lib']
cpp_link_args = ['--target=aarch64-linux-ohos', '--sysroot=$SYSROOT', '-fuse-ld=lld', '-stdlib=libc++', '-L$DEPS/lib', '-Wl,-rpath-link,$DEPS/lib']

[properties]
pkg_config_libdir = '$DEPS/lib/pkgconfig'
needs_exe_wrapper = true

[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
EOF

if [ ! -f "$DEPS/lib/pkgconfig/libdrm.pc" ]; then
  echo "[*] 交叉编译 libdrm ..."
  [ -d "$WORK/libdrm/.git" ] || git clone --depth 1 https://gitlab.freedesktop.org/mesa/drm.git "$WORK/libdrm"
  rm -rf "$WORK/libdrm-build"
  PKG_CONFIG_LIBDIR=/nonexistent meson setup "$WORK/libdrm-build" "$WORK/libdrm" \
    --cross-file "$WORK/ohos-cross.ini" --prefix="$DEPS" -Dbuildtype=release \
    -Dtests=false -Dman-pages=disabled -Dintel=disabled -Dradeon=disabled -Damdgpu=disabled \
    -Dnouveau=disabled -Dvmwgfx=disabled -Domap=disabled -Dexynos=disabled -Dtegra=disabled \
    -Dvc4=disabled -Detnaviv=disabled -Dudev=false
  ninja -C "$WORK/libdrm-build" -j"$JOBS"
  meson install -C "$WORK/libdrm-build"
fi

# ---------------------------------------------------------------------------
# 4. 交叉构建 panvk（headless WSI，纯 C 构建，-Dpanfrost-rust=false）
# ---------------------------------------------------------------------------
echo "[*] 交叉配置 Mesa panvk ..."
rm -rf "$WORK/mesa-build-ohos"
PATH="$HOST_TOOLS:$PATH" PKG_CONFIG_LIBDIR="$DEPS/lib/pkgconfig" \
  meson setup "$WORK/mesa-build-ohos" "$MESA_DIR" --cross-file "$WORK/ohos-cross.ini" \
  -Doptimization=3 -Ddebug=false -Db_ndebug=true \
  -Dplatforms= -Dvulkan-drivers=panfrost -Dpanfrost-kmds=kbase -Dgallium-drivers= \
  -Dpanfrost-rust=false -Dpanfrost-disassemble=false \
  -Dopengl=false -Dgles1=disabled -Dgles2=disabled -Degl=disabled -Dglx=disabled \
  -Dllvm=disabled -Dmesa-clc=system -Dprecomp-compiler=system \
  -Dbuild-tests=false -Dvalgrind=disabled

# meson 在本环境生成了空的 `-Wl,-rpath, `，会把下一个参数（libpanfrost_shared.a）吞掉。
sed -i "s|-Wl,-rpath, |-Wl,-rpath,$DEPS/lib |g" "$WORK/mesa-build-ohos/build.ninja"

echo "[*] 编译 libvulkan_panfrost.so ..."
PATH="$HOST_TOOLS:$PATH" ninja -C "$WORK/mesa-build-ohos" -j"$JOBS" \
  src/panfrost/vulkan/libvulkan_panfrost.so

# ---------------------------------------------------------------------------
# 5. 后处理并输出
# ---------------------------------------------------------------------------
mkdir -p "$HERE/dist"
SO="$WORK/mesa-build-ohos/src/panfrost/vulkan/libvulkan_panfrost.so"
cp "$SO" "$HERE/dist/libvulkan_panfrost.so"
"$LLVM_BIN/llvm-strip" --strip-debug "$HERE/dist/libvulkan_panfrost.so"
patchelf --set-rpath '$ORIGIN' "$HERE/dist/libvulkan_panfrost.so"
cp "$DEPS/lib/libdrm.so.2" "$HERE/dist/" 2>/dev/null || true
cp "$WORK/mesa-build-ohos/subprojects/expat-2.5.0/libexpat.so.1.8.10" "$HERE/dist/libexpat.so.1"
echo "[ok] 产物：$HERE/dist/libvulkan_panfrost.so"
ls -l "$HERE/dist"
