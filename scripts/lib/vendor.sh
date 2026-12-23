#!/usr/bin/env bash
# nginx / OpenResty / HAProxy 的 vendor 静态植入，以及 python / pgbackrest 全档位自带的
# 运行时依赖（openssl/sqlite/zlib/bzip2/xz/libffi/readline/ncurses，以及 pgbackrest 的
# lz4/zstd/libxml2/libssh2/libpq）。
# 由构建脚本在 source common.sh 之后 source；依赖 common.sh 的
# fetch_source/extract_source/nproc_jobs 与 VENDOR_* 环境变量。
# shellcheck disable=SC2164  # 调用方都启用 set -e，cd 失败会直接退出
# shellcheck disable=SC2034  # *_DIR 由 vendor_fetch_* 导出、供调用脚本使用

# vendor_require_env：确认 vendor 依赖的版本与 URL 都已注入，缺失即失败。
vendor_require_env() {
  : "${VENDOR_OPENSSL:?缺少 VENDOR_OPENSSL}"
  : "${VENDOR_OPENSSL_URL:?缺少 VENDOR_OPENSSL_URL}"
  : "${VENDOR_PCRE2:?缺少 VENDOR_PCRE2}"
  : "${VENDOR_PCRE2_URL:?缺少 VENDOR_PCRE2_URL}"
  : "${VENDOR_ZLIB_PACKAGE:?缺少 VENDOR_ZLIB_PACKAGE}"
  : "${VENDOR_ZLIB_VERSION:?缺少 VENDOR_ZLIB_VERSION}"
  : "${VENDOR_ZLIB_URL:?缺少 VENDOR_ZLIB_URL}"
  : "${VENDOR_ZLIB_DIR:?缺少 VENDOR_ZLIB_DIR}"
  : "${VENDOR_LIBCRYPT:?缺少 VENDOR_LIBCRYPT}"
  : "${VENDOR_LIBCRYPT_URL:?缺少 VENDOR_LIBCRYPT_URL}"
}

# libxcrypt_generate_configure <解压后的源码目录>
# 发行版 tarball 自带 configure；GitHub tag 快照没有，需 autoreconf 生成，
# 且 el7 的 automake 1.13 低于 Makefile.am 要求的 1.14，先放宽版本线。
libxcrypt_generate_configure() {
  local src="$1"
  cd "$src"
  if [ ! -f configure ]; then
    if [ "${TARGET_OS}" = "el7" ]; then
      sed -i 's/^\([[:space:]]*\)1\.14/\11.13/' Makefile.am || true
    fi
    autoreconf -fiv
  fi
}

# build_libxcrypt <解压后的源码目录>
# 静态构建 libcrypt.a，供 nginx/haproxy 静态链接。
build_libxcrypt() {
  local src="$1"
  libxcrypt_generate_configure "$src"
  ./configure --prefix="$src/build" --enable-static --disable-shared --with-pic
  make -j"$(nproc_jobs)"
  make install
}

# build_libxcrypt_shared <解压后的源码目录> <安装前缀>
# 共享 libxcrypt 装进 <前缀>/lib（soname libcrypt.so.1），供 CPython 运行时
# dlopen 加载：el7 的系统 libcrypt 来自 glibc 2.17，不支持 bcrypt（$2b$），
# ansible 的 password_hash('bcrypt') 会直接失败。python 二进制自带
# RPATH=<前缀>/lib，装进前缀即可被 ansible 进程命中，目标机无需环境变量。
build_libxcrypt_shared() {
  local src="$1" prefix="$2"
  libxcrypt_generate_configure "$src"
  ./configure --prefix="$prefix" --enable-shared --disable-static --with-pic
  make -j"$(nproc_jobs)"
  make install
}

