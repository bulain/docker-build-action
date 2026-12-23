"""xtrabackup_tarball.py 的离线测试：不依赖 rpm2cpio/cpio，用合成 CPIO 验证布局映射。"""
import gzip
import struct
import sys
import tarfile
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
TRANSFORMS = REPO_ROOT / "scripts" / "transforms"
if str(TRANSFORMS) not in sys.path:
    sys.path.insert(0, str(TRANSFORMS))

import xtrabackup_tarball as xt  # noqa: E402


def fake_elf(machine: int = 183) -> bytes:
    buf = bytearray(32)
    buf[:4] = b"\x7fELF"
    buf[4] = 2  # ELFCLASS64
    buf[5] = 1  # little-endian
    buf[6] = 1
    struct.pack_into("<H", buf, 18, machine)
    return bytes(buf)


def newc(name: str, mode: int, data: bytes = b"", ino: int = 1) -> bytes:
    fields = [ino, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(name) + 1, 0]
    out = b"070701" + b"".join(f"{x:08x}".encode() for x in fields)
    out += name.encode() + b"\0"
    out += b"\0" * (-len(out) % 4)
    out += data
    out += b"\0" * (-len(out) % 4)
    return out


def build_cpio(entries) -> bytes:
    out = bytearray()
    for i, (name, mode, data) in enumerate(entries, start=1):
        out += newc(name, mode, data, ino=i)
    out += newc("TRAILER!!!", 0, b"", ino=len(entries) + 1)
    return bytes(out)


def base_entries() -> list[tuple[str, int, bytes]]:
    return [
        ("./usr/bin", 0o40755, b""),
        ("./usr/bin/xtrabackup", 0o100755, fake_elf()),
        ("./usr/bin/xbstream", 0o100755, fake_elf()),
        ("./usr/bin/xbcloud", 0o100755, fake_elf()),
        ("./usr/bin/xbcrypt", 0o100755, fake_elf()),
        ("./usr/bin/xbcloud_osenv", 0o100755, b"#!/bin/bash\n"),
        ("./usr/bin/xtrabackup-debug", 0o100755, fake_elf()),
        ("./usr/lib/private/libfoo.so.1", 0o100755, fake_elf()),
        ("./usr/lib/private/libfoo.so", 0o120777, b"libfoo.so.1"),
        ("./usr/lib64/xtrabackup/plugin/component_keyring_file.so", 0o100755, fake_elf()),
        ("./usr/lib/libkmip.a", 0o100644, b"!<arch>\n"),
        ("./usr/include/kmip.h", 0o100644, b"/* header */\n"),
        ("./usr/share/man/man1/xtrabackup.1.gz", 0o100644, gzip.compress(b"man")),
        (
            "./usr/share/doc/percona-xtrabackup-84/LICENSE",
            0o100644,
            b"GNU GPL\n",
        ),
        ("./usr/lib/.build-id/aa/bb", 0o120777, b"../../../bin/xtrabackup"),
    ]


def test_map_rpm_path_layout():
    assert xt.map_rpm_path("./usr/bin/xtrabackup") == "bin/xtrabackup"
    assert xt.map_rpm_path("./usr/bin/xtrabackup-debug") is None
    assert xt.map_rpm_path("./usr/lib/private/libfoo.so") == "lib/private/libfoo.so"
    assert (
        xt.map_rpm_path("./usr/lib64/xtrabackup/plugin/component_keyring_file.so")
        == "lib/plugin/component_keyring_file.so"
    )
    assert xt.map_rpm_path("./usr/lib/xtrabackup/plugin/a.so") == "lib/plugin/a.so"
    assert xt.map_rpm_path("./usr/lib/libkmip.a") == "lib/libkmip.a"
    assert xt.map_rpm_path("./usr/lib64/libx.a") == "lib/libx.a"
    assert xt.map_rpm_path("./usr/include/kmip.h") == "include/kmip.h"
    assert xt.map_rpm_path("./usr/share/man/man1/xtrabackup.1.gz") == "man/man1/xtrabackup.1.gz"
    assert xt.map_rpm_path("./usr/share/doc/percona-xtrabackup-84/LICENSE") == "LICENSE"
    assert (
        xt.map_rpm_path("./usr/share/percona-xtrabackup-97/sbom/percona-xtrabackup-97.cdx.json")
        == "sbom/percona-xtrabackup.cdx.json"
    )
    assert xt.map_rpm_path("./usr/lib/.build-id/aa/bb") is None
    assert xt.map_rpm_path("./etc/passwd") is None


