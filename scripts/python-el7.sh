#!/usr/bin/env bash
# el7 专用的 CPython 构建脚本；scripts/python.sh 在 TARGET_OS=el7 时 exec 进入。
# el7 的系统组件不满足 Python 3.13 的构建要求，本脚本自备工具链与依赖：
#   gcc 4.8.5（C11 不完整） -> SCLo devtoolset-10（gcc 10.2；aarch64 的 SCLo 没有 11，
#                             两架构统一用 10）
#   OpenSSL 1.0.2           -> 自编译共享 OpenSSL（装进前缀，rpath 指回 /data/python/ssl/lib）
#   SQLite 3.7              -> 自编译静态 SQLite（链接进 _sqlite3，目标机无需 sqlite 库）
# 其余依赖（zlib/bzip2/xz/libffi/libuuid/readline/ncurses）el7 版本已满足，沿用系统动态库。
set -euo pipefail
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$SCRIPT_DIR/common.sh"

: "${PKG:?缺少 PKG}"
: "${PKG_VERSION:?缺少 PKG_VERSION}"
: "${SOURCE_URL:?缺少 SOURCE_URL}"
: "${SOURCE_DIR_NAME:?缺少 SOURCE_DIR_NAME}"
: "${PKG_PREFIX:?缺少 PKG_PREFIX}"
: "${OUTPUT_DIR:?缺少 OUTPUT_DIR}"
: "${VENDOR_OPENSSL:?缺少 VENDOR_OPENSSL}"
: "${VENDOR_OPENSSL_URL:?缺少 VENDOR_OPENSSL_URL}"
: "${VENDOR_SQLITE:?缺少 VENDOR_SQLITE}"
: "${VENDOR_SQLITE_URL:?缺少 VENDOR_SQLITE_URL}"

SOURCE_ROOT="${BUILD_SOURCE_DIR:-/data/src}"
SSL_PREFIX="$PKG_PREFIX/ssl"
SQLITE_PREFIX="$PKG_PREFIX/sqlite"
mkdir -p "$SOURCE_ROOT" "$PKG_PREFIX"

log "构建 ${PKG} ${PKG_VERSION} @ el7/${PKG_ARCH:-unknown}（devtoolset-10 + 自带 OpenSSL/SQLite），前缀 ${PKG_PREFIX}"

configure_repos
# 系统 gcc 的 C11 不完整，切到 SCLo devtoolset-10
el7_enable_devtoolset

install_packages make perl tar gzip xz ca-certificates \
  zlib-devel bzip2-devel xz-devel libffi-devel libuuid-devel \
  readline-devel ncurses-devel
ensure_curl

cd "$SOURCE_ROOT"

# 1) 共享 OpenSSL：_ssl/_hashlib 经 rpath 加载（与 erlang 的 el7 做法一致）
log "自编译 OpenSSL ${VENDOR_OPENSSL}（共享库，安装到 ${SSL_PREFIX}）"
fetch_source "$VENDOR_OPENSSL_URL" "openssl-$VENDOR_OPENSSL.tar.gz" openssl
extract_source "openssl-$VENDOR_OPENSSL.tar.gz" "$SOURCE_ROOT"
(
  cd "$SOURCE_ROOT/openssl-$VENDOR_OPENSSL"
  ./config --prefix="$SSL_PREFIX" --libdir=lib shared no-tests
  make -j"$(nproc_jobs)"
  make install_sw
)

# 2) 静态 SQLite：--disable-shared 后 -lsqlite3 只会解析到自编译的 libsqlite3.a
log "自编译 SQLite ${VENDOR_SQLITE}（静态库，安装到 ${SQLITE_PREFIX}）"
fetch_source "$VENDOR_SQLITE_URL" "sqlite-autoconf-$VENDOR_SQLITE.tar.gz" sqlite
extract_source "sqlite-autoconf-$VENDOR_SQLITE.tar.gz" "$SOURCE_ROOT"
(
  cd "$SOURCE_ROOT/sqlite-autoconf-$VENDOR_SQLITE"
  CFLAGS="-fPIC -O2" ./configure --prefix="$SQLITE_PREFIX" --disable-shared --enable-static
  make -j"$(nproc_jobs)"
  make install
)