# vendor_fetch_all <源码根目录>
# 下载并解压四个 vendor 依赖，导出 OPENSSL_DIR / PCRE2_DIR / ZLIB_DIR /
# LIBCRYPT_DIR，并预编译 libcrypt.a。
vendor_fetch_all() {
  local root="$1" libxcrypt_archive
  cd "$root"

  fetch_source "$VENDOR_OPENSSL_URL" "openssl-$VENDOR_OPENSSL.tar.gz" openssl
  extract_source "openssl-$VENDOR_OPENSSL.tar.gz" "$root"

  fetch_source "$VENDOR_PCRE2_URL" "pcre2-$VENDOR_PCRE2.tar.gz" pcre2
  extract_source "pcre2-$VENDOR_PCRE2.tar.gz" "$root"

  fetch_source "$VENDOR_ZLIB_URL" "$VENDOR_ZLIB_DIR.tar.gz" "$VENDOR_ZLIB_PACKAGE"
  extract_source "$VENDOR_ZLIB_DIR.tar.gz" "$root"

  libxcrypt_archive=$(basename "$VENDOR_LIBCRYPT_URL")
  fetch_source "$VENDOR_LIBCRYPT_URL" "$libxcrypt_archive" libxcrypt
  extract_source "$libxcrypt_archive" "$root"

  OPENSSL_DIR="$root/openssl-$VENDOR_OPENSSL"
  PCRE2_DIR="$root/pcre2-$VENDOR_PCRE2"
  ZLIB_DIR="$root/$VENDOR_ZLIB_DIR"
  LIBCRYPT_DIR="$root/libxcrypt-$VENDOR_LIBCRYPT"

  build_libxcrypt "$LIBCRYPT_DIR"
}

# build_openssl_static <openssl 源码目录>
# 只产出静态库到 <dir>/build，-lssl/-lcrypto 只能取到 .a；
# el7 额外 no-async（与 ansible-build 保持一致）。
build_openssl_static() {
  local dir="$1" opts
  cd "$dir"
  opts=(--prefix="$dir/build" --libdir=lib no-shared no-tests)
  if [ "${TARGET_OS}" = "el7" ]; then
    opts+=(no-async)
  fi
  ./config "${opts[@]}"
  make -j"$(nproc_jobs)"
  make install_sw
}

# build_openssl_static_pic <源码目录> <安装前缀>
# 静态 OpenSSL（仅 .a）安装到指定前缀，带 -fPIC：供 Erlang crypto NIF 这类
# 被静态链接进共享库（crypto.so）的场景使用（no-shared 不会自动加 shared_cflag）。
build_openssl_static_pic() {
  local dir="$1" prefix="$2"
  cd "$dir"
  ./config --prefix="$prefix" --libdir=lib no-shared no-tests -fPIC
  make -j"$(nproc_jobs)"
  make install_sw
}

# build_ncurses_static <源码目录> <安装前缀>
# 静态 libtinfo/libncurses（仅 .a，带 -fPIC）+ curses.h/term.h，供 Erlang erts
# （prim_tty）静态链接 termcap：保留交互终端能力，同时去掉对目标机 libtinfo
# soname（.so.5/.so.6）的依赖。
# CFLAGS 必须显式 -fPIC：ncurses configure 没有 --with-pic，默认静态库非 PIC，
# 链接进 PIE 可执行文件或共享库会报 R_X86_64_PC32 relocation 错误。
# --disable-widec：OTP 的 termcap 探测只尝试 tinfo/ncurses 等窄库名，且只需
# tgetent/tgetstr/tgoto/tputs 等窄接口；widec 会改名 libtinfow/libncursesw 导致探测不到。
build_ncurses_static() {
  local dir="$1" prefix="$2"
  cd "$dir"
  CFLAGS="-O2 -fPIC" ./configure --prefix="$prefix" \
    --without-shared --disable-widec \
    --without-debug --without-ada --without-manpages --without-progs \
    --with-termlib
  make -j"$(nproc_jobs)"
  # 只安装库和头文件，跳过 install.data：--without-progs 会退回用系统自带 tic，
  # el7 的 tic 5.9 无法生成 ncurses 6.6 的 terminfo；Erlang 链接也不需要 terminfo 数据库。
  make install.libs
}

# build_pcre2_static <pcre2 源码目录>
# 静态 PCRE2 + JIT；HAProxy 的 USE_STATIC_PCRE2 用 pcre2-config 取 -Wl,-Bstatic 链接方式。
build_pcre2_static() {
  local dir="$1"
  cd "$dir"
  CFLAGS="-fPIC -O2" ./configure --prefix="$dir/build" \
    --disable-shared --enable-static --enable-jit
  make -j"$(nproc_jobs)"
  make install
}

# build_zlib_static <zlib 源码目录>
# 经典 zlib 与 zlib-ng 兼容层都能在源码目录就地产出 libz.a / zlib.h。
build_zlib_static() {
  local dir="$1"
  cd "$dir"
  if [ "${VENDOR_ZLIB_PACKAGE}" = "zlib-ng" ]; then
    CFLAGS="-fPIC" ./configure --zlib-compat
  else
    CFLAGS="-fPIC" ./configure --static
  fi
  make -j"$(nproc_jobs)" libz.a
}

