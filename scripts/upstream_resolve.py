#!/usr/bin/env python3
"""把 config.yaml 的 upstream 段解析成待镜像文件清单。

输出 JSON：{"files": [{"component", "version", "arch", "tier", "filename", "url", "transform"}], "count": N}
tier 为空字符串表示该组件不分 glibc 档；transform 为空表示原样镜像，非空表示下载源文件后
由 upstream-percona.sh 调用对应转换器重打包（如 XtraBackup arm64 的 aarch64 RPM -> tarball）。

--component 可重复；--version 覆盖版本：单候选直接覆盖，多候选（如
percona-xtrabackup 与 percona-xtrabackup-8.0）按 major.minor 收窄，未命中
任何已配置主线时回退到基础组件临时镜像（不跟踪）。
"""
from __future__ import annotations

import argparse
import json
import posixpath
import re
import sys

import yaml


def major_minor(version: str) -> str:
    """8.4.10-10 -> 8.4；Percona 目录按大版本线分层。"""
    parts = version.split(".")
    if len(parts) < 2:
        raise ValueError(f"版本号需要形如 8.4.10-10，实际为 {version}")
    return f"{parts[0]}.{parts[1]}"


def version_key(version: str) -> tuple[int, ...]:
    """粗粒度版本比较键：8.0.35-31 -> (8, 0, 35, 31)，用于 repack.min_version。"""
    nums = tuple(int(x) for x in re.findall(r"\d+", version))
    if not nums:
        raise ValueError(f"无法比较版本号: {version}")
    return nums


def tiers_for(comp: dict, version: str, default_tiers: list[str]) -> list[str]:
    # tiers 显式写（哪怕是空列表）就完全接管，否则用全局默认 + extra_glibc_tiers
    if "tiers" in comp:
        base = list(comp["tiers"] or [])
    else:
        base = list(default_tiers)
    if "tiers" not in comp or comp["tiers"]:
        for tier in comp.get("extra_glibc_tiers", []) or []:
            if tier not in base:
                base.append(tier)
    return base


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", default="config.yaml")
    parser.add_argument(
        "--component", action="append", default=[], help="只解析某些组件，可多次；留空则全部"
    )
    parser.add_argument(
        "--version",
        default="",
        help="覆盖版本：单候选直接覆盖；多候选取同 major.minor 主线，未命中主线回退基础组件",
    )
    parser.add_argument(
        "--dry-run", action="store_true", help="输出人类可读清单而非 JSON"
    )
    parser.add_argument(
        "--tsv", action="store_true", help="输出 component\\tversion\\ttier\\turl\\tfilename 行"
    )
    args = parser.parse_args()

    with open(args.config, encoding="utf-8") as fh:
        cfg = yaml.safe_load(fh)

    upstream = cfg.get("upstream") or {}
    components = upstream.get("components") or {}
    if not components:
        print(json.dumps({"files": [], "count": 0}))
        return 0

    if args.component:
        unknown = [c for c in args.component if c not in components]
        if unknown:
            print(
                f"未知组件: {', '.join(unknown)}（可选: {', '.join(components)}）",
                file=sys.stderr,
            )
            return 2
        names = args.component
    else:
        names = list(components)

    # --version 覆盖：单候选直接覆盖（跨 minor 升级也算同一组件）；多候选视为
    # 多主线软件，按 major.minor 收窄；版本不属于任何已配置主线时回退到基础组件
    # 临时镜像（不进 config 台账，长期跟踪仍需新增组件）
    if args.version:
        try:
            target_line = major_minor(args.version)
        except ValueError:
            raise SystemExit(
                f"--version {args.version!r} 需要形如 8.4.13 或 9.7.2-2 的版本号"
            ) from None
        if len(names) > 1:
            def configured_lines() -> str:
                return ", ".join(
                    f"{n}={','.join(str(v) for v in components[n]['versions'])}"
                    for n in names
                )

            matched = [
                n
                for n in names
                if target_line
                in {major_minor(str(v)) for v in components[n]["versions"]}
            ]
            if not matched:
                base = [
                    n
                    for n in names
                    if all(o == n or o.startswith(n + "-") for o in names)
                ]
                if len(base) != 1:
                    raise SystemExit(
                        f"--version {args.version} 不属于任何已配置主线，"
                        f"候选里也没有唯一的基础组件可回退"
                        f"（候选: {configured_lines()}）；"
                        "新增维护线请先在 config.yaml 添加组件"
                    )
                print(
                    f"提示: {args.version} 不属于任何已配置主线，按基础组件 {base[0]} "
                    "临时镜像（不进 config 台账；长期使用请新增组件）",
                    file=sys.stderr,
                )
                matched = base
            elif len(matched) > 1:
                raise SystemExit(
                    f"--version {args.version} 命中多条主线"
                    f"（候选: {configured_lines()}），无法确定目标组件"
                )
            names = matched

    default_tiers = [str(t) for t in upstream.get("glibc_tiers", [])]

    files = []
    for name in names:
        comp = components[name]
        versions = [args.version] if args.version else [str(v) for v in comp["versions"]]

        tiers = tiers_for(comp, "", default_tiers)
        for version in versions:
            mm = major_minor(version)
            # 不分档的组件只产出一条，tier 留空
            for tier in tiers or [""]:
                url = comp["url"].format(version=version, major_minor=mm, tier=tier)
                files.append(
                    {
                        "component": name,
                        "version": version,
                        "arch": comp.get("arch", "amd64"),
                        "tier": tier,
                        "filename": posixpath.basename(url),
                        "url": url,
                        "transform": "",
                    }
                )

            # 非原件重打包产物：上游只有 RPM 等别的形态，下载后转换成 tarball 再镜像。
            # repack.tiers 是 {目标 glibc 档位: RPM 的 EL 版本} 映射。
            for repack in comp.get("repack") or []:
                min_version = repack.get("min_version")
                if min_version and version_key(version) < version_key(str(min_version)):
                    continue
                rtiers = repack.get("tiers") or {}
                if not rtiers:
                    raise SystemExit(f"{name} 的 repack 缺少 tiers 映射")
                for tier, el in rtiers.items():
                    tier = str(tier)
                    el = str(el)
                    fmt = {
                        "version": version,
                        "major_minor": mm,
                        "major_minor_nodot": mm.replace(".", ""),
                        "tier": tier,
                        "el": el,
                    }
                    url = repack["url"].format(**fmt)
                    filename = repack["filename"].format(**fmt)
                    files.append(
                        {
                            "component": name,
                            "version": version,
                            "arch": repack.get("arch", "arm64"),
                            "tier": tier,
                            "filename": filename,
                            "url": url,
                            "transform": repack["transform"],
                        }
                    )

    if args.tsv:
        for f in files:
            # tier/transform 为空时输出 "-"：连续制表符会被 bash read 折叠，字段会左移
            print(
                "\t".join(
                    [
                        f["component"],
                        f["version"],
                        f["arch"],
                        f["tier"] or "-",
                        f["url"],
                        f["filename"],
                        f["transform"] or "-",
                    ]
                )
            )
        return 0

    if args.dry_run:
        for f in files:
            print(
                f"{f['component']}\t{f['version']}\t{f['arch']}\t"
                f"{f['tier'] or '-'}\t{f['filename']}"
            )
            print(f"  {f['url']}")
        print(f"共 {len(files)} 个文件", file=sys.stderr)
        return 0

    print(json.dumps({"files": files, "count": len(files)}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
