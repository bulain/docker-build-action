#!/usr/bin/env bash
# 在目标档位容器内编译 Erlang/OTP 并打包。
set -euo pipefail
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$SCRIPT_DIR/common.sh"
# shellcheck source=lib/vendor.sh
. "$SCRIPT_DIR/lib/vendor.sh"

: "${PKG:?缺少 PKG}"
: "${PKG_VERSION:?缺少 PKG_VERSION}"
: "${SOURCE_URL:?缺少 SOURCE_URL}"
: "${SOURCE_DIR_NAME:?缺少 SOURCE_DIR_NAME}"
: "${PKG_PREFIX:?缺少 PKG_PREFIX}"
: "${OUTPUT_DIR:?缺少 OUTPUT_DIR}"
: "${VENDOR_OPENSSL:?缺少 VENDOR_OPENSSL}"
: "${VENDOR_OPENSSL_URL:?缺少 VENDOR_OPENSSL_URL}"
: "${VENDOR_NCURSES:?缺少 VENDOR_NCURSES}"
: "${VENDOR_NCURSES_URL:?缺少 VENDOR_NCURSES_URL}"

SOURCE_ROOT="${BUILD_SOURCE_DIR:-/data/src}"
mkdir -p "$SOURCE_ROOT" "$PKG_PREFIX"

log "构建 ${PKG} ${PKG_VERSION} @ ${TARGET_OS}/${PKG_ARCH:-unknown}，前缀 ${PKG_PREFIX}"

configure_repos
install_packages gcc gcc-c++ make perl tar gzip xz ca-certificates
ensure_curl

# el8+ 的 JIT（asmjit）依赖 C++17，erts 用 g++ 链接；静态链接 libstdc++/libgcc_s
# 消除目标机 C++ 运行时依赖。el7 的 gcc 4.8 无 C++17，JIT 自动关闭（用 cc 链接），
# 本就没有 libstdc++ 依赖，也不装 libstdc++-static。
if [ "${TARGET_OS}" != "el7" ]; then
  install_packages libstdc++-static
fi

# 全档位静态植入 vendor OpenSSL：crypto NIF 不再动态依赖目标机的 libcrypto.so，
# 消除「按 glibc 选包却撞上目标机 OpenSSL 符号版本」的问题（如 el10 构建的
# glibc2.39 包要求 OPENSSL_3.4.0，Ubuntu 24.04 只有 OpenSSL 3.0.13 导致 NIF 加载失败）。
# 必须 -fPIC：libcrypto.a 会被链接进共享库 crypto.so（NIF）。
OPENSSL_SRC="$SOURCE_ROOT/openssl-$VENDOR_OPENSSL"
OPENSSL_BUILD="$OPENSSL_SRC/build"
cd "$SOURCE_ROOT"
fetch_source "$VENDOR_OPENSSL_URL" "openssl-$VENDOR_OPENSSL.tar.gz" openssl
extract_source "openssl-$VENDOR_OPENSSL.tar.gz" "$SOURCE_ROOT"
log "自编译静态 OpenSSL ${VENDOR_OPENSSL}（-fPIC，安装到 ${OPENSSL_BUILD}）"
build_openssl_static_pic "$OPENSSL_SRC" "$OPENSSL_BUILD"

# 静态植入 ncurses（libtinfo.a）：保留 OTP 的 termcap 支持，同时去掉 beam.smp
# 对目标机 libtinfo.so.5/.so.6 的 soname 依赖。
NCURSES_SRC="$SOURCE_ROOT/ncurses-$VENDOR_NCURSES"
NCURSES_BUILD="$NCURSES_SRC/build"
cd "$SOURCE_ROOT"
fetch_source "$VENDOR_NCURSES_URL" "ncurses-$VENDOR_NCURSES.tar.gz" ncurses
extract_source "ncurses-$VENDOR_NCURSES.tar.gz" "$SOURCE_ROOT"
log "自编译静态 ncurses ${VENDOR_NCURSES}（-fPIC，安装到 ${NCURSES_BUILD}）"
build_ncurses_static "$NCURSES_SRC" "$NCURSES_BUILD"

