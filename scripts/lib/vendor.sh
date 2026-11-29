#!/usr/bin/env bash
# nginx / OpenResty / HAProxy 共用的 vendor 依赖下载与静态编译。
# 由三个构建脚本在 source common.sh 之后 source；依赖 common.sh 的
# fetch_source/extract_source/nproc_jobs 与 VENDOR_* 环境变量。
# shellcheck disable=SC2164  # 调用方都启用 set -e，cd 失败会直接退出
# shellcheck disable=SC2034  # OPENSSL_DIR/PCRE2_DIR/ZLIB_DIR 供调用脚本使用

# vendor_require_env：确认 vendor 依赖的版本与 URL 都已注入，缺失即失败。
vendor_require_env() {
  : "${VENDOR_OPENSSL:?缺少 VENDOR_OPENSSL}"
  : "${VENDOR_OPENSSL_URL:?缺少 VENDOR_OPENSSL_URL}"
  : "${VENDOR_PCRE2:?缺少 VENDOR_PCRE2}"
  : "${VENDOR_PCRE2_URL:?缺少 VENDOR_PCRE2_URL}"
  : "${VENDOR_ZLIB_PACKAGE:?缺少 VENDOR_ZLIB_PACKAGE}"
  : "${VENDOR_ZLIB_VERSION:?缺少 VENDOR_ZLIB_VERSION}"
  : "${VENDOR_ZLIB_URL:?缺少 VENDOR_ZLIB_URL}"
  : "${VENDOR_ZLIB_DIR:?缺少 VENDOR_ZLIB_DIR}"
  : "${VENDOR_LIBCRYPT:?缺少 VENDOR_LIBCRYPT}"
  : "${VENDOR_LIBCRYPT_URL:?缺少 VENDOR_LIBCRYPT_URL}"
}

# build_libxcrypt <解压后的源码目录>
# 静态构建 libcrypt.a，供 nginx/haproxy 静态链接；el7 的 automake 1.13 需放宽 Makefile.am 要求。
build_libxcrypt() {
  local src="$1"
  cd "$src"
  if [ ! -f configure ]; then
    if [ "${TARGET_OS}" = "el7" ]; then
      sed -i 's/^\([[:space:]]*\)1\.14/\11.13/' Makefile.am || true
    fi
    autoreconf -fiv
  fi
  ./configure --prefix="$src/build" --enable-static --disable-shared --with-pic
  make -j"$(nproc_jobs)"
  make install
}

# vendor_fetch_all <源码根目录>
# 下载并解压四个 vendor 依赖，导出 OPENSSL_DIR / PCRE2_DIR / ZLIB_DIR /
# LIBCRYPT_DIR，并预编译 libcrypt.a。
vendor_fetch_all() {
  local root="$1" libxcrypt_archive
  cd "$root"

  fetch_source "$VENDOR_OPENSSL_URL" "openssl-$VENDOR_OPENSSL.tar.gz" openssl
  extract_source "openssl-$VENDOR_OPENSSL.tar.gz" "$root"

  fetch_source "$VENDOR_PCRE2_URL" "pcre2-$VENDOR_PCRE2.tar.gz" pcre2
  extract_source "pcre2-$VENDOR_PCRE2.tar.gz" "$root"

  fetch_source "$VENDOR_ZLIB_URL" "$VENDOR_ZLIB_DIR.tar.gz" "$VENDOR_ZLIB_PACKAGE"
  extract_source "$VENDOR_ZLIB_DIR.tar.gz" "$root"

  libxcrypt_archive=$(basename "$VENDOR_LIBCRYPT_URL")
  fetch_source "$VENDOR_LIBCRYPT_URL" "$libxcrypt_archive" libxcrypt
  extract_source "$libxcrypt_archive" "$root"

  OPENSSL_DIR="$root/openssl-$VENDOR_OPENSSL"
  PCRE2_DIR="$root/pcre2-$VENDOR_PCRE2"
  ZLIB_DIR="$root/$VENDOR_ZLIB_DIR"
  LIBCRYPT_DIR="$root/libxcrypt-$VENDOR_LIBCRYPT"

  build_libxcrypt "$LIBCRYPT_DIR"
}

# build_openssl_static <openssl 源码目录>
# 只产出静态库到 <dir>/build，-lssl/-lcrypto 只能取到 .a；
# el7 额外 no-async（与 ansible-build 保持一致）。
build_openssl_static() {
  local dir="$1" opts
  cd "$dir"
  opts=(--prefix="$dir/build" --libdir=lib no-shared no-tests)
  if [ "${TARGET_OS}" = "el7" ]; then
    opts+=(no-async)
  fi
  ./config "${opts[@]}"
  make -j"$(nproc_jobs)"
  make install_sw
}

# build_pcre2_static <pcre2 源码目录>
# 静态 PCRE2 + JIT；HAProxy 的 USE_STATIC_PCRE2 用 pcre2-config 取 -Wl,-Bstatic 链接方式。
build_pcre2_static() {
  local dir="$1"
  cd "$dir"
  CFLAGS="-fPIC -O2" ./configure --prefix="$dir/build" \
    --disable-shared --enable-static --enable-jit
  make -j"$(nproc_jobs)"
  make install
}

# build_zlib_static <zlib 源码目录>
# 经典 zlib 与 zlib-ng 兼容层都能在源码目录就地产出 libz.a / zlib.h。
build_zlib_static() {
  local dir="$1"
  cd "$dir"
  if [ "${VENDOR_ZLIB_PACKAGE}" = "zlib-ng" ]; then
    CFLAGS="-fPIC" ./configure --zlib-compat
  else
    CFLAGS="-fPIC" ./configure --static
  fi
  make -j"$(nproc_jobs)" libz.a
}

# prebuild_zlib_ng <zlib 源码目录>
# nginx/OpenResty 的 make 会自行编译 --with-zlib 指定的目录；zlib-ng 必须先用
# --zlib-compat 预编译出 libz.a。调用点须在 configure 之后、make 之前，保证
# libz.a 比 objs/Makefile 新，不触发 distclean 重建。经典 zlib 无需预编译。
prebuild_zlib_ng() {
  [ "${VENDOR_ZLIB_PACKAGE}" = "zlib-ng" ] || return 0
  local dir="$1"
  cd "$dir"
  CFLAGS="-fPIC" ./configure --zlib-compat
  make -j"$(nproc_jobs)" libz.a
}
