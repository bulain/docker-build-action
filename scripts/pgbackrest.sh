#!/usr/bin/env bash
# 在目标档位容器内编译 pgBackRest 并打包。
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
: "${VENDOR_OPENSSL:?缺少 VENDOR_OPENSSL}"
: "${VENDOR_OPENSSL_URL:?缺少 VENDOR_OPENSSL_URL}"

SOURCE_ROOT="${BUILD_SOURCE_DIR:-/data/src}"
mkdir -p "$SOURCE_ROOT" "$PKG_PREFIX"

configure_repos
install_packages gcc gcc-c++ make tar gzip xz ca-certificates perl python3
if [ "${TARGET_OS}" = "el7" ]; then
  install_packages pkgconfig
  # pgBackRest 需要 C11；系统 gcc 4.8.5 不满足，切 SCLo devtoolset-10（含 g++ 供 ninja 自举）
  el7_enable_devtoolset
  install_packages devtoolset-10-gcc-c++
else
  install_packages pkgconf-pkg-config
fi

# 必需编译依赖：libpq / libxml2 / liblz4 / zlib / bzip2。
# libzstd / libssh2 / libsystemd 为可选，devel 包缺失时 Meson 的 auto 探测会自动关闭。
if [ "${TARGET_OS}" = "el7" ]; then
  install_packages zlib-devel bzip2-devel libxml2-devel lz4-devel postgresql-devel
else
  install_packages zlib-devel bzip2-devel libxml2-devel lz4-devel libpq-devel
fi
for opt_pkg in libzstd-devel libssh2-devel systemd-devel; do
  if ! install_packages "$opt_pkg" >/dev/null 2>&1; then
    log "可选依赖 ${opt_pkg} 不可安装，对应功能将自动关闭"
  fi
done
ensure_curl

cd "$SOURCE_ROOT"

# 构建工具自给：Meson 按 python3 版本选择（el7/el8 的 python3 为 3.6，只能用 0.55.3，
# 也是 pgBackRest 要求的最低版本；el9/el10 用 1.5.2），Ninja 从源码 bootstrap。
if python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 7) else 1)'; then
  MESON_VERSION=1.5.2
else
  MESON_VERSION=0.55.3
fi
NINJA_VERSION=1.11.1

fetch_source \
  "https://github.com/mesonbuild/meson/releases/download/${MESON_VERSION}/meson-${MESON_VERSION}.tar.gz" \
  "meson-${MESON_VERSION}.tar.gz" meson
extract_source "meson-${MESON_VERSION}.tar.gz" "$SOURCE_ROOT"
MESON=(python3 "$SOURCE_ROOT/meson-${MESON_VERSION}/meson.py")
"${MESON[@]}" --version >&2

fetch_source \
  "https://github.com/ninja-build/ninja/archive/refs/tags/v${NINJA_VERSION}.tar.gz" \
  "ninja-${NINJA_VERSION}.tar.gz" ninja
extract_source "ninja-${NINJA_VERSION}.tar.gz" "$SOURCE_ROOT"
(
  cd "$SOURCE_ROOT/ninja-${NINJA_VERSION}"
  python3 configure.py --bootstrap
  install -m 0755 ninja /usr/local/bin/ninja
)
ninja --version >&2

# 全档位 vendored OpenSSL 共享库装进前缀（rpath 指回）：
# el7 系统 OpenSSL 1.0.2 不满足 pgBackRest 的 >=1.1.1 依赖。
fetch_source "$VENDOR_OPENSSL_URL" "openssl-${VENDOR_OPENSSL}.tar.gz" openssl
extract_source "openssl-${VENDOR_OPENSSL}.tar.gz" "$SOURCE_ROOT"
build_openssl_shared_python "$SOURCE_ROOT/openssl-${VENDOR_OPENSSL}" "$PKG_PREFIX"

fetch_source "$SOURCE_URL" "$PKG-$PKG_VERSION.tar.gz" "$PKG"
extract_source "$PKG-$PKG_VERSION.tar.gz" "$SOURCE_ROOT"

BUILD_DIR="$SOURCE_ROOT/build-$PKG"
export CPPFLAGS="-I$PKG_PREFIX/include"
export LDFLAGS="-L$PKG_PREFIX/lib -Wl,-rpath,$PKG_PREFIX/lib"
export PKG_CONFIG_PATH="$PKG_PREFIX/lib/pkgconfig"

# el7 的 postgresql-devel（9.2）不提供 libpq.pc，Meson 的 dependency('libpq')
# 只认 pkg-config；缺文件时按 pg_config/默认系统目录补一个仅本次构建可见的 .pc。
if ! pkg-config --exists libpq; then
  mkdir -p "$SOURCE_ROOT/pkgconfig"
  libpq_libdir=$(pg_config --libdir 2>/dev/null || echo /usr/lib64)
  libpq_includedir=$(pg_config --includedir 2>/dev/null || echo /usr/include)
  cat > "$SOURCE_ROOT/pkgconfig/libpq.pc" <<EOF
prefix=/usr
exec_prefix=\${prefix}
libdir=${libpq_libdir}
includedir=${libpq_includedir}
Name: libpq
Description: PostgreSQL libpq library
Version: 9.2
Libs: -L\${libdir} -lpq
Cflags: -I\${includedir}
EOF
  export PKG_CONFIG_PATH="$PKG_CONFIG_PATH:$SOURCE_ROOT/pkgconfig"
fi

"${MESON[@]}" setup "$BUILD_DIR" "$SOURCE_ROOT/$SOURCE_DIR_NAME" \
  --prefix="$PKG_PREFIX" \
  --buildtype=release \
  -Dconfigdir=/etc/pgbackrest
ninja -C "$BUILD_DIR" -j"$(nproc_jobs)"
ninja -C "$BUILD_DIR" install

PGBACKREST_BIN="$PKG_PREFIX/bin/pgbackrest"
[ -x "$PGBACKREST_BIN" ] || die "未找到 ${PGBACKREST_BIN}"

# 确认无缺失动态依赖，且 OpenSSL 确实从前缀 lib 加载
ldd "$PGBACKREST_BIN" >&2
if ldd "$PGBACKREST_BIN" | grep -q 'not found'; then
  die "pgbackrest 存在缺失的动态依赖"
fi
openssl_libs=$(ldd "$PGBACKREST_BIN" | awk '/libssl\.so|libcrypto\.so/ {print $3}')
[ -n "$openssl_libs" ] || die "未找到 OpenSSL 动态依赖（预期使用 vendored 共享库）"
while IFS= read -r lib; do
  case "$lib" in
    "$PKG_PREFIX"/lib/*) ;;
    *) die "OpenSSL 未从 ${PKG_PREFIX}/lib 加载: ${lib}" ;;
  esac
done <<< "$openssl_libs"

"$PGBACKREST_BIN" version >&2

# 归档内不带 data/ 这层（条目为 <pkg>/...），解压到 /data 即落回原前缀
package_install_dir "$PKG_PREFIX" "$OUTPUT_DIR" "$(dirname "$PKG_PREFIX")"
