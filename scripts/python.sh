#!/usr/bin/env bash
# 在目标档位容器内编译 CPython 并打包。
# 全档位自带 runtime 依赖（openssl/sqlite/zlib/bzip2/xz/libffi/readline/ncurses），
# 装进 $PKG_PREFIX 并由 rpath 指回，目标机除 glibc 系列外无需预装对应库；
# libuuid 仍用系统（_uuid）。el7 的系统 gcc 与 OpenSSL 不满足 3.13，另切 devtoolset-10。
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
vendor_require_python_env

SOURCE_ROOT="${BUILD_SOURCE_DIR:-/data/src}"
mkdir -p "$SOURCE_ROOT" "$PKG_PREFIX"

log "构建 ${PKG} ${PKG_VERSION} @ ${TARGET_OS}/${PKG_ARCH:-unknown}（自带依赖），前缀 ${PKG_PREFIX}"

configure_repos
if [ "${TARGET_OS}" = "el7" ]; then
  # 系统 gcc 4.8.5 的 C11 不完整，vendored 依赖与 CPython 同用 gcc 10 编译
  el7_enable_devtoolset
fi
# READLINE 8 与 NCURSES 6 从源码编译，gcc/make 必需；autoconf 无需（都用发布包自带 configure）。
# ncurses 6.6 的 configure 是 perl 脚本（且构建期还要 perl），必须装 perl。
install_packages gcc make tar gzip xz ca-certificates libuuid-devel perl
ensure_curl

cd "$SOURCE_ROOT"
vendor_fetch_python_all "$SOURCE_ROOT"

# 依赖按被依赖顺序编译；ncurses 在 readline 之前
build_openssl_shared_python "$PYPLUS_OPENSSL_DIR" "$PKG_PREFIX"
build_zlib_python "$PYPLUS_ZLIB_DIR" "$PKG_PREFIX"
build_sqlite_python "$PYPLUS_SQLITE_DIR" "$PKG_PREFIX"
build_bzip2_python "$PYPLUS_BZIP2_DIR" "$PKG_PREFIX"
build_xz_python "$PYPLUS_XZ_DIR" "$PKG_PREFIX"
build_libffi_python "$PYPLUS_LIBFFI_DIR" "$PKG_PREFIX"
build_ncurses_python "$PYPLUS_NCURSES_DIR" "$PKG_PREFIX"
build_readline_python "$PYPLUS_READLINE_DIR" "$PKG_PREFIX"

fetch_source "$SOURCE_URL" "$SOURCE_DIR_NAME.tar.xz" "$PKG"
extract_source "$SOURCE_DIR_NAME.tar.xz" "$SOURCE_ROOT"
cd "$SOURCE_ROOT/$SOURCE_DIR_NAME"

# 依赖统一在前缀内：pkg-config 命中各库 .pc，rpath 让扩展模块运行时回到前缀。
# LIBSQLITE3_* 预置：sqlite 只有静态库，AC_CHECK_LIB 探测会把 .a 整个链入，
# 需要显式带上 libm/libdl/libpthread（详见 el7 旧脚本的诊断）。
export CPPFLAGS="-I$PKG_PREFIX/include"
export LDFLAGS="-L$PKG_PREFIX/lib -Wl,-rpath,$PKG_PREFIX/lib"
export PKG_CONFIG_PATH="$PKG_PREFIX/lib/pkgconfig"
export LIBSQLITE3_CFLAGS="-I$PKG_PREFIX/include"
export LIBSQLITE3_LIBS="-L$PKG_PREFIX/lib -lsqlite3 -lm -ldl -lpthread"
# shellcheck disable=SC2086  # configure 参数需要按空格拆分
./configure --prefix="$PKG_PREFIX" \
  --with-openssl="$PKG_PREFIX" \
  --with-openssl-rpath=auto \
  --with-readline=readline \
  ${PKG_CONFIGURE_ARGS:-}