# 3) CPython：SQLite 走 CPPFLAGS/LDFLAGS，OpenSSL 走 --with-openssl + rpath
fetch_source "$SOURCE_URL" "$SOURCE_DIR_NAME.tar.xz" "$PKG"
extract_source "$SOURCE_DIR_NAME.tar.xz" "$SOURCE_ROOT"
cd "$SOURCE_ROOT/$SOURCE_DIR_NAME"

# SQLite 只有静态库，CPython 探测 sqlite 时用 AC_CHECK_LIB 逐个链接 sqlite3_*
# 函数：测试链接会把 libsqlite3.a 整个拉进来，而 configure 的全局 LIBS 里没有
# libm/libdl/libpthread（-lm 走的是单独的 LIBM 变量），探测失败后 _sqlite3 会
# 被静默跳过。预置 LIBSQLITE3_* 让探测和模块链接都带上依赖，也绕开了
# pkg-config（el7 镜像不带 pkgconfig；预置变量时 PKG_CHECK_MODULES 直接采用）。
export LIBSQLITE3_CFLAGS="-I$SQLITE_PREFIX/include"
export LIBSQLITE3_LIBS="-L$SQLITE_PREFIX/lib -lsqlite3 -lm -ldl -lpthread"
export CPPFLAGS="-I$SQLITE_PREFIX/include"
export LDFLAGS="-L$SQLITE_PREFIX/lib"
# shellcheck disable=SC2086  # configure 参数需要按空格拆分
./configure --prefix="$PKG_PREFIX" \
  --with-openssl="$SSL_PREFIX" \
  --with-openssl-rpath=auto \
  ${PKG_CONFIGURE_ARGS:-}
# 探测失败时 configure 只把模块标记为 missing（Setup.stdlib 里该行被 # 注释），
# 要到 import 才暴露；提前拦下
grep -q '^_sqlite3 ' Modules/Setup.stdlib \
  || die "configure 未启用 _sqlite3 模块（静态 SQLite 探测失败，检查 LIBSQLITE3_LIBS）"
make -j"$(nproc_jobs)"
make install

# 冒烟在干净目录里跑安装后的解释器，避免从源码树导入同名模块
cd /
"$PKG_PREFIX/bin/python3" -VV >&2
"$PKG_PREFIX/bin/python3" - <<'PY'
import bz2, ctypes, hashlib, lzma, readline, ssl, sqlite3, uuid, zlib

assert ssl.OPENSSL_VERSION_INFO >= (1, 1, 1), ssl.OPENSSL_VERSION
assert sqlite3.sqlite_version_info >= (3, 15, 2), sqlite3.sqlite_version
print("ssl:", ssl.OPENSSL_VERSION)
print("sqlite:", sqlite3.sqlite_version)
print("openssl hashes:", " ".join(sorted(hashlib.algorithms_available)[:8]))
PY
"$PKG_PREFIX/bin/python3" -m pip --version >&2

# 链接形态硬校验：sqlite 必须静态进 _sqlite3，_ssl 必须带指向前缀内 ssl/lib 的 rpath
dynload=$("$PKG_PREFIX/bin/python3" -c 'import sysconfig; print(sysconfig.get_config_var("DESTSHARED"))')
if readelf -d "$dynload"/_sqlite3*.so | grep -E '\(NEEDED\).*libsqlite3' >/dev/null; then
  die "_sqlite3 仍动态依赖 libsqlite3（应为静态链接）"
fi
readelf -d "$dynload"/_ssl*.so | grep -E '\((RPATH|RUNPATH)\).*ssl/lib' >/dev/null \
  || die "_ssl 缺少指向 ${SSL_PREFIX}/lib 的 rpath"

# 归档内不带 data/ 这层（条目为 <pkg>/...），解压到 /data 即落回原前缀
package_install_dir "$PKG_PREFIX" "$OUTPUT_DIR" "$(dirname "$PKG_PREFIX")"
