#!/usr/bin/env python3
"""把 Percona 官方 aarch64 RPM 重打包成与 x86_64 minimal tarball 同形态的 tar.gz。

背景：Percona 只发布 x86_64 通用 tarball，arm64 仅提供 aarch64 RPM。为了让 arm64
与 x86_64 走同一套解压部署流程，这里把 RPM 里的文件按 x86_64 minimal 的目录布局
重新组装：

    <name>/bin/                  xbcloud / xbcloud_osenv / xbcrypt / xbstream / xtrabackup
    <name>/lib/private/          RPM 自带的私有共享库（二进制 RPATH=$ORIGIN/../lib/private）
    <name>/lib/plugin/           keyring 插件（并保留空 debug/ 目录，同 minimal 形态）
    <name>/lib/                  *.a
    <name>/include/              kmip 头文件
    <name>/man/                  man1/man8
    <name>/LICENSE               RPM 里的 LICENSE
    <name>/xtrabackup-debug      不打包（minimal 包不包含调试二进制）

支持 RPM payload 的 cpio 格式与 xz / gzip / bzip2 / zstd 压缩；zstd 走 ctypes 调用
libzstd，找不到时回退 zstd 命令，不需要安装 rpm2cpio/cpio。输出 tar.gz 归一化
属主为 root:root、mtime=0、条目按路径排序，保证相同 RPM 重跑哈希一致。

用法：
  scripts/transforms/xtrabackup_tarball.py <input.aarch64.rpm> <output.tar.gz>

输出顶层目录名取输出文件名去掉 .tar.gz，例如
  percona-xtrabackup-8.4.0-7-Linux-aarch64.glibc2.28-minimal.tar.gz
  -> 顶层 percona-xtrabackup-8.4.0-7-Linux-aarch64.glibc2.28-minimal/
"""
from __future__ import annotations

import argparse
import bz2
import ctypes
import ctypes.util
import gzip
import json
import lzma
import os
import posixpath
import re
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile

RPM_MAGIC = b"\xed\xab\xee\xdb"
RPM_HEADER_MAGIC = b"\x8e\xad\xe8\x01"
TAG_PAYLOADFORMAT = 1124
TAG_PAYLOADCOMPRESSOR = 1125
EM_AARCH64 = 183

REQUIRED_BINS = ("xtrabackup", "xbstream", "xbcloud", "xbcrypt", "xbcloud_osenv")


def _parse_header(buf: bytes, off: int) -> tuple[dict[int, object], int]:
    if buf[off : off + 4] != RPM_HEADER_MAGIC:
        raise ValueError(f"RPM header magic 不符（offset {off}）")
    nindex, hsize = struct.unpack(">II", buf[off + 8 : off + 16])
    idx = off + 16
    data = idx + nindex * 16
    if data + hsize > len(buf):
        raise ValueError("RPM header 被截断")
    tags: dict[int, object] = {}
    for i in range(nindex):
        tag, typ, offset, count = struct.unpack(
            ">IIII", buf[idx + i * 16 : idx + i * 16 + 16]
        )
        pos = data + offset
        if typ == 6:  # STRING
            end = buf.index(b"\0", pos)
            tags[tag] = buf[pos:end].decode("utf-8", "replace")
        elif typ == 8 or typ == 9:  # STRING_ARRAY / I18NSTRING
            values = []
            q = pos
            for _ in range(count):
                end = buf.index(b"\0", q)
                values.append(buf[q:end].decode("utf-8", "replace"))
                q = end + 1
            tags[tag] = values
        elif typ == 4:
            tags[tag] = list(struct.unpack(f">{count}I", buf[pos : pos + 4 * count]))
        elif typ == 3:
            tags[tag] = list(struct.unpack(f">{count}H", buf[pos : pos + 2 * count]))
        elif typ == 2:
            tags[tag] = list(buf[pos : pos + count])
        # 其他类型（BIN/INT64/NULL 等）本脚本不需要，跳过
    return tags, data + hsize


def parse_rpm(raw: bytes) -> tuple[dict[int, object], bytes]:
    if len(raw) < 96 or raw[:4] != RPM_MAGIC:
        raise ValueError("不是有效的 RPM 文件（lead magic 不符）")
    _, sig_end = _parse_header(raw, 96)
    sig_end = (sig_end + 7) & ~7  # signature header 后按 8 字节对齐
    header, payload_pos = _parse_header(raw, sig_end)
    return header, raw[payload_pos:]


