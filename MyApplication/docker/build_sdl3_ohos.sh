#!/bin/bash
# 在 Compose builder 中从锁定提交、窗口 series 和共享宿主头交叉编译 OHOS/AArch64 SDL。
# 普通 HAP 的 SDK 工具链及原始/strip 字节锁见 prebuilt/sdl3/README.md。
set -euo pipefail

work=/build
repo=${SRC_DIR:-$work/sdl3-ohos-src}
inputs=${AMCL_SDL_INPUTS:-/sdl-inputs}
patches="$inputs/prebuilt/sdl3/upstream"
sysroot=${OHOS_SYSROOT_RW:-/ohos-sysroot-rw}
out=${OUTPUT_DIR:-/output/sdl3}
lock_field() {
    awk -v field="$1" '{sub(/\r$/, "")} /^\[/ {active=($0=="[sdl3-native]")} active && $1==field && $2=="=" {print $3; exit}' "$inputs/deps.lock"
}
url=$(lock_field repo)
pin=$(lock_field commit)
revision=$(lock_field version_string)
[[ -n "$url" && "$pin" =~ ^[0-9a-f]{40}$ && "$revision" == "SDL-${pin:0:8}-amcl-window-"* ]] || {
    echo 'ERROR: invalid SDL3 window source lock'; exit 1;
}
libdir="$sysroot/usr/lib/aarch64-linux-ohos"
[[ -f "$sysroot/usr/include/stdio.h" && -f "$libdir/libc.so" ]] || { echo 'ERROR: missing OHOS sysroot'; exit 1; }

# 工作卷只复用 Git 对象和 SDK。既有 clone 的本地改动不会被丢弃或参与编译。
if [[ ! -e "$repo" ]]; then git init --bare --quiet "$repo"; fi
[[ -e "$repo/.git" || -f "$repo/HEAD" ]] || { echo "ERROR: not a Git source: $repo"; exit 1; }
git -C "$repo" rev-parse --git-dir >/dev/null
if ! git -C "$repo" cat-file -e "$pin^{commit}" 2>/dev/null; then
    git -C "$repo" fetch --no-tags --depth=1 "$url" "$pin"