# prebuild_zlib_ng <zlib 源码目录>
# nginx/OpenResty 的 make 会自行编译 --with-zlib 指定的目录；zlib-ng 必须先用
# --zlib-compat 预编译出 libz.a。调用点须在 configure 之后、make 之前，保证
# libz.a 比 objs/Makefile 新，不触发 distclean 重建。经典 zlib 无需预编译。
# 子 shell 里切目录：调用方紧接着要在自己的源码目录跑 make，cwd 不能外泄。
prebuild_zlib_ng() {
  [ "${VENDOR_ZLIB_PACKAGE}" = "zlib-ng" ] || return 0
  local dir="$1"
  (
    cd "$dir"
    CFLAGS="-fPIC" ./configure --zlib-compat
    make -j"$(nproc_jobs)" libz.a
  )
}

# ---- python 全档位自带依赖 ----
# 全部装进同一个 <prefix>（共享库进 <prefix>/lib、.pc 进 <prefix>/lib/pkgconfig、
# 头文件进 <prefix>/include），CPython 靠 PKG_CONFIG_PATH + CPPFLAGS/LDFLAGS 找到。

# python 不用 pcre2 / libcrypt，只校验它自己那 8 个依赖 + zlib 的打包字段；
# libxcrypt 仅 el7 档位携带（由 vendor_fetch_libxcrypt_python 单独取）。
vendor_require_python_env() {
  : "${VENDOR_OPENSSL:?缺少 VENDOR_OPENSSL}"
  : "${VENDOR_OPENSSL_URL:?缺少 VENDOR_OPENSSL_URL}"
  : "${VENDOR_ZLIB_PACKAGE:?缺少 VENDOR_ZLIB_PACKAGE}"
  : "${VENDOR_ZLIB_VERSION:?缺少 VENDOR_ZLIB_VERSION}"
  : "${VENDOR_ZLIB_URL:?缺少 VENDOR_ZLIB_URL}"
  : "${VENDOR_ZLIB_DIR:?缺少 VENDOR_ZLIB_DIR}"
  : "${VENDOR_SQLITE:?缺少 VENDOR_SQLITE}"
  : "${VENDOR_SQLITE_URL:?缺少 VENDOR_SQLITE_URL}"
  : "${VENDOR_BZIP2:?缺少 VENDOR_BZIP2}"
  : "${VENDOR_BZIP2_URL:?缺少 VENDOR_BZIP2_URL}"
  : "${VENDOR_XZ:?缺少 VENDOR_XZ}"
  : "${VENDOR_XZ_URL:?缺少 VENDOR_XZ_URL}"
  : "${VENDOR_LIBFFI:?缺少 VENDOR_LIBFFI}"
  : "${VENDOR_LIBFFI_URL:?缺少 VENDOR_LIBFFI_URL}"
  : "${VENDOR_READLINE:?缺少 VENDOR_READLINE}"
  : "${VENDOR_READLINE_URL:?缺少 VENDOR_READLINE_URL}"
  : "${VENDOR_NCURSES:?缺少 VENDOR_NCURSES}"
  : "${VENDOR_NCURSES_URL:?缺少 VENDOR_NCURSES_URL}"
}

