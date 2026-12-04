#!/usr/bin/env bash
# 在目标档位容器内编译 CPython 并打包。
# 全档位自带 runtime 依赖（openssl/sqlite/zlib/bzip2/xz/libffi/readline/ncurses），
# 装进 $PKG_PREFIX 并由 rpath 指回，目标机除 glibc 系列外无需预装对应库；
# SQLite 与 libffi 静态链入，libuuid 仍用系统（_uuid）。
# el7 档位另带共享 libxcrypt：系统 libcrypt（glibc 2.17 自带）不支持 bcrypt，
# ansible 的 password_hash('bcrypt') 依赖 dlopen("libcrypt.so.1")。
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
# READLINE 8 与 NCURSES 6 从源码编译，gcc/make 必需；这两者用发布包自带 configure，
# autoconf 只有 el7 的 libxcrypt（tag 快照）需要。
# ncurses 6.6 的 configure 是 perl 脚本（且构建期还要 perl），必须装 perl。
install_packages gcc make tar gzip xz ca-certificates libuuid-devel perl
if [ "${TARGET_OS}" = "el7" ]; then
  # 共享 libxcrypt 在 el7 上取 GitHub tag 快照（无 configure），需 autoreconf；
  # pkgconfig 提供 configure.ac 用到的 PKG_PROG_PKG_CONFIG 宏。
  install_packages autoconf automake libtool pkgconfig
fi
ensure_curl

cd "$SOURCE_ROOT"
vendor_fetch_python_all "$SOURCE_ROOT"

# el7（glibc 2.17）的系统 libcrypt 不支持 bcrypt；ansible 2.21 的
# password_hash('bcrypt') 走 dlopen("libcrypt.so.1") 并检查 crypt_gensalt，
# 因此把共享 libxcrypt 装进前缀，由 python 二进制自带的 RPATH（$PKG_PREFIX/lib）
# 命中，目标机不需要 LD_LIBRARY_PATH 或包装脚本。el8+ 系统库已是 libxcrypt。
if [ "${TARGET_OS}" = "el7" ]; then
  vendor_fetch_libxcrypt_python "$SOURCE_ROOT"
  build_libxcrypt_shared "$PYPLUS_LIBCRYPT_DIR" "$PKG_PREFIX"
fi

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

# el7 档位：bcrypt 依赖链必须可用——ansible 按 dlopen("libcrypt.so.1") 取库，
# 要求库是 libxcrypt（有 crypt_gensalt）且命中的是前缀内那份（系统 glibc 2.17
# 的同名库没有这些符号）。maps 里的路径能同时证明加载来源。
if [ "${TARGET_OS}" = "el7" ]; then
  PKG_PREFIX="$PKG_PREFIX" "$PKG_PREFIX/bin/python3" - <<'PY'
import ctypes
import os
import sys

lib = ctypes.CDLL("libcrypt.so.1")
if not hasattr(lib, "crypt_gensalt_rn"):
    sys.exit("libcrypt.so.1 不是 libxcrypt（缺少 crypt_gensalt_rn），目标机 bcrypt 不可用")
loaded = {line.split()[-1] for line in open("/proc/self/maps") if "libcrypt" in line}
want = os.path.join(os.environ["PKG_PREFIX"], "lib") + os.sep
if not any(path.startswith(want) for path in loaded):
    sys.exit(f"libcrypt.so.1 未从前缀加载（实际：{' '.join(sorted(loaded))}）")
print("libcrypt:", " ".join(sorted(loaded)))
PY
fi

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
if [ "${TARGET_OS}" = "el7" ]; then
  [ -e "$PKG_PREFIX/lib/libcrypt.so.1" ] \
    || die "${PKG_PREFIX}/lib 下缺少 libcrypt.so.1（el7 档位必须自带共享 libxcrypt）"
fi
# RUNPATH 只对直接依赖生效，自带库之间的依赖由依赖方自己带：
# libssl → libcrypto，libreadline / libpanelw → libncursesw。
for lib in "$PKG_PREFIX"/lib/lib{ssl,readline,panelw}.so.*; do
  readelf -d "$lib" | grep -E "\((RPATH|RUNPATH)\).*${PKG_PREFIX}/lib" >/dev/null \
    || die "${lib} 缺少指向 ${PKG_PREFIX}/lib 的 rpath"
done

# 归档内不带 data/ 这层（条目为 <pkg>/...），解压到 /data 即落回原前缀
package_install_dir "$PKG_PREFIX" "$OUTPUT_DIR" "$(dirname "$PKG_PREFIX")"
