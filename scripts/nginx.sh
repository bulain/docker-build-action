#!/usr/bin/env bash
# 在目标档位容器内编译 nginx 并打包。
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

cd "$SOURCE_ROOT"

fetch_source "$SOURCE_URL" "$PKG-$PKG_VERSION.tar.gz" "$PKG"
extract_source "$PKG-$PKG_VERSION.tar.gz" "$SOURCE_ROOT"

vendor_fetch_all "$SOURCE_ROOT"

cd "$SOURCE_ROOT/$SOURCE_DIR_NAME"

# shellcheck disable=SC2086  # configure 参数需要按空格拆分
./configure --prefix="$PKG_PREFIX" \
  --with-openssl="$OPENSSL_DIR" \
  --with-openssl-opt="no-shared no-tests" \
  --with-pcre="$PCRE2_DIR" \
  --with-pcre-jit --with-pcre-opt=-fPIC \
  --with-zlib="$ZLIB_DIR" \
  --with-cc-opt="-I$LIBCRYPT_DIR/build/include" \
  --with-ld-opt="-Wl,--as-needed $LIBCRYPT_DIR/build/lib/libcrypt.a" \
  ${PKG_CONFIGURE_ARGS:-}

prebuild_zlib_ng "$ZLIB_DIR"

make -j"$(nproc_jobs)"
make install

verify_static_embed "$PKG_PREFIX/sbin/nginx" nginx
# sed 读完全部输入，避免 head 提前退出在 pipefail 下触发 SIGPIPE；-V 失败即中止
"$PKG_PREFIX/sbin/nginx" -V 2>&1 | sed -n '1,3p' >&2

# 归档内不带 data/ 这层（条目为 nginx/...），解压到 /data 即落回 /data/nginx
package_install_dir "$PKG_PREFIX" "$OUTPUT_DIR" "$(dirname "$PKG_PREFIX")"
