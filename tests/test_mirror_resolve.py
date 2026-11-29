"""mirror_resolve.py 的纯函数与离线 CLI 测试（不联网）。"""
import subprocess
import sys
from pathlib import Path

import pytest

import mirror_resolve as mr

REPO_ROOT = Path(__file__).resolve().parents[1]
RESOLVER = REPO_ROOT / "scripts" / "mirror_resolve.py"
CONFIG = REPO_ROOT / "config.yaml"


def tsv(*args):
    out = subprocess.check_output(
        [sys.executable, str(RESOLVER), "--config", str(CONFIG), *args],
        text=True,
        cwd=str(REPO_ROOT),
    )
    return [line.split("\t") for line in out.rstrip("\n").splitlines()]


def test_default_name_includes_arch_only_for_multi_arch():
    assert mr.default_name("silo", "default", "1.0") == "silo-1.0.tar.gz"
    assert mr.default_name("silo", "amd64", "1.0") == "silo-amd64-1.0.tar.gz"


def test_adoptium_asset_name_for_8_and_21():
    assert (
        mr.adoptium_asset_name("jdk-21.0.13+9", "21.0.13+9", "amd64")
        == "OpenJDK21U-jdk_x64_linux_hotspot_21.0.13_9.tar.gz"
    )
    assert (
        mr.adoptium_asset_name("jdk8u512-b09", "8.0.512+9", "arm64")
        == "OpenJDK8U-jdk_aarch64_linux_hotspot_8u512b09.tar.gz"
    )


def test_parse_bare_hash_single_line_and_gpg_grouped():
    assert mr.parse_bare_hash("ab cd ef\n") == "abcdef"
    assert mr.parse_bare_hash("file.zip: AB12 CD34\nEF56\n") == "ab12cd34ef56"


def test_single_component_uses_default_asset():
    comp = {
        "version": "4.4.1",
        "single": True,
        "assets": {"default": "rabbitmq-server-generic-unix-{version}.tar.xz"},
    }
    entry = mr.build_entry("rabbitmq-server", comp, "amd64", None, [], dry=True)
    assert entry["arch"] == ""
    assert entry["filename"] == "rabbitmq-server-generic-unix-4.4.1.tar.xz"
    assert entry["source"] == entry["filename"]
    assert entry["expected_hash"] == ""


def test_direct_component_can_rename_asset_and_keep_source():
    comp = {
        "catalog": "direct",
        "version": "1.22.0",
        "tag": "v1.22.0",
        "assets": {"amd64": "alloy-{version}.linux-amd64.zip"},
        "source_assets": {"amd64": "alloy-linux-amd64.zip"},
        "urls": {"amd64": "https://example.com/{tag}/alloy-linux-amd64.zip"},
    }
    entry = mr.build_entry("alloy", comp, "amd64", None, [], dry=False)
    assert entry["filename"] == "alloy-1.22.0.linux-amd64.zip"
    assert entry["source"] == "alloy-linux-amd64.zip"
    assert entry["url"] == "https://example.com/v1.22.0/alloy-linux-amd64.zip"


def test_grafana_uses_package_sha256_as_expected_hash():
    comp = {
        "catalog": "grafana",
        "version": "13.3.1",
        "assets": {"amd64": "grafana-{version}.linux-amd64.tar.gz"},
    }
    packages = [{"os": "linux", "arch": "amd64", "sha256": "a" * 64 + "\n"}]
    entry = mr.build_entry("grafana", comp, "amd64", None, packages, dry=False)
    assert entry["expected_hash"] == "a" * 64
    assert entry["algorithm"] == "sha256"
    assert entry["url"] == (
        "https://dl.grafana.com/oss/release/grafana-13.3.1.linux-amd64.tar.gz"
    )


def test_grafana_rejects_package_without_sha256():
    comp = {"catalog": "grafana", "version": "13.3.1"}
    packages = [{"os": "linux", "arch": "amd64"}]
    with pytest.raises(SystemExit, match="缺少 sha256"):
        mr.build_entry("grafana", comp, "amd64", None, packages, dry=False)


def test_mysql_md5_regex_pairs_filename_and_hash():
    html = (
        "<td class='b'>Linux - Generic</td><td>"
        "(mysql-8.4.13-linux-glibc2.28-x86_64.tar.xz)</a></td>"
        '<td><code class="md5">aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa</code></td>'
        "(mysql-8.4.13-linux-glibc2.28-aarch64.tar.xz)</a></td>"
        '<td><code class="md5">bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb</code></td>'
    )
    table = dict(mr.MYSQL_MD5_RE.findall(html))
    assert table["mysql-8.4.13-linux-glibc2.28-x86_64.tar.xz"] == "a" * 32
    assert table["mysql-8.4.13-linux-glibc2.28-aarch64.tar.xz"] == "b" * 32


def test_mysql_minimal_entry_marks_transform_and_strip():
    item = {
        "version": "8.4.13",
        "arch": "arm64",
        "source": "mysql-8.4.13-linux-glibc2.28-aarch64.tar.xz",
        "filename": "mysql-8.4.13-linux-glibc2.28-aarch64-minimal.tar.xz",
        "transform": "mysql-minimal",
        "strip": True,
    }
    entry = mr.build_explicit_entry("mysql", item, {"catalog": "mysql"}, None, local="/tmp")
    assert entry["algorithm"] == "md5"
    assert entry["transform"] == "mysql-minimal"
    assert entry["strip"] is True
    assert entry["url"] == "/tmp/" + item["source"]


def test_tsv_output_has_eleven_columns(tmp_path):
    rows = tsv(
        "--section",
        "middleware",
        "--component",
        "rabbitmq-server",
        "--local",
        str(tmp_path),
        "--tsv",
    )
    assert len(rows) == 1
    assert len(rows[0]) == 11
    assert rows[0][0] == "rabbitmq-server"
    assert rows[0][2] == "-"
    assert rows[0][9] == "false"
    assert rows[0][10] == "-"
