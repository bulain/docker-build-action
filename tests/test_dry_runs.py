"""配置冒烟：全量 dry-run / 矩阵生成必须在不联网的前提下成功。"""
import json
import os
import subprocess
import sys
from pathlib import Path

import pytest
import yaml

REPO_ROOT = Path(__file__).resolve().parents[1]
CONFIG = REPO_ROOT / "config.yaml"

DRY_RUN_CASES = [
    ("monitoring", ["scripts/monitoring.sh", "--all", "--dry-run"]),
    ("middleware", ["scripts/middleware.sh", "--all", "--dry-run"]),
    ("jdk", ["scripts/jdk.sh", "--all", "--dry-run"]),
    ("upstream-percona", ["scripts/upstream-percona.sh", "--dry-run"]),
    (
        "middleware-version",
        [
            "scripts/mirror.sh", "--section", "middleware",
            "rabbitmq-server", "rabbitmq-server-4.2", "rabbitmq-server-3.13",
            "--version", "4.2.10", "--dry-run",
        ],
    ),
    (
        "jdk-version",
        [
            "scripts/mirror.sh", "--section", "jdk",
            "temurin8", "temurin17", "temurin21", "temurin25",
            "--version", "21.0.14.1+2", "--dry-run",
        ],
    ),
    (
        "upstream-xtrabackup-version",
        [
            "scripts/upstream-percona.sh",
            "--component", "percona-xtrabackup",
            "--component", "percona-xtrabackup-8.0",
            "--version", "8.0.36-30", "--dry-run",
        ],
    ),
]


@pytest.mark.parametrize("name,cmd", DRY_RUN_CASES, ids=[c[0] for c in DRY_RUN_CASES])
def test_dry_run_resolves_full_config(name, cmd):
    # 让脚本内部调用的 python 与 pytest 一致（CI 里是带 PyYAML 的 venv）
    env = dict(os.environ, PYTHON=sys.executable)
    subprocess.run(
        ["bash", *cmd],
        cwd=str(REPO_ROOT),
        env=env,
        check=True,
        stdout=subprocess.DEVNULL,
    )


def test_version_override_rejects_all_components():
    env = dict(os.environ, PYTHON=sys.executable)
    proc = subprocess.run(
        ["bash", "scripts/mirror.sh", "--section", "middleware", "--all",
         "--version", "4.2.10", "--dry-run"],
        cwd=str(REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
    )
    assert proc.returncode != 0
    assert "--all" in proc.stderr


def test_every_package_generates_a_matrix():
    with open(CONFIG, encoding="utf-8") as fh:
        packages = yaml.safe_load(fh)["packages"]
    for package in packages:
        out = subprocess.check_output(
            [sys.executable, str(REPO_ROOT / "scripts" / "gen_matrix.py"), package],
            text=True,
            cwd=str(REPO_ROOT),
        )
        result = json.loads(out)
        assert result["count"] == len(result["matrix"]["include"])
