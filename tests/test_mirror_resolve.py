"""mirror_resolve.py 的纯函数与离线 CLI 测试（不联网）。"""
import email.message
import subprocess
import sys
import urllib.error
from pathlib import Path

import pytest

import mirror_resolve as mr

REPO_ROOT = Path(__file__).resolve().parents[1]
RESOLVER = REPO_ROOT / "scripts" / "mirror_resolve.py"
CONFIG = REPO_ROOT / "config.yaml"
MYSQL_PAGE_FIXTURE = Path(__file__).resolve().parent / "fixtures" / "mysql_download_page.html"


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


def test_resolve_tag_expands_only_version_placeholder():
    assert mr.resolve_tag({"tag": "v{version}"}, "4.2.10") == "v4.2.10"
    # 固定 tag（pgsty 的 RELEASE.<ISO>）原样返回；无 tag 时等于版本
    assert (
        mr.resolve_tag({"tag": "RELEASE.2026-11-12T00-00-00Z"}, "1.0")
        == "RELEASE.2026-11-12T00-00-00Z"
    )
    assert mr.resolve_tag({}, "4.2.10") == "4.2.10"


def _run_resolver(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, str(RESOLVER), "--config", str(CONFIG), *args],
        text=True,
        capture_output=True,
        cwd=str(REPO_ROOT),
    )


def test_version_override_narrows_to_maintenance_line():
    proc = _run_resolver(
        "--section",
        "middleware",
        "--component",
        "rabbitmq-server",
        "--component",
        "rabbitmq-server-4.2",
        "--component",
        "rabbitmq-server-3.13",
        "--version",
        "4.2.10",
        "--dry-run",
    )
    assert proc.returncode == 0, proc.stderr
    # 只命中 4.2 主线：版本与资产名都按覆盖值展开，其余两条主线不在清单里
    assert proc.stdout.startswith(
        "rabbitmq-server-4.2\t4.2.10\t-\trabbitmq-server-generic-unix-4.2.10.tar.xz"
    )
    assert "rabbitmq-server\t4.2.10" not in proc.stdout
    assert "rabbitmq-server-3.13\t4.2.10" not in proc.stdout


def test_version_override_unknown_line_falls_back_to_base():
    # 4.1.8 不属于已配置的 4.4/4.2/3.13 主线：回退到基础组件 rabbitmq-server 临时镜像
    proc = _run_resolver(
        "--section",
        "middleware",
        "--component",
        "rabbitmq-server",
        "--component",
        "rabbitmq-server-4.2",
        "--component",
        "rabbitmq-server-3.13",
        "--version",
        "4.1.8",
        "--dry-run",
    )
    assert proc.returncode == 0, proc.stderr
    assert proc.stdout.startswith(
        "rabbitmq-server\t4.1.8\t-\trabbitmq-server-generic-unix-4.1.8.tar.xz"
    )
    assert "rabbitmq-server-4.2" not in proc.stdout
    assert "rabbitmq-server-3.13" not in proc.stdout
    assert "基础组件" in proc.stderr


def test_version_override_unknown_line_without_base_rejected():
    # temurin 家族没有基础组件（四个名字互不为前缀），未命中主线只能报错
    proc = _run_resolver(
        "--section",
        "jdk",
        "--component",
        "temurin8",
        "--component",
        "temurin17",
        "--component",
        "temurin21",
        "--component",
        "temurin25",
        "--version",
        "19.0.0",
        "--dry-run",
    )
    assert proc.returncode != 0
    assert "基础组件" in proc.stderr
    assert "19.0.0" in proc.stderr


def test_version_override_single_candidate_crosses_minor():
    # 单候选（alertmanager 0.35.0）直接覆盖到 0.36.0，不要求 major.minor 相同
    proc = _run_resolver(
        "--section",
        "monitoring",
        "--component",
        "alertmanager",
        "--version",
        "0.36.0",
        "--dry-run",
    )
    assert proc.returncode == 0, proc.stderr
    assert (
        "alertmanager\t0.36.0\tamd64\talertmanager-0.36.0.linux-amd64.tar.gz"
        in proc.stdout
    )
    assert (
        "alertmanager\t0.36.0\tarm64\talertmanager-0.36.0.linux-arm64.tar.gz"
        in proc.stdout
    )


def test_version_override_rejects_explicit_files_component():
    # mysql 是显式 files 清单：资产名与版本一一对应，换版本不能沿用旧清单
    proc = _run_resolver(
        "--section",
        "middleware",
        "--component",
        "mysql",
        "--version",
        "8.4.14",
        "--dry-run",
    )
    assert proc.returncode != 0
    assert "files" in proc.stderr


def test_version_override_rejects_fixed_tag(tmp_path):
    cfg = tmp_path / "config.yaml"
    cfg.write_text(
        "middleware:\n"
        "  components:\n"
        "    rabbitmq-server-4.2:\n"
        "      repo: rabbitmq/rabbitmq-server\n"
        "      version: '4.2.9'\n"
        "      tag: 'v4.2.9'\n"
        "      single: true\n"
        "      assets:\n"
        "        default: 'rabbitmq-server-generic-unix-{version}.tar.xz'\n",
        encoding="utf-8",
    )
    proc = subprocess.run(
        [sys.executable, str(RESOLVER), "--config", str(cfg),
         "--section", "middleware", "--component", "rabbitmq-server-4.2",
         "--version", "4.2.10", "--dry-run"],
        text=True,
        capture_output=True,
        cwd=str(REPO_ROOT),
    )
    assert proc.returncode != 0
    assert "占位符" in proc.stderr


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