# vendor_fetch_python_all <源码根目录>
# 下载并解压 python 自带的 8 个依赖，导出 *_DIR 供各自 build_* 使用。
vendor_fetch_python_all() {
  local root="$1"
  cd "$root"

  fetch_source "$VENDOR_OPENSSL_URL" "openssl-$VENDOR_OPENSSL.tar.gz" openssl
  extract_source "openssl-$VENDOR_OPENSSL.tar.gz" "$root"

  fetch_source "$VENDOR_ZLIB_URL" "$VENDOR_ZLIB_DIR.tar.gz" "$VENDOR_ZLIB_PACKAGE"
  extract_source "$VENDOR_ZLIB_DIR.tar.gz" "$root"

  fetch_source "$VENDOR_SQLITE_URL" "sqlite-autoconf-$VENDOR_SQLITE.tar.gz" sqlite
  extract_source "sqlite-autoconf-$VENDOR_SQLITE.tar.gz" "$root"

  fetch_source "$VENDOR_BZIP2_URL" "bzip2-$VENDOR_BZIP2.tar.gz" bzip2
  extract_source "bzip2-$VENDOR_BZIP2.tar.gz" "$root"

  fetch_source "$VENDOR_XZ_URL" "xz-$VENDOR_XZ.tar.gz" xz
  extract_source "xz-$VENDOR_XZ.tar.gz" "$root"

  fetch_source "$VENDOR_LIBFFI_URL" "libffi-$VENDOR_LIBFFI.tar.gz" libffi
  extract_source "libffi-$VENDOR_LIBFFI.tar.gz" "$root"

  fetch_source "$VENDOR_READLINE_URL" "readline-$VENDOR_READLINE.tar.gz" readline
  extract_source "readline-$VENDOR_READLINE.tar.gz" "$root"

  fetch_source "$VENDOR_NCURSES_URL" "ncurses-$VENDOR_NCURSES.tar.gz" ncurses
  extract_source "ncurses-$VENDOR_NCURSES.tar.gz" "$root"

  PYPLUS_OPENSSL_DIR="$root/openssl-$VENDOR_OPENSSL"
  PYPLUS_ZLIB_DIR="$root/$VENDOR_ZLIB_DIR"
  PYPLUS_SQLITE_DIR="$root/sqlite-autoconf-$VENDOR_SQLITE"
  PYPLUS_BZIP2_DIR="$root/bzip2-$VENDOR_BZIP2"
  PYPLUS_XZ_DIR="$root/xz-$VENDOR_XZ"
  PYPLUS_LIBFFI_DIR="$root/libffi-$VENDOR_LIBFFI"
  PYPLUS_READLINE_DIR="$root/readline-$VENDOR_READLINE"
  PYPLUS_NCURSES_DIR="$root/ncurses-$VENDOR_NCURSES"
}

# vendor_fetch_libxcrypt_python <源码根目录>
# el7 档位额外携带共享 libxcrypt：下载并解压，导出 PYPLUS_LIBCRYPT_DIR。
# 只有该档位调用，VENDOR_LIBCRYPT* 缺失不影响其它档位。
vendor_fetch_libxcrypt_python() {
  local root="$1" libxcrypt_archive
  cd "$root"
  : "${VENDOR_LIBCRYPT:?缺少 VENDOR_LIBCRYPT}"
  : "${VENDOR_LIBCRYPT_URL:?缺少 VENDOR_LIBCRYPT_URL}"
  libxcrypt_archive=$(basename "$VENDOR_LIBCRYPT_URL")
  fetch_source "$VENDOR_LIBCRYPT_URL" "$libxcrypt_archive" libxcrypt
  extract_source "$libxcrypt_archive" "$root"
  PYPLUS_LIBCRYPT_DIR="$root/libxcrypt-$VENDOR_LIBCRYPT"
}

# build_openssl_shared_python <源码目录> <前缀>
# 共享 OpenSSL 装进 <前缀>/lib；el7 加 no-async（与 ansible-build 一致）。
# -Wl,-rpath：libssl 依赖 libcrypto，RUNPATH 不向下传递，libssl 自己要带。
build_openssl_shared_python() {
  local dir="$1" prefix="$2" opts
  cd "$dir"
  opts=(--prefix="$prefix" --libdir=lib shared no-tests "-Wl,-rpath,$prefix/lib")
  if [ "${TARGET_OS}" = "el7" ]; then
    opts+=(no-async)
  fi
  ./config "${opts[@]}"
  make -j"$(nproc_jobs)"
  make install_sw
}

# build_zlib_python <源码目录> <前缀>
# 共享 libz + zlib.pc 装进 <前缀>；el8+ 用 zlib-ng 兼容层。
build_zlib_python() {
  local dir="$1" prefix="$2"
  cd "$dir"
  if [ "${VENDOR_ZLIB_PACKAGE}" = "zlib-ng" ]; then
    CFLAGS="-fPIC" ./configure --prefix="$prefix" --zlib-compat
  else
    CFLAGS="-fPIC" ./configure --prefix="$prefix"
  fi
  make -j"$(nproc_jobs)"
  make install
}

# build_sqlite_python <源码目录> <前缀>
# 静态库装进 <前缀>/lib：CPython 以静态链接进 _sqlite3，避免目标机 libsqlite3 冲突。
build_sqlite_python() {
  local dir="$1" prefix="$2"
  cd "$dir"
  CFLAGS="-fPIC -O2" ./configure --prefix="$prefix" --disable-shared --enable-static
  make -j"$(nproc_jobs)"
  make install
}

