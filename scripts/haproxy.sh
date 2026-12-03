#!/usr/bin/env bash
# 在目标档位容器内编译 HAProxy 并打包。
# 依赖 config.yaml 经 gen_matrix.py 解析后通过环境变量注入，见 .github/workflows/_build.yml。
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
vendor_require_env

SOURCE_ROOT="${BUILD_SOURCE_DIR:-/data/src}"
mkdir -p "$SOURCE_ROOT" "$PKG_PREFIX"

configure_repos
install_packages gcc make perl tar gzip xz ca-certificates patch autoconf automake libtool
ensure_curl

# el7 系统 gcc 4.8.5 在 aarch64 上编译原子操作会 ICE（atomic_fetch_adddi）；
# 与 python / redis / valkey 一样切到 SCLo devtoolset-10，vendored 四库同用新工具链
if [ "${TARGET_OS}" = "el7" ]; then
  el7_enable_devtoolset
fi

cd "$SOURCE_ROOT"

fetch_source "$SOURCE_URL" "$PKG-$PKG_VERSION.tar.gz" "$PKG"
extract_source "$PKG-$PKG_VERSION.tar.gz" "$SOURCE_ROOT"

vendor_fetch_all "$SOURCE_ROOT"

build_openssl_static "$OPENSSL_DIR"
build_pcre2_static "$PCRE2_DIR"
build_zlib_static "$ZLIB_DIR"

cd "$SOURCE_ROOT/$SOURCE_DIR_NAME"

# QUIC 由 config.yaml 的 make_args 控制：el7 的 OpenSSL 1.1.1w 不启用。
# *_LIB 传目录，目录内只有 .a；LIBCRYPT_LDFLAGS 用全路径覆盖默认的 -lcrypt。
# shellcheck disable=SC2086  # make 参数需要按空格拆分
make -j"$(nproc_jobs)" TARGET=linux-glibc \
  USE_OPENSSL=1 \
  SSL_INC="$OPENSSL_DIR/build/include" \
  SSL_LIB="$OPENSSL_DIR/build/lib" \
  USE_STATIC_PCRE2=1 USE_PCRE2_JIT=1 \
  PCRE2_INC="$PCRE2_DIR/build/include" \
  PCRE2_LIB="$PCRE2_DIR/build/lib" \
  PCRE2_CONFIG="$PCRE2_DIR/build/bin/pcre2-config" \
  USE_ZLIB=1 \
  ZLIB_INC="$ZLIB_DIR" \
  ZLIB_LIB="$ZLIB_DIR" \
  LIBCRYPT_LDFLAGS="$LIBCRYPT_DIR/build/lib/libcrypt.a" \
  ADDLIB="-ldl -lpthread" \
  ${PKG_MAKE_ARGS:-} \
  PREFIX="$PKG_PREFIX"

make install PREFIX="$PKG_PREFIX"

HAPROXY_BIN="$PKG_PREFIX/sbin/haproxy"
[ -x "$HAPROXY_BIN" ] || die "未找到 ${HAPROXY_BIN}"

verify_static_embed "$HAPROXY_BIN" haproxy
"$HAPROXY_BIN" -v >&2

# 归档内不带 data/ 这层（条目为 <pkg>/...），解压到 /data 即落回原前缀
package_install_dir "$PKG_PREFIX" "$OUTPUT_DIR" "$(dirname "$PKG_PREFIX")"
