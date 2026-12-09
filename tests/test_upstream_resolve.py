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
    # tiers 显式接管：2.17 / 2.28 / 2.34 三档
    assert [r[2] for r in rows] == ["2.17", "2.28", "2.34"]
    assert all("glibc2." in r[3] and "8.0.36-30" in r[3] for r in rows)


def test_version_single_component_free_override():
    # 单候选直接覆盖：percona-server 从 9.7.2-3 升到 9.7.5-1
    proc = run("--component", "percona-server", "--version", "9.7.5-1", "--tsv")
    assert proc.returncode == 0, proc.stderr
    rows = tsv_rows(proc)
    assert len(rows) == 2  # 默认两档 glibc
    assert all(r[0] == "percona-server" and r[1] == "9.7.5-1" for r in rows)
    assert all("/Percona-Server-9.7/Percona-Server-9.7.5-1/" in r[3] for r in rows)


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
    # xtrabackup 默认 2.28/2.34 + extra 2.39
    assert [r[2] for r in rows] == ["2.28", "2.34", "2.39"]
    assert "基础组件" in proc.stderr


def test_version_rejects_malformed_input():
    proc = run("--component", "percona-toolkit", "--version", "3", "--tsv")
    assert proc.returncode != 0
    assert "形如" in proc.stderr


def test_unknown_component_lists_available():
    proc = run("--component", "mysql", "--tsv")
    assert proc.returncode != 0
    assert "未知组件" in proc.stderr