# build_bzip2_python <源码目录> <前缀>
# bzip2 无 configure，也没有共享库安装目标：用 Makefile-libbz2_so 产出 libbz2.so，
# 手动装库与头文件。
build_bzip2_python() {
  local dir="$1" prefix="$2"
  cd "$dir"
  make -j"$(nproc_jobs)" -f Makefile-libbz2_so
  make -j"$(nproc_jobs)" libbz2.a
  install -d "$prefix/lib/pkgconfig" "$prefix/include" "$prefix/bin"
  install -m 755 libbz2.so."$VENDOR_BZIP2" "$prefix/lib/"
  ln -sf "libbz2.so.$VENDOR_BZIP2" "$prefix/lib/libbz2.so.1.0"
  ln -sf "libbz2.so.$VENDOR_BZIP2" "$prefix/lib/libbz2.so"
  install -m 644 bzlib.h "$prefix/include/"
  # 手写 .pc：上游不提供，缺了它有 .pc 探测的库会走 AC_CHECK_LIB 兜底（也能过），
  # 但 ctypes 等后置依赖更稳
  cat > "$prefix/lib/pkgconfig/bzip2.pc" <<PC
prefix=$prefix
exec_prefix=\${prefix}
libdir=\${exec_prefix}/lib
includedir=\${prefix}/include

Name: bzip2
Description: bzip2 compression library
Version: $VENDOR_BZIP2
Libs: -L\${libdir} -lbz2
Cflags: -I\${includedir}
PC
}

# build_xz_python <源码目录> <前缀>：共享 liblzma + liblzma.pc。
build_xz_python() {
  local dir="$1" prefix="$2"
  cd "$dir"
  ./configure --prefix="$prefix" --disable-static --enable-shared \
    --disable-nls --disable-doc --disable-lzmadec --disable-lzmainfo --disable-xz \
    --disable-xzdec --disable-lzma-links --disable-scripts
  make -j"$(nproc_jobs)"
  make install
}

# build_libffi_python <源码目录> <前缀>：静态库装进 <前缀>/lib，CPython 以静态链接进 _ctypes。
# libffi 的 soname 随发行版变（libffi.so.6 / .so.7 / .so.8），动态链接在 soname 不同的
# 目标机上会让 ctypes 加载失败。-fPIC 必需：_ctypes 是共享模块，链入的静态库要带 PIC。
build_libffi_python() {
  local dir="$1" prefix="$2"
  cd "$dir"
  CFLAGS="-fPIC -O2" ./configure --prefix="$prefix" --disable-shared --enable-static
  make -j"$(nproc_jobs)"
  make install
}

# build_ncurses_python <源码目录> <前缀>
# CPython 只经 pkg-config 探测 curses（优先 ncursesw），故必须 widec + 生成 .pc。
# --enable-rpath：libpanelw 依赖 libncursesw，自带库之间的依赖也要 RUNPATH 才不落到系统库
# （RUNPATH 不向下传递）。不加 --with-termlib：拆出 libtinfow 后 readline 探测 -lncursesw
# 找不到 tgetent，会退回内置 termcap 并让 readline.pc 依赖不存在的 ncurses。
build_ncurses_python() {
  local dir="$1" prefix="$2"
  cd "$dir"
  ./configure --prefix="$prefix" --with-shared --enable-rpath --without-debug --without-ada \
    --enable-widec --enable-pc-files --with-pkg-config-libdir="$prefix/lib/pkgconfig"
  make -j"$(nproc_jobs)"
  make install
}

# build_readline_python <源码目录> <前缀>
# 依赖 ncurses 已装进同一前缀；--with-curses 让 readline.pc 带上 curses 链接信息。
# LDFLAGS 带 rpath：libreadline 依赖 libncursesw。
build_readline_python() {
  local dir="$1" prefix="$2"
  cd "$dir"
  CPPFLAGS="-I$prefix/include -I$prefix/include/ncursesw" \
    LDFLAGS="-L$prefix/lib -Wl,-rpath,$prefix/lib" \
    ./configure --prefix="$prefix" --with-curses --enable-shared --disable-static
  make -j"$(nproc_jobs)" SHLIB_LIBS="-lncursesw"
  make install
}

