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

# SCLo 在 vault 的 base/updates/extras 之外，签名用 SIG key（centos-release-scl
# 自带，yum 安装它时已按 CentOS-7 主 key 校验）。包自带的 repo 文件指向已下线的
# mirrorlist，删掉后用同一 vault base 重写。
install_packages centos-release-scl centos-release-scl-rh
sclo_key=/etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-SIG-SCLo
[ -s "$sclo_key" ] || die "缺少 SCLo SIG key: ${sclo_key}"
vault="${EL7_VAULT_BASE:-https://vault.centos.org}"
if [ "$(uname -m)" = "aarch64" ]; then
  sclo_base="${vault}/altarch/7.9.2009/sclo/aarch64"
else
  sclo_base="${vault}/centos/7.9.2009/sclo/x86_64"
fi
rm -f /etc/yum.repos.d/CentOS-SCLo-*.repo
cat > /etc/yum.repos.d/CentOS-SCLo-Vault.repo <<REPO
[centos-sclo-rh]
name=CentOS-7 Vault - SCLo rh
baseurl=${sclo_base}/rh/
gpgcheck=1
gpgkey=file://${sclo_key}
enabled=1

[centos-sclo-sclo]
name=CentOS-7 Vault - SCLo sclo
baseurl=${sclo_base}/sclo/
gpgcheck=1
gpgkey=file://${sclo_key}
enabled=1
REPO

install_packages devtoolset-10-gcc make perl tar gzip xz ca-certificates \
  zlib-devel bzip2-devel xz-devel libffi-devel libuuid-devel \
  readline-devel ncurses-devel
ensure_curl

# enable 脚本对 MANPATH 没做空值保护，set -u 下直接 source 会报 unbound variable
set +u
. /opt/rh/devtoolset-10/enable
set -u
gcc --version | awk 'NR==1' >&2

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

export CPPFLAGS="-I$SQLITE_PREFIX/include"
export LDFLAGS="-L$SQLITE_PREFIX/lib"
export PKG_CONFIG_PATH="$SQLITE_PREFIX/lib/pkgconfig"
# shellcheck disable=SC2086  # configure 参数需要按空格拆分
./configure --prefix="$PKG_PREFIX" \
  --with-openssl="$SSL_PREFIX" \
  --with-openssl-rpath=auto \
  ${PKG_CONFIGURE_ARGS:-}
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