cd "$SOURCE_ROOT"
fetch_source "$SOURCE_URL" "$SOURCE_DIR_NAME.tar.gz" "$PKG"
extract_source "$SOURCE_DIR_NAME.tar.gz" "$SOURCE_ROOT"

cd "$SOURCE_ROOT/$SOURCE_DIR_NAME"

# termcap 用内置静态 libtinfo：CPPFLAGS/LDFLAGS 同时用于头文件探测与最终链接
# （erts configure 会把 CPPFLAGS 并入 CFLAGS；LDFLAGS 进入 DED_LDFLAGS 与链接命令）。
# --enable-builtin-zlib 使用 OTP 自带 zlib 源码，避免个别档位链接系统 libz。
# --with-termcap 显式保留 termcap（缺库时 configure 直接报错，不会静默降级）。
otp_ldflags="-L$NCURSES_BUILD/lib"
if [ "${TARGET_OS}" != "el7" ]; then
  otp_ldflags="$otp_ldflags -static-libstdc++ -static-libgcc"
fi
# ncurses 默认把头文件装到 <prefix>/include/ncurses（curses.h 内部又按
# <ncurses/ncurses_dll.h> 引用），所以两个 include 目录都要给。
CPPFLAGS="-I$NCURSES_BUILD/include -I$NCURSES_BUILD/include/ncurses" \
LDFLAGS="$otp_ldflags" \
./configure --prefix="$PKG_PREFIX" \
  --with-ssl="$OPENSSL_BUILD" \
  --disable-dynamic-ssl-lib \
  --disable-otp-test-engine \
  --enable-builtin-zlib \
  --with-termcap
make -j"$(nproc_jobs)"
make install

# 冒烟：ssl/crypto 应用存在，且 crypto NIF 能真正加载（并校验已静态植入 OpenSSL）
erlang_lib="$PKG_PREFIX/lib/erlang/lib"
log "已安装应用: $(ls "$erlang_lib" 2>/dev/null | tr '\n' ' ')"
for app in ssl crypto ssh; do
  if [ -f "$SOURCE_ROOT/$SOURCE_DIR_NAME/lib/$app/SKIP" ]; then
    log "lib/$app 被跳过，原因: $(cat "$SOURCE_ROOT/$SOURCE_DIR_NAME/lib/$app/SKIP")"
  fi
done
if [ -f "$SOURCE_ROOT/$SOURCE_DIR_NAME/lib/crypto/config.log" ]; then
  log "crypto configure 摘要:"
  grep -iE 'openssl|SSL|checking' "$SOURCE_ROOT/$SOURCE_DIR_NAME/lib/crypto/config.log" | tail -30 >&2 || true
fi

test -d "$erlang_lib"/ssl-* || die "ssl 应用未安装（见上面的 SKIP/config 摘要）"
test -d "$erlang_lib"/crypto-* || die "crypto 应用未安装（见上面的 SKIP/config 摘要）"
crypto_so=$(find "$erlang_lib"/crypto-*/priv/lib -maxdepth 1 -name 'crypto.so' -print -quit)
[ -n "$crypto_so" ] || die "未找到 crypto NIF（crypto.so）"
verify_static_embed "$crypto_so" crypto
beam_smp=$(find "$PKG_PREFIX/lib/erlang" -path '*/erts-*/bin/beam.smp' -print -quit)
[ -n "$beam_smp" ] || die "未找到 beam.smp"
verify_static_embed "$beam_smp" beam.smp 'tinfo|ncursesw?|stdc\+\+|gcc_s'
"$PKG_PREFIX/bin/erl" -noshell -eval \
  '{ok, _} = application:ensure_all_started(crypto), io:format("OTP ~s~n", [erlang:system_info(otp_release)]), halt().' \
  >&2

# 归档内不带 data/ 这层（条目为 <pkg>/...），解压到 /data 即落回原前缀
package_install_dir "$PKG_PREFIX" "$OUTPUT_DIR" "$(dirname "$PKG_PREFIX")"
