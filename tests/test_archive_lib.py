"""scripts/lib/archive.sh 的行为测试：拦住 HTML 错误页，保留可续传的残片。"""
import gzip
import subprocess
import zipfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
ARCHIVE_LIB = REPO_ROOT / "scripts" / "lib" / "archive.sh"


def run_lib(snippet):
    return subprocess.run(
        ["bash", "-c", f'set -euo pipefail\nsource "{ARCHIVE_LIB}"\n{snippet}'],
        capture_output=True,
        text=True,
    )


def test_valid_gzip_and_zip_pass_integrity(tmp_path):
    gz = tmp_path / "good.tar.gz"
    gz.write_bytes(gzip.compress(b"hello"))
    zipped = tmp_path / "good.zip"
    with zipfile.ZipFile(zipped, "w") as zf:
        zf.writestr("hello.txt", "hello")
    assert run_lib(f'check_archive_integrity "{gz}"').returncode == 0
    assert run_lib(f'check_archive_integrity "{zipped}"').returncode == 0


def test_html_error_page_fails_integrity_and_header(tmp_path):
    fake = tmp_path / "error.tar.gz"
    fake.write_text("<!DOCTYPE html><html><body>error</body></html>")
    assert run_lib(f'check_archive_integrity "{fake}"').returncode != 0
    assert run_lib(f'archive_header_ok "{fake}"').returncode != 0


def test_truncated_archive_keeps_header_but_fails_integrity(tmp_path):
    truncated = tmp_path / "partial.tar.gz"
    truncated.write_bytes(gzip.compress(b"hello" * 1024)[:20])
    assert run_lib(f'archive_header_ok "{truncated}"').returncode == 0
    assert run_lib(f'check_archive_integrity "{truncated}"').returncode != 0


def test_unknown_or_no_extension_is_not_an_archive(tmp_path):
    binary = tmp_path / "adapter-linux-amd64"
    binary.write_bytes(b"\x7fELF")
    result = run_lib(f'kind=$(archive_kind "{binary}"); [ -z "$kind" ]')
    assert result.returncode == 0


def test_rpm_header_detection(tmp_path):
    rpm = tmp_path / "pkg.aarch64.rpm"
    rpm.write_bytes(b"\xed\xab\xee\xdb" + b"\0" * 100)
    assert run_lib(f'kind=$(archive_kind "{rpm}"); [ "$kind" = "rpm" ]').returncode == 0
    assert run_lib(f'archive_header_ok "{rpm}"').returncode == 0
    html = tmp_path / "error.rpm"
    html.write_text("<!DOCTYPE html>")
    assert run_lib(f'archive_header_ok "{html}"').returncode != 0
