#!/usr/bin/env bash
# 在目标档位容器内编译 CPython 并打包。
# 全档位自带 runtime 依赖（openssl/sqlite/zlib/bzip2/xz/libffi/readline/ncurses），
# 装进 $PKG_PREFIX 并由 rpath 指回，目标机除 glibc 系列外无需预装对应库；
# SQLite 与 libffi 静态链入，libuuid 仍用系统（_uuid）。
# el7 的系统 gcc 与 OpenSSL 不满足 3.13，另切 devtoolset-10。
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
# 要到 import 才暴露；提前拦下。失败原因 configure 只写进 config.log，随报错带出。
for mod in _ssl _hashlib _sqlite3 _bz2 _lzma _ctypes readline _curses _curses_panel zlib _uuid; do
  if ! grep -qE "^${mod}([[:space:]]|\$)" Modules/Setup.stdlib; then
    hint=$(grep -nE "required by|not found|undefined reference|fatal error" config.log | tail -n 5 | tr '\n' ' ')
    die "${mod} 未启用（vendor 依赖探测失败，检查 ${PKG_PREFIX} 下的 .pc 与头文件）${hint:+；config.log：$hint}"
  fi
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

# 链接形态硬校验。NEEDED 只记 soname，分不出前缀内还是系统里的同名库，所以不按库名判死。
# 能保证运行时取前缀内那份的是三点：模块的 RUNPATH 指回前缀（RUNPATH 先于 ld.so.cache）、
# 该 soname 在前缀里有文件、前缀内的自带库自己也有 RUNPATH（RUNPATH 不向下传递，否则
# libssl 依赖的 libcrypto、libpanelw 依赖的 libncursesw 会落到系统库）。
# SQLite 与 libffi 静态链入，断言不出现；uuid 例外（仍用系统 libuuid）。
dynload=$("$PKG_PREFIX/bin/python3" -c 'import sysconfig; print(sysconfig.get_config_var("DESTSHARED"))')
vendored='(libssl|libcrypto|libz|libbz2|liblzma|libncursesw|libpanelw|libreadline)\.so'
needed_of() {
  readelf -d "$1" | sed -n 's/^.*(NEEDED).*Shared library: \[\(.*\)\]$/\1/p'
}
for spec in _ssl:libssl _hashlib:libcrypto zlib:libz _bz2:libbz2 _lzma:liblzma \
  readline:libreadline _curses:libncursesw _curses_panel:libpanelw; do
  mod=${spec%%:*} want=${spec##*:}
  so=$(ls "$dynload"/"$mod".cpython-*.so)
  linked=$(needed_of "$so" | grep -E "^${vendored}" || true)
  [ -n "$linked" ] || die "${mod} 未链接前缀内的 ${want}（NEEDED：$(needed_of "$so" | tr '\n' ' ')）"
  printf '%s\n' "$linked" | grep -q "^${want}\.so" \
    || die "${mod} 未链接 ${want}（NEEDED：$(printf '%s' "$linked" | tr '\n' ' ')）"
  readelf -d "$so" | grep -E "\((RPATH|RUNPATH)\).*${PKG_PREFIX}/lib" >/dev/null \
    || die "${mod} 缺少指向 ${PKG_PREFIX}/lib 的 rpath"
  for lib in $linked; do
    [ -e "$PKG_PREFIX/lib/$lib" ] || die "${mod} 依赖的 ${lib} 不在 ${PKG_PREFIX}/lib"
  done
done
for spec in _sqlite3:libsqlite3 _ctypes:libffi; do
  mod=${spec%%:*} lib=${spec##*:}
  so=$(ls "$dynload"/"$mod".cpython-*.so)
  needed_of "$so" | grep -q "^${lib}\.so" \
    && die "${mod} 仍动态依赖 ${lib}（应为静态链接）"
done
for lib in "$PKG_PREFIX"/lib/lib{ssl,crypto,z,bz2,lzma,ncursesw,panelw,readline}.so*; do
  [ -e "$lib" ] || die "${PKG_PREFIX}/lib 下缺少 ${lib##*/}"
done
# RUNPATH 只对直接依赖生效，自带库之间的依赖由依赖方自己带：
# libssl → libcrypto，libreadline / libpanelw → libncursesw。
for lib in "$PKG_PREFIX"/lib/lib{ssl,readline,panelw}.so.*; do
  readelf -d "$lib" | grep -E "\((RPATH|RUNPATH)\).*${PKG_PREFIX}/lib" >/dev/null \
    || die "${lib} 缺少指向 ${PKG_PREFIX}/lib 的 rpath"
done

# 归档内不带 data/ 这层（条目为 <pkg>/...），解压到 /data 即落回原前缀
package_install_dir "$PKG_PREFIX" "$OUTPUT_DIR" "$(dirname "$PKG_PREFIX")"
