#!/usr/bin/env bash
# 在目标档位容器内编译 pgBackRest 并打包。
# 运行时依赖全部从源码编进前缀（/data/pgbackrest/lib + rpath），目标机除 glibc 外无需预装。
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
vendor_require_pgbackrest_env

SOURCE_ROOT="${BUILD_SOURCE_DIR:-/data/src}"
mkdir -p "$SOURCE_ROOT" "$PKG_PREFIX"

configure_repos
# 构建工具：meson/ninja 用 python3 运行/自举；OpenSSL configure 需要 perl；
# PostgreSQL 的 configure 强制检查 bison/flex。各依赖均为发布包自带 configure/Makefile，
# 不需要 autotools。
install_packages gcc gcc-c++ make tar gzip xz ca-certificates perl python3 bison flex diffutils
if [ "${TARGET_OS}" = "el7" ]; then
  install_packages pkgconfig
  # pgBackRest 需要 C11；系统 gcc 4.8.5 不满足，切 SCLo devtoolset-10（含 g++ 供 ninja 自举）
  el7_enable_devtoolset
  install_packages devtoolset-10-gcc-c++
else
  install_packages pkgconf-pkg-config
fi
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

fetch_source "$SOURCE_URL" "$PKG-$PKG_VERSION.tar.gz" "$PKG"
extract_source "$PKG-$PKG_VERSION.tar.gz" "$SOURCE_ROOT"

# 依赖全部编进前缀：构建期靠 CPPFLAGS/LDFLAGS/PKG_CONFIG_PATH 定位，
# 运行时由各共享库自身的 RUNPATH 指回前缀（RUNPATH 不向下传递，依赖方各自携带）。
export CPPFLAGS="-I$PKG_PREFIX/include"
export LDFLAGS="-L$PKG_PREFIX/lib -Wl,-rpath,$PKG_PREFIX/lib"
export PKG_CONFIG_PATH="$PKG_PREFIX/lib/pkgconfig"
# meson 的 cc.find_library（bz2 / 可选 backtrace）走编译器库搜索路径，额外兜底
export LIBRARY_PATH="$PKG_PREFIX/lib${LIBRARY_PATH:+:$LIBRARY_PATH}"
export CPATH="$PKG_PREFIX/include${CPATH:+:$CPATH}"

vendor_fetch_pgbackrest_all "$SOURCE_ROOT"

# 依赖按被依赖顺序编译：openssl/zlib/bzip2 复用 python 的构建函数，
# 其余（lz4/zstd/libxml2/libssh2/libpq）见 lib/vendor.sh。
build_openssl_shared_python "$PGBR_OPENSSL_DIR" "$PKG_PREFIX"
build_zlib_python "$PGBR_ZLIB_DIR" "$PKG_PREFIX"
build_bzip2_python "$PGBR_BZIP2_DIR" "$PKG_PREFIX"
build_lz4_shared "$PGBR_LZ4_DIR" "$PKG_PREFIX"
build_zstd_shared "$PGBR_ZSTD_DIR" "$PKG_PREFIX"
build_libxml2_shared "$PGBR_LIBXML2_DIR" "$PKG_PREFIX"
build_libssh2_shared "$PGBR_LIBSSH2_DIR" "$PKG_PREFIX"
build_libpq_shared "$PGBR_LIBPQ_DIR" "$PKG_PREFIX"

# Meson 只经 pkg-config 探测依赖；逐个确认 .pc 已装进前缀，避免静默关闭功能
for pc in openssl zlib liblz4 libzstd libxml-2.0 libssh2 libpq; do
  pkg-config --exists "$pc" || die "前缀缺少 pkg-config 文件: ${pc}"
done

BUILD_DIR="$SOURCE_ROOT/build-$PKG"
# libssh2 / libzstd 强制启用（已在前缀内构建）；libsystemd 关闭（不引入 systemd 运行时依赖）
"${MESON[@]}" setup "$BUILD_DIR" "$SOURCE_ROOT/$SOURCE_DIR_NAME" \
  --prefix="$PKG_PREFIX" \
  --libdir=lib \
  --buildtype=release \
  -Dconfigdir=/etc/pgbackrest \
  -Dlibsystemd=disabled \
  -Dlibssh2=enabled \
  -Dlibzstd=enabled
ninja -C "$BUILD_DIR" -j"$(nproc_jobs)"
ninja -C "$BUILD_DIR" install

PGBACKREST_BIN="$PKG_PREFIX/bin/pgbackrest"
[ -x "$PGBACKREST_BIN" ] || die "未找到 ${PGBACKREST_BIN}"

# 清理依赖安装附带的非运行时文件（libxml2 的 xmllint/xml2-config、libpq 静态库与示例配置）
find "$PKG_PREFIX/bin" -mindepth 1 -maxdepth 1 ! -name pgbackrest -exec rm -rf -- {} +
rm -rf "$PKG_PREFIX/share"
rm -f "$PKG_PREFIX/lib/libpq.a"

ldd "$PGBACKREST_BIN" >&2
ldd_out=$(ldd "$PGBACKREST_BIN")
if grep -q 'not found' <<< "$ldd_out"; then
  die "pgbackrest 存在缺失的动态依赖"
fi

# 除前缀内共享库外，只允许 glibc 基础库与动态加载器；其余落到系统库即判失败。
# ldd 给出的是加载器的实际解析结果，顺带校验各 vendored 共享库自带的 rpath 生效。
while IFS= read -r line; do
  # el7 的 vdso 行是 `linux-vdso.so.1 =>  (0x...)`（路径为空），先跳过
  case "$line" in
    *linux-vdso.so*) continue ;;
  esac
  case "$line" in
    *"=>"*) lib=$(awk '{print $3}' <<< "$line") ;;
    *) lib=$(awk '{print $1}' <<< "$line") ;;
  esac
  [ -n "$lib" ] || continue
  case "$lib" in
    "$PKG_PREFIX"/lib/*) ;;
    /*)
      case "${lib##*/}" in
        libc.so.* | libm.so.* | libdl.so.* | libpthread.so.* | librt.so.* | libresolv.so.* | \
          libgcc_s.so.* | libutil.so.* | ld-linux*.so.*) ;;
        *) die "pgbackrest 仍依赖系统库: ${line}" ;;
      esac
      ;;
    *) die "pgbackrest 依赖来源异常: ${line}" ;;
  esac
done <<< "$ldd_out"

# 预期动态依赖必须全部从 vendored 共享库加载
for lib in libssl.so libcrypto.so libz.so libbz2.so liblz4.so libzstd.so libxml2.so libssh2.so libpq.so; do
  path=$(awk -v n="$lib" 'index($1, n) == 1 && $2 == "=>" {print $3; exit}' <<< "$ldd_out")
  [ -n "$path" ] || die "pgbackrest 未链接 ${lib}（预期使用前缀内 vendored 共享库）"
  case "$path" in
    "$PKG_PREFIX"/lib/*) ;;
    *) die "${lib} 未从 ${PKG_PREFIX}/lib 加载: ${path}" ;;
  esac
done

"$PGBACKREST_BIN" version >&2

# 归档内不带 data/ 这层（条目为 <pkg>/...），解压到 /data 即落回原前缀
package_install_dir "$PKG_PREFIX" "$OUTPUT_DIR" "$(dirname "$PKG_PREFIX")"
