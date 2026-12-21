#!/bin/bash
# 从 deps.lock 的官方源码归档交叉编译下载器。SSL 与 HTTP/2 静态链入同一份 OHOS DSO。
set -euo pipefail

lock=/curl-inputs/deps.lock
archives=/build/curl-archives
work=$(mktemp -d /build/curl-build-XXXXXXXX)
prefix=$work/install
mkdir -p "$archives" "$prefix"
export PATH=/ohos-toolchain:$PATH
export CC=aarch64-linux-ohos-gcc AR=aarch64-linux-ohos-ar RANLIB=aarch64-linux-ohos-ranlib
export CFLAGS="-O2 -fPIC" LDFLAGS="-fuse-ld=lld"
jobs=${JOBS:-4}

# 只读这一节，缺字段和重复字段都拒绝。源版本不能被容器里残留的同名变量覆盖。
field() {
    awk -v key="$1" '{sub(/\r$/, "")} /^\[/{active=($0=="[curl-native]")} active && $1==key && $2=="=" {print $3; n++} END{if(n!=1) exit 1}' "$lock"
}
curl_version=$(field curl_version)
openssl_version=$(field openssl_version)
nghttp2_version=$(field nghttp2_version)

# 离线归档、复用缓存和首次在线下载均校验同一官方摘要，再解包到本轮私有目录。
unpack() {
    local url=$1 sha=$2 name=${1##*/} source
    source="$archives/$name"
    if [[ -f /curl-archives/"$name" ]]; then
        source=/curl-archives/"$name"
    elif [[ ! -f "$source" ]]; then
        curl --fail --location --retry 3 --output "$work/$name" "$url"
        printf '%s  %s\n' "$sha" "$work/$name" | sha256sum -c -
        mv "$work/$name" "$source"
    fi
    printf '%s  %s\n' "$sha" "$source" | sha256sum -c -
    tar -xf "$source" -C "$work"
}

unpack "https://github.com/openssl/openssl/releases/download/openssl-$openssl_version/openssl-$openssl_version.tar.gz" "$(field openssl_source_sha256)"
unpack "https://github.com/nghttp2/nghttp2/releases/download/v$nghttp2_version/nghttp2-$nghttp2_version.tar.xz" "$(field nghttp2_source_sha256)"
unpack "https://curl.se/download/curl-$curl_version.tar.xz" "$(field curl_source_sha256)"

# HAP 内没有 OpenSSL 外部模块。保留默认 TLS provider、线程和系统随机源。
cd "$work/openssl-$openssl_version"
# 归档内的维护时间和稳定安装前缀避免将本轮临时路径或当前时刻编入交付库。
export SOURCE_DATE_EPOCH=$(stat -c %Y Configure)
./Configure linux-aarch64 --prefix=/usr --libdir=lib --openssldir=/etc/ssl \
    no-shared no-module no-dso no-asm no-tests no-docs no-apps no-engine no-comp no-dtls -fPIC
make -j"$jobs" build_libs
mkdir -p "$prefix/lib" "$prefix/include"
cp libssl.a libcrypto.a "$prefix/lib/"
cp -R include/openssl "$prefix/include/"

cd "$work/nghttp2-$nghttp2_version"
./configure --host=aarch64-linux --prefix="$prefix" --enable-lib-only --enable-static --disable-shared
make -j"$jobs"
make install

# 限定目标 pkg-config 搜索范围，避免误链 Linux 宿主的可选依赖。
export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
cd "$work/curl-$curl_version"
./configure --host=aarch64-linux --prefix="$work/curl-install" \
    --enable-shared --disable-static --with-openssl="$prefix" --with-nghttp2="$prefix" \
    --enable-threaded-resolver --with-zlib --without-libpsl --without-libssh2 \
    --without-zstd --without-brotli --without-libidn2 --without-ca-bundle --without-ca-path \
    --disable-manual --disable-docs --disable-libcurl-option --disable-ldap --disable-ldaps \
    --disable-rtsp --disable-dict --disable-telnet --disable-tftp --disable-pop3 --disable-imap \
    --disable-smb --disable-smtp --disable-gopher --disable-mqtt --disable-file --disable-ftp
grep -Eq '^#define HAVE_POLL 1$' lib/curl_config.h
make -C lib -j"$jobs"
make -C lib install
make -C include install

# HAP loader 按无版本 SONAME 查库。核对实际链接的轮询路径，防止高 fd 时退回 select。
cp -L "$work/curl-install/lib/libcurl.so" /output/libcurl.so
patchelf --set-soname libcurl.so /output/libcurl.so
readelf -d /output/libcurl.so | tee /output/libcurl-dynamic.txt
grep -F '(SONAME)' /output/libcurl-dynamic.txt | grep -F '[libcurl.so]'
if grep -E '\(NEEDED\).*\[(libssl|libcrypto|libnghttp2)\.' /output/libcurl-dynamic.txt; then exit 1; fi
ohos-objdump --disassemble-symbols=Curl_poll /output/libcurl.so > /output/curl-poll.txt
grep -E '[[:space:]]b(l)?[[:space:]].*<poll@plt>' /output/curl-poll.txt
if grep -F '<select@plt>' /output/curl-poll.txt; then exit 1; fi
cp -R "$work/curl-install/include" /output/curl-headers
sha256sum /output/libcurl.so
cd /build
# 只回收上面 mktemp 创建的成功现场，失败保留以便定位。
rm -rf -- "$work"