# ---- pgbackrest 全档位自带依赖 ----
# 与 python 复用 vendored openssl/zlib/bzip2；lz4/zstd/libxml2/libssh2/libpq 各自构建。
# 全部以共享库装进同一 <prefix>/lib（.pc 进 <prefix>/lib/pkgconfig），并自带指回前缀的
# rpath（RUNPATH 不向下传递，自带库之间的依赖由依赖方自己带）。

vendor_require_pgbackrest_env() {
  : "${VENDOR_OPENSSL:?缺少 VENDOR_OPENSSL}"
  : "${VENDOR_OPENSSL_URL:?缺少 VENDOR_OPENSSL_URL}"
  : "${VENDOR_ZLIB_PACKAGE:?缺少 VENDOR_ZLIB_PACKAGE}"
  : "${VENDOR_ZLIB_VERSION:?缺少 VENDOR_ZLIB_VERSION}"
  : "${VENDOR_ZLIB_URL:?缺少 VENDOR_ZLIB_URL}"
  : "${VENDOR_ZLIB_DIR:?缺少 VENDOR_ZLIB_DIR}"
  : "${VENDOR_BZIP2:?缺少 VENDOR_BZIP2}"
  : "${VENDOR_BZIP2_URL:?缺少 VENDOR_BZIP2_URL}"
  : "${VENDOR_LZ4:?缺少 VENDOR_LZ4}"
  : "${VENDOR_LZ4_URL:?缺少 VENDOR_LZ4_URL}"
  : "${VENDOR_ZSTD:?缺少 VENDOR_ZSTD}"
  : "${VENDOR_ZSTD_URL:?缺少 VENDOR_ZSTD_URL}"
  : "${VENDOR_LIBXML2:?缺少 VENDOR_LIBXML2}"
  : "${VENDOR_LIBXML2_URL:?缺少 VENDOR_LIBXML2_URL}"
  : "${VENDOR_LIBSSH2:?缺少 VENDOR_LIBSSH2}"
  : "${VENDOR_LIBSSH2_URL:?缺少 VENDOR_LIBSSH2_URL}"
  : "${VENDOR_LIBPQ:?缺少 VENDOR_LIBPQ}"
  : "${VENDOR_LIBPQ_URL:?缺少 VENDOR_LIBPQ_URL}"
}

# vendor_fetch_pgbackrest_all <源码根目录>
# 下载并解压 pgbackrest 自带的 8 个依赖，导出 PGBR_*_DIR 供各自 build_* 使用。
vendor_fetch_pgbackrest_all() {
  local root="$1"
  cd "$root"

  fetch_source "$VENDOR_OPENSSL_URL" "openssl-$VENDOR_OPENSSL.tar.gz" openssl
  extract_source "openssl-$VENDOR_OPENSSL.tar.gz" "$root"

  fetch_source "$VENDOR_ZLIB_URL" "$VENDOR_ZLIB_DIR.tar.gz" "$VENDOR_ZLIB_PACKAGE"
  extract_source "$VENDOR_ZLIB_DIR.tar.gz" "$root"

  fetch_source "$VENDOR_BZIP2_URL" "bzip2-$VENDOR_BZIP2.tar.gz" bzip2
  extract_source "bzip2-$VENDOR_BZIP2.tar.gz" "$root"

  fetch_source "$VENDOR_LZ4_URL" "lz4-$VENDOR_LZ4.tar.gz" lz4
  extract_source "lz4-$VENDOR_LZ4.tar.gz" "$root"

  fetch_source "$VENDOR_ZSTD_URL" "zstd-$VENDOR_ZSTD.tar.gz" zstd
  extract_source "zstd-$VENDOR_ZSTD.tar.gz" "$root"

  fetch_source "$VENDOR_LIBXML2_URL" "libxml2-$VENDOR_LIBXML2.tar.xz" libxml2
  extract_source "libxml2-$VENDOR_LIBXML2.tar.xz" "$root"

  fetch_source "$VENDOR_LIBSSH2_URL" "libssh2-$VENDOR_LIBSSH2.tar.gz" libssh2
  extract_source "libssh2-$VENDOR_LIBSSH2.tar.gz" "$root"

  fetch_source "$VENDOR_LIBPQ_URL" "postgresql-$VENDOR_LIBPQ.tar.gz" libpq
  extract_source "postgresql-$VENDOR_LIBPQ.tar.gz" "$root"

  PGBR_OPENSSL_DIR="$root/openssl-$VENDOR_OPENSSL"
  PGBR_ZLIB_DIR="$root/$VENDOR_ZLIB_DIR"
  PGBR_BZIP2_DIR="$root/bzip2-$VENDOR_BZIP2"
  PGBR_LZ4_DIR="$root/lz4-$VENDOR_LZ4"
  PGBR_ZSTD_DIR="$root/zstd-$VENDOR_ZSTD"
  PGBR_LIBXML2_DIR="$root/libxml2-$VENDOR_LIBXML2"
  PGBR_LIBSSH2_DIR="$root/libssh2-$VENDOR_LIBSSH2"
  PGBR_LIBPQ_DIR="$root/postgresql-$VENDOR_LIBPQ"
}