def test_map_rpm_path_rejects_traversal():
    with pytest.raises(ValueError):
        xt.map_rpm_path("./usr/lib/private/../../etc/passwd")


def test_convert_cpio_matches_x86_minimal_layout(tmp_path):
    out = tmp_path / "percona-xtrabackup-8.4.0-7-Linux-aarch64.glibc2.34-minimal.tar.gz"
    cpio = build_cpio(base_entries())
    xt.convert_cpio(cpio, str(out))
    assert out.is_file()

    with tarfile.open(out, "r:gz") as tf:
        members = {m.name: m for m in tf.getmembers()}
        top = "percona-xtrabackup-8.4.0-7-Linux-aarch64.glibc2.34-minimal"
        assert f"{top}/bin/xtrabackup" in members
        assert f"{top}/bin/xbcloud_osenv" in members
        assert f"{top}/bin/xtrabackup-debug" not in members
        assert f"{top}/lib/private/libfoo.so" in members
        assert members[f"{top}/lib/private/libfoo.so"].issym()
        assert members[f"{top}/lib/private/libfoo.so"].linkname == "libfoo.so.1"
        assert f"{top}/lib/plugin/component_keyring_file.so" in members
        debug_member = members.get(f"{top}/lib/plugin/debug/") or members[
            f"{top}/lib/plugin/debug"
        ]
        assert debug_member.isdir()
        assert f"{top}/lib/libkmip.a" in members
        assert f"{top}/include/kmip.h" in members
        assert f"{top}/man/man1/xtrabackup.1.gz" in members
        assert f"{top}/LICENSE" in members
        assert not any(".build-id" in name for name in members)
        assert members[f"{top}/bin/xtrabackup"].uid == 0
        assert members[f"{top}/bin/xtrabackup"].mtime == 0
        assert members[f"{top}/bin/xtrabackup"].mode == 0o755

    # gzip 头 mtime=0，重复转换字节一致
    first = out.read_bytes()
    assert first[4:8] == b"\x00\x00\x00\x00"
    xt.convert_cpio(cpio, str(out))
    assert out.read_bytes() == first


def test_convert_cpio_rejects_x86_elf(tmp_path):
    entries = list(base_entries())
    entries[1] = ("./usr/bin/xtrabackup", 0o100755, fake_elf(62))
    out = tmp_path / "percona-xtrabackup-8.4.0-7-Linux-aarch64.glibc2.34-minimal.tar.gz"
    with pytest.raises(ValueError, match="aarch64"):
        xt.convert_cpio(build_cpio(entries), str(out))
    assert not out.exists()


def test_convert_cpio_rejects_missing_binary(tmp_path):
    entries = [e for e in base_entries() if e[0] != "./usr/bin/xbstream"]
    out = tmp_path / "percona-xtrabackup-8.4.0-7-Linux-aarch64.glibc2.34-minimal.tar.gz"
    with pytest.raises(ValueError, match="xbstream"):
        xt.convert_cpio(build_cpio(entries), str(out))


def test_decompress_payload_supports_gzip_xz_and_bzip2():
    import bz2
    import lzma

    assert xt.decompress_payload(gzip.compress(b"abc"), "gzip") == b"abc"
    assert xt.decompress_payload(lzma.compress(b"abc"), "xz") == b"abc"
    assert xt.decompress_payload(bz2.compress(b"abc"), "bzip2") == b"abc"
    with pytest.raises(ValueError):
        xt.decompress_payload(b"abc", "lzo")
