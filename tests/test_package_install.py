"""package_install_dir 的可复现打包：内容相同、mtime 与写入顺序不同的树，
在相同 SOURCE_DATE_EPOCH 下必须产出逐字节相同的 tar.gz。"""
import os
import subprocess
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
COMMON_SH = REPO_ROOT / "scripts" / "common.sh"

CONTENTS = {"bin/tool": "#!/bin/sh\necho hi\n", "README": "hello\n"}


def build_tree(work: Path, times: dict[str, int], order: list[str]) -> Path:
    pkg = work / "demo"
    pkg.mkdir(parents=True)
    for rel in order:
        path = pkg / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(CONTENTS[rel], encoding="utf-8")
    for rel, stamp in times.items():
        os.utime(pkg / rel, (stamp, stamp))
    return pkg


def pack(prefix: Path, outdir: Path, epoch: int) -> subprocess.CompletedProcess:
    snippet = f"""
set -euo pipefail
source "{COMMON_SH}"
chown() {{ :; }}
PKG=demo PKG_VERSION=1.0 package_install_dir "{prefix}" "{outdir}" "{prefix.parent}"
"""
    env = dict(os.environ, SOURCE_DATE_EPOCH=str(epoch))
    return subprocess.run(
        ["bash", "-c", snippet], capture_output=True, text=True, env=env
    )


def test_package_install_is_reproducible(tmp_path):
    # 两棵树的文件时间与创建顺序都不同，但内容一致
    tree_a = build_tree(
        tmp_path / "a",
        {"bin/tool": 1_000_000_000, "README": 1_100_000_000},
        ["bin/tool", "README"],
    )
    tree_b = build_tree(
        tmp_path / "b",
        {"bin/tool": 1_600_000_000, "README": 1_500_000_000},
        ["README", "bin/tool"],
    )
    out_a = tmp_path / "out-a"
    out_b = tmp_path / "out-b"
    for prefix, out in ((tree_a, out_a), (tree_b, out_b)):
        proc = pack(prefix, out, epoch=1_700_000_000)
        assert proc.returncode == 0, proc.stderr

    artifact_a = next(out_a.glob("*.tar.gz"))
    artifact_b = next(out_b.glob("*.tar.gz"))
    assert artifact_a.name == artifact_b.name
    assert artifact_a.read_bytes() == artifact_b.read_bytes()


def test_source_date_epoch_changes_archive_bytes(tmp_path):
    tree = build_tree(
        tmp_path / "c", {"bin/tool": 1_000_000_000, "README": 1_100_000_000},
        ["bin/tool", "README"],
    )
    out_1 = tmp_path / "out-1"
    out_2 = tmp_path / "out-2"
    assert pack(tree, out_1, epoch=1_700_000_000).returncode == 0
    assert pack(tree, out_2, epoch=1_800_000_000).returncode == 0
    assert next(out_1.glob("*.tar.gz")).read_bytes() != next(out_2.glob("*.tar.gz")).read_bytes()