# build_lz4_shared <源码目录> <前缀>：只装共享库与头文件（BUILD_STATIC=no 跳过 liblz4.a）。
build_lz4_shared() {
  local dir="$1" prefix="$2"
  cd "$dir"
  make -C lib -j"$(nproc_jobs)" BUILD_STATIC=no lib-release
  make -C lib PREFIX="$prefix" BUILD_STATIC=no install
}

# build_zstd_shared <源码目录> <前缀>：只有共享库需要 rtld，静态库不构建。
build_zstd_shared() {
  local dir="$1" prefix="$2"
  cd "$dir"
  make -C lib -j"$(nproc_jobs)" libzstd-release
  make -C lib PREFIX="$prefix" install-pc install-shared install-includes
}

# build_libxml2_shared <源码目录> <前缀>
# 2.15.4 仍带 autotools；el7/el8 的 python3 3.6 跑不了它要求的 meson >= 0.61。
# ICU/Python/lzma 不启用，zlib 经前缀的 zlib.pc 探测（libxml2.so 需要自带 rpath 才能
# 运行时命前缀内 libz，RUNPATH 不向下传递）。
build_libxml2_shared() {
  local dir="$1" prefix="$2"
  cd "$dir"
  CPPFLAGS="-I$prefix/include" \
    LDFLAGS="-L$prefix/lib -Wl,-rpath,$prefix/lib" \
    PKG_CONFIG_PATH="$prefix/lib/pkgconfig" \
    ./configure --prefix="$prefix" --disable-static --enable-shared \
      --without-python --without-icu --without-modules --without-debug \
      --without-readline --without-history
  make -j"$(nproc_jobs)"
  make install
}

# build_libssh2_shared <源码目录> <前缀>
# 加密后端固定 OpenSSL、压缩固定 zlib，均从前缀探测；关掉示例与测试。
build_libssh2_shared() {
  local dir="$1" prefix="$2"
  cd "$dir"
  CPPFLAGS="-I$prefix/include" \
    LDFLAGS="-L$prefix/lib -Wl,-rpath,$prefix/lib" \
    PKG_CONFIG_PATH="$prefix/lib/pkgconfig" \
    ./configure --prefix="$prefix" \
      --with-crypto=openssl --with-libz \
      --disable-static --enable-shared \
      --disable-examples-build --disable-docker-tests --disable-sshd-tests
  make -j"$(nproc_jobs)"
  make install
}

# build_libpq_shared <源码目录> <前缀>
# 只编 PostgreSQL 的 src/interfaces/libpq：顶层 configure 生成配置头文件，
# make 只跑 libpq 子目录（SHLIB_PREREQS 会先构建 src/port 与 src/common 的 shlib 库），
# 安装 libpq.so.5、libpq-fe.h 与 libpq.pc。
build_libpq_shared() {
  local dir="$1" prefix="$2"
  cd "$dir"
  CPPFLAGS="-I$prefix/include" \
    LDFLAGS="-L$prefix/lib -Wl,-rpath,$prefix/lib" \
    PKG_CONFIG_PATH="$prefix/lib/pkgconfig" \
    ./configure --prefix="$prefix" \
      --with-openssl --without-readline --without-ldap --without-gssapi \
      --without-zlib --without-icu --without-lz4 --without-zstd \
      --without-systemd --disable-nls
  make -C src/interfaces/libpq -j"$(nproc_jobs)"
  make -C src/interfaces/libpq install
  # libpq-fe.h 依赖 postgres_ext.h，后者又包含 configure 生成的 pg_config_ext.h；
  # libpq 的 install 目标不装这两个头（顶层 src/include install 才装），这里补进前缀。
  install -m 644 "$dir/src/include/postgres_ext.h" \
    "$dir/src/include/pg_config_ext.h" "$prefix/include/"
}