# 依赖探测失败时 configure 只把模块标 missing（Setup.stdlib 里该行被 # 注释），
# 要到 import 才暴露；提前拦下
for mod in _ssl _hashlib _sqlite3 _bz2 _lzma _ctypes _readline _curses _curses_panel _zlib _uuid; do
  grep -qE "^${mod}([[:space:]]|\$)" Modules/Setup.stdlib \
    || die "${mod} 未启用（vendor 依赖探测失败，检查 ${PKG_PREFIX} 下的 .pc 与头文件）"
done

make -j"$(nproc_jobs)"
make install

# 冒烟在干净目录里跑安装后的解释器，避免从源码树导入同名模块
cd /
"$PKG_PREFIX/bin/python3" -VV >&2
"$PKG_PREFIX/bin/python3" - <<'PY'
import bz2, ctypes, curses, hashlib, lzma, readline, ssl, sqlite3, uuid, zlib

assert ssl.OPENSSL_VERSION_INFO >= (1, 1, 1), ssl.OPENSSL_VERSION
assert sqlite3.sqlite_version_info >= (3, 15, 2), sqlite3.sqlite_version
print("ssl:", ssl.OPENSSL_VERSION)
print("sqlite:", sqlite3.sqlite_version)
print("openssl hashes:", " ".join(sorted(hashlib.algorithms_available)[:8]))
PY
"$PKG_PREFIX/bin/python3" -m pip --version >&2

# 链接形态硬校验：RUNPATH 指回前缀（运行时必取前缀内同名库），且自带库不会
# 退化到系统同名库。系统库在前缀内已建同名 .so 时不存在（如 el8+ 的 libbz2.so.1.0
# 不在系统里），NEEDED 里的 [libbz2.so.1.0] 即前缀内那份；系统库也在时（如 libssl.so.3
# 随 OS 预装），若 ldconfig 缓存里仍能定位到系统同名库，说明该模块实际链到了系统库。
# sqlite 例外（静态进 _sqlite3），uuid 例外（仍用系统 libuuid）。
dynload=$("$PKG_PREFIX/bin/python3" -c 'import sysconfig; print(sysconfig.get_config_var("DESTSHARED"))')
for spec in _ssl:libssl.so.3 _ssl:libcrypto.so.3 _hashlib:libcrypto.so.3 \
  _bz2:libbz2.so.1.0 _lzma:liblzma.so.5 _ctypes:libffi.so.8 _readline:libreadline.so.8 \
  _curses:libncursesw.so.6 _curses_panel:libpanelw.so.6 _zlib:libz.so.1; do
  mod=${spec%%:*} lib=${spec##*:}
  so=$(ls "$dynload"/"$mod".cpython-*.so)
  readelf -d "$so" | grep -E "\((RPATH|RUNPATH)\).*${PKG_PREFIX}/lib" >/dev/null \
    || die "${mod} 缺少指向 ${PKG_PREFIX}/lib 的 rpath"
  # 链接器优先 -L$PKG_PREFIX/lib + RUNPATH；系统库若在前缀内缺位才会命中缓存
  if ldconfig -p 2>/dev/null | grep -qE "[[:space:]]${lib}[[:space:]]"; then
    readelf -d "$so" | grep -E "\(NEEDED\).*${lib}([.[:space:]]|$)" >/dev/null \
      && die "${mod} 动态依赖系统 ${lib}（前缀内 ${PKG_PREFIX}/lib 应有同名库）"
  fi
done
so=$(ls "$dynload"/_sqlite3.cpython-*.so)
readelf -d "$so" | grep -E "\(NEEDED\).*libsqlite3[.[:space:]]" >/dev/null \
  && die "_sqlite3 仍动态依赖 libsqlite3（应为静态链接）"

# 归档内不带 data/ 这层（条目为 <pkg>/...），解压到 /data 即落回原前缀
package_install_dir "$PKG_PREFIX" "$OUTPUT_DIR" "$(dirname "$PKG_PREFIX")"