def test_mysql_md5_table_parses_rows_from_page_fixture():
    # 页面 fixture：多行 <tr>、其中一行有文件名但缺 MD5（后面紧跟另一份资产的哈希）
    html = MYSQL_PAGE_FIXTURE.read_text(encoding="utf-8")
    table = mr.parse_mysql_md5_table(html)
    assert table["mysql-8.4.13-linux-glibc2.28-aarch64.tar.xz"] == "b" * 32
    assert table["mysql-8.4.13-linux-glibc2.28-x86_64.tar.gz"] == "a" * 32
    # 缺 MD5 的行不能跨行借用下一行的哈希
    assert "mysql-8.4.13-linux-glibc2.28-x86_64.tar.xz" not in table


class _FakeResponse:
    def __init__(self, body: bytes):
        self._body = body

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def read(self) -> bytes:
        return self._body


def _http_error(url: str, code: int, retry_after: str | None = None) -> urllib.error.HTTPError:
    headers = email.message.Message()
    if retry_after is not None:
        headers["Retry-After"] = retry_after
    return urllib.error.HTTPError(url, code, "boom", headers, None)


def test_http_retries_5xx_and_honors_retry_after(monkeypatch):
    calls = []

    def fake_urlopen(req, timeout=None):
        calls.append(1)
        if len(calls) == 1:
            raise _http_error(req.full_url, 503, retry_after="0")
        return _FakeResponse(b'{"ok": true}')

    monkeypatch.setattr(mr.urllib.request, "urlopen", fake_urlopen)
    assert mr.http_json("https://api.github.com/repos/x") == {"ok": True}
    assert len(calls) == 2


def test_http_retries_network_error_then_succeeds(monkeypatch):
    monkeypatch.setattr(mr, "HTTP_BACKOFF", 0)
    calls = []

    def fake_urlopen(req, timeout=None):
        calls.append(1)
        if len(calls) == 1:
            raise urllib.error.URLError("connection reset")
        return _FakeResponse(b"hello")

    monkeypatch.setattr(mr.urllib.request, "urlopen", fake_urlopen)
    assert mr.http_text("https://example.com/x") == "hello"


def test_http_gives_up_after_max_attempts(monkeypatch):
    monkeypatch.setattr(mr, "HTTP_BACKOFF", 0)
    calls = []

    def fake_urlopen(req, timeout=None):
        calls.append(1)
        raise _http_error(req.full_url, 502)

    monkeypatch.setattr(mr.urllib.request, "urlopen", fake_urlopen)
    with pytest.raises(urllib.error.HTTPError):
        mr.http_json("https://example.com/x")
    assert len(calls) == mr.HTTP_ATTEMPTS


def test_http_403_without_retry_after_points_to_github_token(monkeypatch):
    def fake_urlopen(req, timeout=None):
        raise _http_error(req.full_url, 403)

    monkeypatch.setattr(mr.urllib.request, "urlopen", fake_urlopen)
    with pytest.raises(SystemExit, match="GITHUB_TOKEN"):
        mr.http_json("https://api.github.com/repos/x")


def test_unknown_catalog_fails_fast(tmp_path):
    cfg = tmp_path / "config.yaml"
    cfg.write_text(
        "monitoring:\n"
        "  components:\n"
        "    broken:\n"
        "      catalog: adoptum\n"
        "      version: '1.0'\n"
        "      single: true\n",
        encoding="utf-8",
    )
    proc = subprocess.run(
        [sys.executable, str(RESOLVER), "--config", str(cfg),
         "--section", "monitoring", "--dry-run"],
        text=True,
        capture_output=True,
        cwd=str(REPO_ROOT),
    )
    assert proc.returncode != 0
    assert "未知 catalog" in proc.stderr
    assert "adoptum" in proc.stderr


MAVEN_COMP = {
    "catalog": "direct",
    "version": "3.9.9",
    "single": True,
    "assets": {"default": "apache-maven-{version}-bin.tar.gz"},
    "urls": {"default": "https://example.com/{version}/apache-maven-{version}-bin.tar.gz"},
    "checksums": {
        "bare": True,
        "algorithm": "sha512",
        "url": "https://example.com/{version}/apache-maven-{version}-bin.tar.gz.sha512",
    },
}


def test_local_direct_bare_reads_sidecar_by_url_basename(tmp_path):
    (tmp_path / "apache-maven-3.9.9-bin.tar.gz.sha512").write_text(
        "AB12 CD34\n", encoding="utf-8"
    )
    entry = mr.build_entry("apache-maven", MAVEN_COMP, "default", None, [], local=str(tmp_path))
    assert entry["url"] == f"{tmp_path}/apache-maven-3.9.9-bin.tar.gz"
    assert entry["expected_hash"] == "ab12cd34"
    assert entry["checksums"] == ""


def test_local_direct_bare_without_sidecar_leaves_hash_empty(tmp_path):
    entry = mr.build_entry("apache-maven", MAVEN_COMP, "default", None, [], local=str(tmp_path))
    assert entry["expected_hash"] == ""


def test_local_sonatype_reads_sidecar(tmp_path):
    comp = {
        "catalog": "sonatype",
        "version": "3.98.1-01",
        "assets": {"amd64": "nexus-{version}-linux-x86_64.tar.gz"},
        "url": "https://example.com/nexus/3/{asset}",
        "checksums": {"url": "https://example.com/nexus/3/{asset}.sha256"},
    }
    (tmp_path / "nexus-3.98.1-01-linux-x86_64.tar.gz.sha256").write_text(
        "abcd\n", encoding="utf-8"
    )
    entry = mr.build_entry("nexus", comp, "amd64", None, [], local=str(tmp_path))
    assert entry["expected_hash"] == "abcd"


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