def _zstd_decompress(data: bytes) -> bytes:
    # 优先使用 ctypes 调用系统 libzstd，避免依赖 zstd 命令行
    libname = ctypes.util.find_library("zstd") or "libzstd.so.1"
    try:
        lib = ctypes.CDLL(libname)
    except OSError:
        lib = None
    if lib is not None:
        lib.ZSTD_createDStream.restype = ctypes.c_void_p
        lib.ZSTD_initDStream.argtypes = [ctypes.c_void_p]
        lib.ZSTD_initDStream.restype = ctypes.c_size_t
        lib.ZSTD_decompressStream.argtypes = [
            ctypes.c_void_p,
            ctypes.c_void_p,
            ctypes.c_void_p,
        ]
        lib.ZSTD_decompressStream.restype = ctypes.c_size_t
        lib.ZSTD_isError.argtypes = [ctypes.c_size_t]
        lib.ZSTD_isError.restype = ctypes.c_uint
        lib.ZSTD_getErrorName.argtypes = [ctypes.c_size_t]
        lib.ZSTD_getErrorName.restype = ctypes.c_char_p
        lib.ZSTD_freeDStream.argtypes = [ctypes.c_void_p]

        class _InBuf(ctypes.Structure):
            _fields_ = [
                ("src", ctypes.c_void_p),
                ("size", ctypes.c_size_t),
                ("pos", ctypes.c_size_t),
            ]

        class _OutBuf(ctypes.Structure):
            _fields_ = [
                ("dst", ctypes.c_void_p),
                ("size", ctypes.c_size_t),
                ("pos", ctypes.c_size_t),
            ]

        stream = lib.ZSTD_createDStream()
        if not stream:
            raise RuntimeError("ZSTD_createDStream 失败")
        try:
            lib.ZSTD_initDStream(stream)
            in_arr = (ctypes.c_char * len(data)).from_buffer_copy(data)
            inbuf = _InBuf(ctypes.cast(in_arr, ctypes.c_void_p), len(data), 0)
            out_cap = 1 << 20
            out_arr = ctypes.create_string_buffer(out_cap)
            chunks: list[bytes] = []
            while inbuf.pos < inbuf.size:
                outbuf = _OutBuf(ctypes.cast(out_arr, ctypes.c_void_p), out_cap, 0)
                ret = lib.ZSTD_decompressStream(
                    stream, ctypes.byref(outbuf), ctypes.byref(inbuf)
                )
                if lib.ZSTD_isError(ret):
                    raise ValueError(
                        "zstd 解压失败: "
                        + lib.ZSTD_getErrorName(ret).decode("utf-8", "replace")
                    )
                if outbuf.pos:
                    chunks.append(out_arr.raw[: outbuf.pos])
            return b"".join(chunks)
        finally:
            lib.ZSTD_freeDStream(stream)

    try:
        proc = subprocess.run(
            ["zstd", "-dc"], input=data, capture_output=True, check=True
        )
    except FileNotFoundError as exc:
        raise RuntimeError("缺少 libzstd 与 zstd 命令，无法解压 RPM payload") from exc
    except subprocess.CalledProcessError as exc:
        raise ValueError(f"zstd 解压失败: {exc.stderr.decode(errors='replace')}") from exc
    return proc.stdout


def decompress_payload(payload: bytes, compressor: str) -> bytes:
    comp = (compressor or "").strip().lower()
    if comp in ("", "none"):
        return payload
    if comp in ("gzip", "gz"):
        return gzip.decompress(payload)
    if comp in ("xz", "lzma"):
        return lzma.decompress(payload)
    if comp in ("bzip2", "bz2"):
        return bz2.decompress(payload)
    if comp == "zstd":
        return _zstd_decompress(payload)
    raise ValueError(f"不支持的 RPM payload 压缩算法: {compressor}")


def iter_cpio(buf: bytes):
    """解析 newc CPIO，产出 (name, mode, data_memoryview)。"""
    view = memoryview(buf)
    pos = 0
    while True:
        if view[pos : pos + 6] not in (b"070701", b"070702"):
            raise ValueError(f"RPM payload 不是有效 CPIO（offset {pos}）")
        fields = [
            int(bytes(view[pos + 6 + i * 8 : pos + 6 + (i + 1) * 8]), 16)
            for i in range(13)
        ]
        mode = fields[1]
        filesize = fields[6]
        namesize = fields[11]
        name_start = pos + 110
        name = bytes(view[name_start : name_start + namesize - 1]).decode(
            "utf-8", "surrogateescape"
        )
        p = (name_start + namesize + 3) & ~3
        data = view[p : p + filesize]
        pos = (p + filesize + 3) & ~3
        if name in ("TRAILER!!!", "./TRAILER!!!") or name.startswith("/TRAILER"):
            break
        yield name, mode, data


