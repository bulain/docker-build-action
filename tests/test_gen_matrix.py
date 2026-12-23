"""gen_matrix.py 的行为测试：版本/架构/覆盖语义变化时给出信号。"""
import json
import subprocess
import sys
from pathlib import Path

import pytest
import yaml

REPO_ROOT = Path(__file__).resolve().parents[1]
GEN_MATRIX = REPO_ROOT / "scripts" / "gen_matrix.py"


@pytest.fixture()
def base_config():
    with open(REPO_ROOT / "config.yaml", encoding="utf-8") as fh:
        return yaml.safe_load(fh)


def run_matrix(tmp_path, cfg, package, *extra):
    path = tmp_path / "config.yaml"
    path.write_text(yaml.safe_dump(cfg, sort_keys=False), encoding="utf-8")
    out = subprocess.check_output(
        [sys.executable, str(GEN_MATRIX), package, "--config", str(path), *extra],
        text=True,
        cwd=str(REPO_ROOT),
    )
    return json.loads(out)


def test_disabled_package_yields_empty_matrix(tmp_path, base_config):
    base_config["packages"]["nginx"]["enabled"] = False
    result = run_matrix(tmp_path, base_config, "nginx")
    assert result == {"matrix": {"include": []}, "count": 0}


def test_version_matrix_is_version_os_arch_cross_product(tmp_path, base_config):
    pkg = base_config["packages"]["nginx"]
    pkg["os"] = ["el8", "el9"]
    pkg["arches"] = ["amd64", "arm64"]
    pkg["version_matrix"] = ["1.0.0", "2.0.0"]
    result = run_matrix(tmp_path, base_config, "nginx")
    include = result["matrix"]["include"]
    assert result["count"] == 8
    combos = {(e["target_os"], e["target_arch"], e["pkg_version"]) for e in include}
    assert len(combos) == 8
    assert {e["pkg_version"] for e in include} == {"1.0.0", "2.0.0"}


def test_versions_can_override_per_os(tmp_path, base_config):
    pkg = base_config["packages"]["nginx"]
    pkg["os"] = ["el8", "el9"]
    pkg["arches"] = ["amd64"]
    pkg["version"] = "1.0.0"
    pkg["versions"] = {"el8": "1.1.1"}
    result = run_matrix(tmp_path, base_config, "nginx")
    versions = {e["target_os"]: e["pkg_version"] for e in result["matrix"]["include"]}
    assert versions == {"el8": "1.1.1", "el9": "1.0.0"}


def test_cli_version_override_wins_over_config(tmp_path, base_config):
    pkg = base_config["packages"]["nginx"]
    pkg["os"] = ["el9"]
    pkg["arches"] = ["amd64"]
    pkg["version_matrix"] = ["1.0.0", "2.0.0"]
    result = run_matrix(tmp_path, base_config, "nginx", "--version", "9.9.9")
    assert [e["pkg_version"] for e in result["matrix"]["include"]] == ["9.9.9"]


def test_arches_by_os_narrows_architectures(tmp_path, base_config):
    pkg = base_config["packages"]["nginx"]
    pkg["os"] = ["el7", "el9"]
    pkg["arches"] = ["amd64", "arm64"]
    pkg["arches_by_os"] = {"el7": ["amd64"]}
    result = run_matrix(tmp_path, base_config, "nginx")
    include = result["matrix"]["include"]
    el7 = [e for e in include if e["target_os"] == "el7"]
    assert el7, "应在 el7 档位生成条目"
    assert {e["target_arch"] for e in el7} == {"amd64"}
    el9 = [e for e in include if e["target_os"] == "el9"]
    assert {e["target_arch"] for e in el9} == {"amd64", "arm64"}


def test_python_matrix_carries_python_dep_vendor_fields(tmp_path, base_config):
    result = run_matrix(tmp_path, base_config, "python")
    include = result["matrix"]["include"]
    assert {e["target_os"] for e in include} == {"el7", "el8", "el9", "el10"}
    for entry in include:
        assert entry["vendor_sqlite"] == "3540100"
        for name in ("bzip2", "xz", "libffi", "readline", "ncurses"):
            version = entry[f"vendor_{name}"]
            assert version
            assert version in entry[f"vendor_{name}_url"]


def test_pgbackrest_matrix_carries_embedded_dep_vendor_fields(tmp_path, base_config):
    result = run_matrix(tmp_path, base_config, "pgbackrest")
    include = result["matrix"]["include"]
    assert include
    for entry in include:
        assert entry["vendor_openssl"]
        assert entry["vendor_zlib_version"]
        for name in ("bzip2", "lz4", "zstd", "libxml2", "libssh2", "libpq"):
            version = entry[f"vendor_{name}"]
            assert version
            assert version in entry[f"vendor_{name}_url"]


def test_entry_has_no_hash_fields_and_expands_go_url(tmp_path, base_config):
    result = run_matrix(tmp_path, base_config, "orchestrator")
    include = result["matrix"]["include"]
    assert include
    assert result["count"] == len(include)
    for entry in include:
        assert "source_sha256" not in entry
        assert "pkg_go_sha256" not in entry
        assert entry["pkg_go_version"] == "1.26.10"
        assert entry["pkg_go_url"] == (
            f"https://go.dev/dl/go1.26.10.linux-{entry['target_arch']}.tar.gz"
        )
        assert entry["pkg_version"] in entry["source_url"]