fi
attempt=$(mktemp -d "$work/sdl3-cross.XXXXXXXX")
src="$attempt/source"
build="$attempt/build"
echo "[src] $url $pin -> $src"
mkdir "$src"
git -C "$repo" -c core.autocrlf=false archive "$pin" | tar -x -C "$src"
cd "$src"
while IFS= read -r patch || [[ -n "$patch" ]]; do
    patch=${patch%$'\r'}
    [[ -z "$patch" || "$patch" == \#* ]] && continue
    echo "[patch] $patch"
    git apply "$patches/$patch"
done < "$patches/series"
python3 - "$inputs" "$src" <<'PYHEADERS'
import sys
from pathlib import Path
inputs, source = map(Path, sys.argv[1:])
sys.path.insert(0, str(inputs/'scripts/lib'))
from sdl_recipe import materialize_headers
materialize_headers(inputs, source)
PYHEADERS

# Linux builder 的编译器需显式选择 OHOS 目标；CMake 的 OHOS 分支与 SDK 使用相同的窗口配置。
cat > "$attempt/cc" <<CCEOF
#!/bin/bash
exec /usr/bin/ohos-clang --target=aarch64-linux-ohos --sysroot="$sysroot" -D__OHOS__ -DOHOS \
    -Wno-unused-command-line-argument -L"$libdir" -fuse-ld=lld "\$@"
CCEOF
chmod +x "$attempt/cc"
cat > "$attempt/toolchain.cmake" <<TCEOF
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR aarch64)
set(OHOS TRUE)
set(OHOS_ARCH "arm64-v8a")
set(CMAKE_C_COMPILER "$attempt/cc")
set(CMAKE_SYSROOT "$sysroot")
set(CMAKE_FIND_ROOT_PATH "$sysroot")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
# 能力探针必须链接目标 libc；只编译静态库会误判 sem_clockwait 存在。
set(CMAKE_PLATFORM_NO_VERSIONED_SONAME 1)
TCEOF

cmake -S "$src" -B "$build" -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE="$attempt/toolchain.cmake" -DCMAKE_BUILD_TYPE="${BUILD_TYPE:-Release}" \
    -DCMAKE_PLATFORM_NO_VERSIONED_SONAME=1 -DSDL_REVISION="$revision" \
    -DSDL_AMCL_DESKTOP_HOST=ON -DSDL_GPU=ON -DSDL_SHARED=ON -DSDL_STATIC=OFF \
    -DSDL_TESTS=OFF -DSDL_TEST_LIBRARY=OFF -DSDL_EXAMPLES=OFF \
    -DSDL_OPENGL=OFF -DSDL_WAYLAND=OFF -DSDL_X11=OFF -DSDL_KMSDRM=OFF -DSDL_CCACHE=OFF

# 固定上游的原生 sensor 分支尚未启用。核验实际存在的后端，sensor 公共入口在 ELF 中检查。
config=$(find "$build" -type f -path '*/build_config/SDL_build_config.h' -print -quit)
[[ -n "$config" ]] || { echo 'ERROR: missing SDL_build_config.h'; exit 1; }
for flag in SDL_VIDEO_DRIVER_OPENHARMONY SDL_CAMERA_DRIVER_OPENHARMONY SDL_POWER_OPENHARMONY \
            SDL_FILESYSTEM_OPENHARMONY SDL_VIDEO_OPENGL_EGL SDL_VIDEO_OPENGL_ES2 SDL_VIDEO_VULKAN; do
    grep -Fx "#define $flag 1" "$config" || { echo "ERROR: inactive $flag"; exit 1; }
done
cmake --build "$build" --target SDL3-shared --parallel "${JOBS:-$(nproc)}"
lib=$(find "$build" -type f -name 'libSDL3.so*' -print -quit)
[[ -n "$lib" ]] || { echo 'ERROR: missing libSDL3.so'; exit 1; }
# strip 前检查真正的官方驱动函数，strip 后检查架构、SONAME、注册名、配方修订和公共符号。
/usr/bin/ohos-nm --defined-only "$lib" | awk '{print $NF}' > "$attempt/defined"
for symbol in OPENHARMONY_bootstrap OPENHARMONY_CreateWindow OPENHARMONY_GLES_CreateContext; do
    grep -Fx "$symbol" "$attempt/defined" || { echo "ERROR: missing backend symbol $symbol"; exit 1; }
done
so="$attempt/libSDL3.so"
cp "$lib" "$so"
/usr/bin/ohos-strip --strip-unneeded "$so"
/usr/bin/ohos-readelf -h "$so" > "$attempt/header"
/usr/bin/ohos-readelf -d "$so" > "$attempt/dynamic"
# @@ 后缀是 ELF 默认符号版本；保留只能按特定版本查找的单 @ 符号。
/usr/bin/ohos-nm -D --defined-only "$so" | awk '{name=$NF; sub(/@@[^@]+$/, "", name); print name}' > "$attempt/exports"
strings "$so" > "$attempt/strings"
grep -E 'Class: +ELF64$' "$attempt/header"
grep -E 'Machine: +AArch64$' "$attempt/header"
grep -E '\(SONAME\).*\[libSDL3\.so\]$' "$attempt/dynamic"
for marker in openharmony 'SDL OpenHarmony/HarmonyOS video driver' "$revision"; do
    grep -Fx "$marker" "$attempt/strings" || { echo "ERROR: missing identity $marker"; exit 1; }
done
for symbol in SDL_Init SDL_Quit SDL_CreateWindow SDL_DestroyWindow SDL_ShowWindow \
    SDL_GL_CreateContext SDL_GL_LoadLibrary SDL_GL_GetProcAddress SDL_GL_MakeCurrent \
    SDL_GL_SwapWindow SDL_GL_SetAttribute SDL_PollEvent SDL_PumpEvents \
    SDL_GetKeyboardState SDL_GetModState SDL_StartTextInput SDL_SetTextInputArea \
    SDL_SetWindowRelativeMouseMode SDL_WarpMouseInWindow SDL_CreateSystemCursor \
    SDL_GetWindowPixelDensity SDL_GetWindowSizeInPixels SDL_SetWindowFullscreen \
    SDL_GetCurrentDisplayMode SDL_GetFullscreenDisplayModes SDL_SetWindowIcon \
    SDL_CreateSurfaceFrom SDL_GetPixelFormatDetails SDL_GetClipboardText \
    SDL_Vulkan_CreateSurface SDL_Vulkan_LoadLibrary SDL_SyncWindow SDL_AMCL_VulkanResourceEpoch \
    SDL_SetHint SDL_SetLogOutputFunction SDL_SetAppMetadataProperty SDL_GetSensors SDL_OpenSensor \
    SDL_GetPlatform SDL_GetTicksNS SDL_GetError SDL_free; do
    grep -Fxq "$symbol" "$attempt/exports" || { echo "ERROR: missing export $symbol"; exit 1; }
done
if grep -Fxq SDL_AMCL_ControllerHostProtocolV1 "$attempt/exports"; then
    echo 'ERROR: controller role found in window library'; exit 1
fi
/usr/bin/ohos-nm -D --undefined-only "$so" > "$attempt/imports"
grep '(NEEDED)' "$attempt/dynamic" || true
echo "Direct GL imports: $(grep -Ec '[[:space:]]gl[A-Z]' "$attempt/imports" || true)"
if grep -Eq '\(NEEDED\).*\[libc\+\+' "$attempt/dynamic" || grep -Eq '__1|__ndk1' "$attempt/exports" "$attempt/imports"; then
    echo 'ERROR: unexpected libc++ dependency'; exit 1
fi
mkdir -p "$out"
staged=$(mktemp "$out/.libSDL3.so.XXXXXXXX")
cp "$so" "$staged"
chmod 755 "$staged"
mv -f "$staged" "$out/libSDL3.so"
sha256sum "$out/libSDL3.so"
cd "$work"
rm -rf -- "$attempt"
echo "RESULT: OK —— $out/libSDL3.so"
