#!/usr/bin/env bash
# 在目标档位容器内编译 CPython 并打包。
# el8+ 与 PostgreSQL 的做法一致：链接系统动态库（openssl/sqlite/readline/
# ncurses/libffi/uuid/bz2/lzma/zlib），目标机需具备对应 runtime 库。
# el7 的系统组件（gcc 4.8.5 / OpenSSL 1.0.2 / SQLite 3.7）不满足 3.13，
# 由 python-el7.sh 自带工具链与依赖。
set -euo pipefail
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$SCRIPT_DIR/common.sh"

if [ "${TARGET_OS:-}" = "el7" ]; then
  exec bash "$SCRIPT_DIR/python-el7.sh"
fi

: "${PKG:?缺少 PKG}"
: "${PKG_VERSION:?缺少 PKG_VERSION}"
: "${SOURCE_URL:?缺少 SOURCE_URL}"
: "${SOURCE_DIR_NAME:?缺少 SOURCE_DIR_NAME}"
: "${PKG_PREFIX:?缺少 PKG_PREFIX}"
: "${OUTPUT_DIR:?缺少 OUTPUT_DIR}"

SOURCE_ROOT="${BUILD_SOURCE_DIR:-/data/src}"
mkdir -p "$SOURCE_ROOT" "$PKG_PREFIX"

configure_repos
install_packages gcc make tar gzip xz ca-certificates \
  zlib-devel bzip2-devel xz-devel libffi-devel libuuid-devel \
  openssl-devel readline-devel ncurses-devel sqlite-devel
ensure_curl

cd "$SOURCE_ROOT"

fetch_source "$SOURCE_URL" "$SOURCE_DIR_NAME.tar.xz" "$PKG"
extract_source "$SOURCE_DIR_NAME.tar.xz" "$SOURCE_ROOT"

cd "$SOURCE_ROOT/$SOURCE_DIR_NAME"

# shellcheck disable=SC2086  # configure 参数需要按空格拆分
./configure --prefix="$PKG_PREFIX" ${PKG_CONFIGURE_ARGS:-}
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

# 归档内不带 data/ 这层（条目为 <pkg>/...），解压到 /data 即落回原前缀
package_install_dir "$PKG_PREFIX" "$OUTPUT_DIR" "$(dirname "$PKG_PREFIX")"
