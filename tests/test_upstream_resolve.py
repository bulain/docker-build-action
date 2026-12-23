"""upstream_resolve.py 的离线 CLI 测试（不联网）。"""
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
RESOLVER = REPO_ROOT / "scripts" / "upstream_resolve.py"
CONFIG = REPO_ROOT / "config.yaml"


def run(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, str(RESOLVER), "--config", str(CONFIG), *args],
        text=True,
        capture_output=True,
        cwd=str(REPO_ROOT),
    )


def tsv_rows(proc: subprocess.CompletedProcess) -> list[list[str]]:
    return [line.split("\t") for line in proc.stdout.rstrip("\n").splitlines()]


def test_repeated_component_narrows_to_matched_line():
    # 8.0 与 9.7/8.4 是两条主线：8.0.36-30 只命中 percona-xtrabackup-8.0
    proc = run(
        "--component",
        "percona-xtrabackup",
        "--component",
        "percona-xtrabackup-8.0",
        "--version",
        "8.0.36-30",
        "--tsv",
    )
    assert proc.returncode == 0, proc.stderr
    rows = tsv_rows(proc)
    assert rows
    assert all(r[0] == "percona-xtrabackup-8.0" for r in rows)
    assert all(r[1] == "8.0.36-30" for r in rows)
    amd64 = [r for r in rows if r[2] == "amd64"]
    arm64 = [r for r in rows if r[2] == "arm64"]
    # x86_64 tiers 显式接管：2.17 / 2.28 / 2.34 三档
    assert [r[3] for r in amd64] == ["2.17", "2.28", "2.34"]
    assert all("glibc2." in r[4] and "8.0.36-30" in r[4] for r in amd64)
    assert all(r[6] == "-" for r in amd64)
    # arm64 由 el8/el9 的官方 aarch64 RPM 重打包，输出与 x86_64 同形态
    assert [r[3] for r in arm64] == ["2.28", "2.34"]
    assert all(r[6] == "xtrabackup-tarball" for r in arm64)
    assert [r[5] for r in arm64] == [
        "percona-xtrabackup-8.0.36-30-Linux-aarch64.glibc2.28-minimal.tar.gz",
        "percona-xtrabackup-8.0.36-30-Linux-aarch64.glibc2.34-minimal.tar.gz",
    ]
    assert all(
        f"/redhat/{el}/aarch64/percona-xtrabackup-80-8.0.36-30.1.el{el}.aarch64.rpm"
        in r[4]
        for el, r in zip(["8", "9"], arm64)
    )


def test_version_single_component_free_override():
    # 单候选直接覆盖：percona-server 从 9.7.2-3 升到 9.7.5-1
    proc = run("--component", "percona-server", "--version", "9.7.5-1", "--tsv")
    assert proc.returncode == 0, proc.stderr
    rows = tsv_rows(proc)
    assert len(rows) == 2  # 默认两档 glibc
    assert all(r[0] == "percona-server" and r[1] == "9.7.5-1" for r in rows)
    assert all(r[2] == "amd64" and r[6] == "-" for r in rows)
    assert all("/Percona-Server-9.7/Percona-Server-9.7.5-1/" in r[4] for r in rows)


def test_version_unknown_line_falls_back_to_base():
    # 2.4.29 不属于 8.0/8.4/9.7 任何已配置主线：回退到基础组件 percona-xtrabackup
    proc = run(
        "--component",
        "percona-xtrabackup",
        "--component",
        "percona-xtrabackup-8.0",
        "--version",
        "2.4.29",
        "--tsv",
    )
    assert proc.returncode == 0, proc.stderr
    rows = tsv_rows(proc)
    assert all(r[0] == "percona-xtrabackup" and r[1] == "2.4.29" for r in rows)
    # 老版本没有 arm64 RPM：repack.min_version 拦住，只回落到 x86_64 tarball
    assert all(r[2] == "amd64" for r in rows)
    # xtrabackup 默认 2.28/2.34 + extra 2.39
    assert [r[3] for r in rows] == ["2.28", "2.34", "2.39"]
    assert "基础组件" in proc.stderr


def test_version_rejects_malformed_input():
    proc = run("--component", "percona-toolkit", "--version", "3", "--tsv")
    assert proc.returncode != 0
    assert "形如" in proc.stderr


def test_unknown_component_lists_available():
    proc = run("--component", "mysql", "--tsv")
    assert proc.returncode != 0
    assert "未知组件" in proc.stderr


def test_xtrabackup_arm64_repack_maps_tiers_to_el():
    proc = run(
        "--component",
        "percona-xtrabackup",
        "--component",
        "percona-xtrabackup-8.0",
        "--tsv",
    )
    assert proc.returncode == 0, proc.stderr
    rows = tsv_rows(proc)
    arm = [r for r in rows if r[2] == "arm64"]
    # 8.4.0-7 / 9.7.2-2 各覆盖 el8/el9/el10；8.0.35-31 仅 el8/el9
    assert len(arm) == 6 + 2
    for r in arm:
        comp, ver, arch, tier, url, filename, transform = r
        assert arch == "arm64" and transform == "xtrabackup-tarball"
        el = {"2.28": "8", "2.34": "9", "2.39": "10"}[tier]
        assert f"/binary/redhat/{el}/aarch64/" in url
        assert url.endswith(".aarch64.rpm")
        assert filename == (
            f"percona-xtrabackup-{ver}-Linux-aarch64.glibc{tier}-minimal.tar.gz"
        )
        if comp == "percona-xtrabackup-8.0" and tier == "2.39":
            raise AssertionError("8.0 线不应有 el10 arm64")
    assert {r[3] for r in arm if r[0] == "percona-xtrabackup-8.0"} == {"2.28", "2.34"}
    # x86_64 原样 tarball 行仍在，且与 arm64 输出名不冲突
    amd = [r for r in rows if r[2] == "amd64"]
    assert len(amd) == 6 + 3
    assert len({r[5] for r in rows}) == len(rows)