def _try_map_str(name: str) -> str | None:
    """RPM 绝对路径映射成 x86_64 tarball 内的相对路径；不用的文件返回 None。"""
    n = name
    if n.startswith("./"):
        n = n[2:]
    elif n.startswith("/"):
        n = n[1:]
    n = n.rstrip("/")
    if not n or n == ".":
        return None

    if n.startswith("usr/bin/"):
        base = n[len("usr/bin/") :]
        if "/" in base:
            return None
        # minimal 包不含调试二进制（x86_64 官方 minimal 同样剔除）
        if base == "xtrabackup-debug" or base.endswith("-debug"):
            return None
        return f"bin/{base}"

    if n.startswith("usr/lib/private/"):
        return "lib/private/" + n[len("usr/lib/private/") :]

    if n.startswith("usr/lib64/xtrabackup/plugin/"):
        return "lib/plugin/" + n[len("usr/lib64/xtrabackup/plugin/") :]
    if n.startswith("usr/lib/xtrabackup/plugin/"):
        return "lib/plugin/" + n[len("usr/lib/xtrabackup/plugin/") :]

    if n.startswith("usr/lib64/"):
        base = n[len("usr/lib64/") :]
        if "/" not in base and base.endswith(".a"):
            return f"lib/{base}"
        return None
    if n.startswith("usr/lib/"):
        base = n[len("usr/lib/") :]
        if "/" not in base and base.endswith(".a"):
            return f"lib/{base}"
        return None

    if n.startswith("usr/include/"):
        return "include/" + n[len("usr/include/") :]

    if n.startswith("usr/share/man/"):
        return "man/" + n[len("usr/share/man/") :]

    if n.startswith("usr/share/doc/") and posixpath.basename(n) == "LICENSE":
        return "LICENSE"

    # 9.7 起 RPM 带 SBOM；x86 tarball 放在顶层 sbom/，文件名也去掉 RPM 包名里的系列号
    if n.startswith("usr/share/percona-xtrabackup-") and "/sbom/" in n:
        rest = n.split("/sbom/", 1)[1]
        if "/" in rest:
            return None
        base = re.sub(r"^percona-xtrabackup-\d+\.", "percona-xtrabackup.", rest)
        return f"sbom/{base}"

    return None


def map_rpm_path(name: str) -> str | None:
    rel = _try_map_str(name)
    if rel is None:
        return None
    parts = rel.split("/")
    if any(part in ("", ".", "..") for part in parts):
        raise ValueError(f"RPM 路径映射后越界: {name} -> {rel}")
    return rel


def extract_payload(cpio_buf: bytes, stage: str) -> int:
    extracted = 0
    for name, mode, data in iter_cpio(cpio_buf):
        rel = map_rpm_path(name)
        if rel is None:
            continue
        dst = os.path.join(stage, *rel.split("/"))
        kind = stat.S_IFMT(mode)
        if kind == stat.S_IFDIR:
            os.makedirs(dst, exist_ok=True)
            os.chmod(dst, stat.S_IMODE(mode) or 0o755)
        elif kind == stat.S_IFLNK:
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            if os.path.lexists(dst):
                os.unlink(dst)
            os.symlink(bytes(data).decode("utf-8", "surrogateescape"), dst)
            extracted += 1
        elif kind == stat.S_IFREG:
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            if os.path.lexists(dst):
                os.unlink(dst)
            with open(dst, "wb") as fh:
                fh.write(data)
            os.chmod(dst, stat.S_IMODE(mode))
            extracted += 1
    return extracted


def _elf_machine(path: str) -> int | None:
    with open(path, "rb") as fh:
        head = fh.read(20)
    if len(head) < 20 or head[:4] != b"\x7fELF":
        return None
    endian = "<" if head[5] == 1 else ">"
    return struct.unpack_from(endian + "H", head, 18)[0]


def validate_stage(stage: str) -> None:
    missing = [
        b for b in REQUIRED_BINS if not os.path.isfile(os.path.join(stage, "bin", b))
    ]
    if missing:
        raise ValueError(f"RPM 缺少必要二进制: {', '.join(missing)}")
    priv = os.path.join(stage, "lib", "private")
    if not os.path.isdir(priv) or not os.listdir(priv):
        raise ValueError("RPM 缺少 lib/private 私有库目录")

    elf_count = 0
    for root, _dirs, files in os.walk(stage):
        for name in files:
            path = os.path.join(root, name)
            if os.path.islink(path):
                continue
            machine = _elf_machine(path)
            if machine is None:
                continue
            if machine != EM_AARCH64:
                raise ValueError(
                    f"产物不是 aarch64 ELF（e_machine={machine}）: {path}"
                )
            elf_count += 1
    if elf_count == 0:
        raise ValueError("产物里没有 ELF 文件，输入 RPM 可能损坏")


def _add_dir(tf: tarfile.TarFile, arcname: str, mode: int = 0o755) -> None:
    info = tarfile.TarInfo(arcname.rstrip("/") + "/")
    info.type = tarfile.DIRTYPE
    info.mode = mode
    info.uid = info.gid = 0
    info.uname = info.gname = "root"
    info.mtime = 0
    tf.addfile(info)


def write_tarball(stage: str, output: str) -> None:
    base = os.path.basename(output)
    if not base.endswith(".tar.gz"):
        raise ValueError(f"输出文件名必须以 .tar.gz 结尾: {base}")
    top = base[: -len(".tar.gz")]
    if not top or "/" in top:
        raise ValueError(f"输出顶层目录名非法: {top!r}")

    tmp = output + ".tmp"
    with open(tmp, "wb") as raw:
        with gzip.GzipFile(
            filename="", mode="wb", fileobj=raw, compresslevel=6, mtime=0
        ) as gz:
            with tarfile.open(fileobj=gz, mode="w", format=tarfile.GNU_FORMAT) as tf:
                _add_dir(tf, top)
                for root, dirs, files in os.walk(stage, topdown=True):
                    dirs.sort()
                    files.sort()
                    rel_root = os.path.relpath(root, stage)
                    if rel_root != ".":
                        arc_dir = f"{top}/{rel_root.replace(os.sep, '/')}"
                        mode = stat.S_IMODE(os.lstat(root).st_mode)
                        _add_dir(tf, arc_dir, mode)
                    for name in files:
                        path = os.path.join(root, name)
                        rel = name if rel_root == "." else f"{rel_root}/{name}"
                        arcname = f"{top}/{rel.replace(os.sep, '/')}"
                        st = os.lstat(path)
                        info = tarfile.TarInfo(arcname)
                        info.uid = info.gid = 0
                        info.uname = info.gname = "root"
                        info.mtime = 0
                        if stat.S_ISLNK(st.st_mode):
                            info.type = tarfile.SYMTYPE
                            info.mode = 0o777
                            info.linkname = os.readlink(path)
                            tf.addfile(info)
                        else:
                            info.type = tarfile.REGTYPE
                            info.mode = stat.S_IMODE(st.st_mode)
                            info.size = st.st_size
                            with open(path, "rb") as fh:
                                tf.addfile(info, fh)
    os.replace(tmp, output)


def convert_cpio(cpio_buf: bytes, output: str) -> None:
    stage = tempfile.mkdtemp(prefix="xtrabackup-rpm.")
    try:
        extracted = extract_payload(cpio_buf, stage)
        if extracted == 0:
            raise ValueError("RPM payload 中没有可打包的文件")
        # 保留 x86 minimal 的空 debug 插件目录条目
        os.makedirs(os.path.join(stage, "lib", "plugin", "debug"), exist_ok=True)
        validate_stage(stage)
        write_tarball(stage, output)
    finally:
        shutil.rmtree(stage, ignore_errors=True)


def convert_rpm(rpm_path: str, output: str) -> None:
    with open(rpm_path, "rb") as fh:
        raw = fh.read()
    header, payload = parse_rpm(raw)
    fmt = str(header.get(TAG_PAYLOADFORMAT) or "cpio")
    if fmt != "cpio":
        raise ValueError(f"不支持的 RPM payload 格式: {fmt}")
    compressor = str(header.get(TAG_PAYLOADCOMPRESSOR) or "")
    cpio_buf = decompress_payload(payload, compressor)
    convert_cpio(cpio_buf, output)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Percona aarch64 RPM -> x86_64 minimal 形态 tarball")
    parser.add_argument("input", help="Percona 官方 aarch64 RPM")
    parser.add_argument("output", help="输出 tar.gz 路径（顶层目录名取自文件名）")
    args = parser.parse_args(argv)
    try:
        convert_rpm(args.input, args.output)
    except (OSError, ValueError, RuntimeError) as exc:
        print(f"[xtrabackup-tarball] ERROR: {exc}", file=sys.stderr)
        return 1
    print(
        json.dumps(
            {
                "input": args.input,
                "output": args.output,
                "size": os.path.getsize(args.output),
            },
            ensure_ascii=False,
        ),
        file=sys.stderr,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
