#!/usr/bin/env bash
# 把 Percona 官网的二进制 tarball 原样镜像到 OSS。
#
# 与 scripts/<pkg>.sh 的区别：这里不编译、不改名，只做「下载 + 上传 + 记录哈希」。
# 例外：XtraBackup arm64 上游只发 aarch64 RPM，由 transforms/xtrabackup_tarball.py
# 重打包成与 x86_64 minimal tarball 同形态后上传（产物是派生包，不是上游原件）。
# 本地与 CI 共用：凭证走环境变量，缺失时回落到 ossutil 自身的配置文件。
#
# 用法：
#   scripts/upstream-percona.sh                    # 全部组件、全部版本
#   scripts/upstream-percona.sh --component percona-xtrabackup
#   scripts/upstream-percona.sh --component percona-xtrabackup --component percona-xtrabackup-8.0
#   scripts/upstream-percona.sh --version 9.7.2-2  # 需同时给 --component；
#                                                  # 多候选取同 major.minor 主线，
#                                                  # 未命中主线回退基础组件（不跟踪）
#   scripts/upstream-percona.sh --dry-run          # 只列出将要处理的文件
#   FORCE=true scripts/upstream-percona.sh         # 覆盖 OSS 上已存在的文件
#
# 环境变量：
#   OSS_BUCKET / OSS_ENDPOINT / OSS_REGION / OSS_ACCESS_KEY_ID / OSS_ACCESS_KEY_SECRET
#   OSSUTIL         ossutil 可执行文件路径（默认从 PATH 里找 ossutil）
#   DOWNLOAD_DIR    下载缓存目录（默认 ./out/upstream）
#   FORCE           true 时覆盖 OSS 上已存在的文件
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)

# shellcheck source=lib/archive.sh
. "$SCRIPT_DIR/lib/archive.sh"
# shellcheck source=lib/oss.sh
. "$SCRIPT_DIR/lib/oss.sh"

log() { printf '[upstream] %s\n' "$*" >&2; }
die() { printf '[upstream] ERROR: %s\n' "$*" >&2; exit 1; }

components=()
version=""
dry_run="false"

while [ $# -gt 0 ]; do
  case "$1" in
    --component) components+=("${2:?--component 需要值}"); shift 2 ;;
    --version) version="${2:?--version 需要值}"; shift 2 ;;
    --config) config_file="${2:?--config 需要值}"; shift 2 ;;
    --dry-run) dry_run="true"; shift ;;
    -h | --help) sed -n '2,21p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "未知参数: $1" ;;
  esac
done
config_file="${config_file:-$REPO_ROOT/config.yaml}"

[ -f "$config_file" ] || die "找不到配置文件: $config_file"

# --version 只能配合 --component：全局覆盖会把同一版本号套到所有组件上
if [ -n "$version" ] && [ "${#components[@]}" -eq 0 ]; then
  die "--version 必须与 --component 一起使用"
fi

python_bin="${PYTHON:-python3}"
command -v "$python_bin" >/dev/null 2>&1 || die "缺少 python3（解析 config.yaml 用）"

resolve_args=(--config "$config_file")
for comp in "${components[@]}"; do resolve_args+=(--component "$comp"); done
if [ -n "$version" ]; then resolve_args+=(--version "$version"); fi

if [ "$dry_run" = "true" ]; then
  # dry-run 只用 python 回显，不要求 jq / curl / ossutil
  exec "$python_bin" "$SCRIPT_DIR/upstream_resolve.py" "${resolve_args[@]}" --dry-run
fi

resolved=$("$python_bin" "$SCRIPT_DIR/upstream_resolve.py" "${resolve_args[@]}" --tsv)
count=$(printf '%s\n' "$resolved" | grep -c . || true)
[ "$count" -gt 0 ] || die "没有解析出任何待镜像文件（检查 upstream.components 配置）"
log "解析出 ${count} 个文件"

# ---------- 依赖 ----------
command -v curl >/dev/null 2>&1 || die "缺少 curl"
command -v sha256sum >/dev/null 2>&1 || die "缺少 sha256sum"

oss_auth=()
oss_init

oss_prefix=$("$python_bin" -c 'import sys,yaml; c=yaml.safe_load(open(sys.argv[1])); print((c.get("upstream") or {}).get("prefix") or (c.get("oss") or {}).get("prefix") or "linux")' "$config_file")

download_dir="${DOWNLOAD_DIR:-$REPO_ROOT/out/upstream}"
mkdir -p "$download_dir"

# ---------- 单文件处理 ----------
# 上游不提供校验文件（.sha256 会 302 回下载落地页），所以哈希只能自算，
# 首次上传后用 OSS 上的 .sha256 做重跑比对。
sha_of() { sha256sum "$1" | cut -d' ' -f1; }

sync_one() {
  local filename="$1" url="$2" transform="${3:-}"
  [ "$transform" = "-" ] && transform=""
  local key="oss://${OSS_BUCKET}/${oss_prefix}/${filename}"
  local dest="$download_dir/$filename"
  local status_file="$download_dir/.status-${filename}"
  rm -f "$status_file"

  if "$OSSUTIL" stat "$key" "${oss_auth[@]}" >/dev/null 2>&1 && [ "${FORCE:-false}" != "true" ]; then
    log "跳过（OSS 已存在）: $filename"
    printf 'skip|%s|%s||已存在\n' "$filename" "$key" > "$status_file"
    return 0
  fi

  local note="自算，上游未提供官方校验文件"
  case "$transform" in
    "")
      if [ -s "$dest" ] && ! archive_header_ok "$dest"; then
        log "丢弃内容不符的未完成下载（上游可能返回了错误页）: $filename"
        rm -f "$dest"
      fi
      oss_download "$url" "$dest" || return 1
      [ -s "$dest" ] || { log "下载结果为空: $filename"; return 1; }
      check_archive_integrity "$dest" || {
        log "归档完整性自检失败（上游可能返回了错误页）: $filename"
        rm -f "$dest"
        return 1
      }
      ;;
    xtrabackup-tarball)
      local source_filename="${url##*/}" src="$download_dir/${url##*/}"
      if [ -s "$src" ] && ! archive_header_ok "$src"; then
        log "丢弃内容不符的未完成下载（上游可能返回了错误页）: $source_filename"
        rm -f "$src"
      fi
      if [ ! -s "$src" ]; then
        oss_download "$url" "$src" || return 1
      else
        log "复用已下载源文件: $source_filename"
      fi
      [ -s "$src" ] || { log "下载结果为空: $source_filename"; return 1; }
      check_archive_integrity "$src" || {
        log "源 RPM 完整性自检失败（上游可能返回了错误页）: $source_filename"
        rm -f "$src"
        return 1
      }
      local tmpdir
      tmpdir=$(mktemp -d "$download_dir/.repack.XXXXXX")
      log "重打包: ${source_filename} -> ${filename}"
      if ! "$python_bin" "$SCRIPT_DIR/transforms/xtrabackup_tarball.py" "$src" "$tmpdir/$filename"; then
        log "重打包失败: ${source_filename}"
        rm -rf "$tmpdir" "$src"
        return 1
      fi
      check_archive_integrity "$tmpdir/$filename" || {
        log "重打包产物完整性自检失败: ${filename}"
        rm -rf "$tmpdir"
        return 1
      }
      mv -f "$tmpdir/$filename" "$dest"
      rm -rf "$tmpdir"
      note="由官方 aarch64 RPM 重打包为 x86_64 minimal 同形态，自算 sha256"
      ;;
    *)
      log "未知转换类型: ${transform}"
      return 1
      ;;
  esac

  local sha
  sha=$(sha_of "$dest")

  # 已有远端哈希且不一致：上游可能重打包过，报警但不阻断（FORCE 时本就预期覆盖）
  local prev
  prev=$(oss_remote_sha "$key")
  if [ -n "$prev" ] && [ "$prev" != "$sha" ]; then
    log "警告: ${filename} 哈希与 OSS 记录不一致（远端 ${prev} / 本次 ${sha}）"
  fi

  printf '%s  %s\n' "$sha" "$filename" > "$dest.sha256"

  log "上传: ${filename}"
  # 不重定向：ossutil 原生进度直接进日志；汇总走状态文件，不捕获函数 stdout
  "$OSSUTIL" cp -f "$dest" "$key" "${oss_auth[@]}" || return 1
  "$OSSUTIL" cp -f "$dest.sha256" "$key.sha256" "${oss_auth[@]}" || return 1
  rm -f "$dest" "$dest.sha256"
  [ "$transform" = "xtrabackup-tarball" ] && rm -f "$download_dir/${url##*/}"

  log "已上传: $key (sha256 ${sha})"
  printf 'ok|%s|%s|%s|%s\n' "$filename" "$key" "$sha" "$note" > "$status_file"
}

# ---------- 主循环 ----------
failures=0
results=()

while IFS=$'\t' read -r comp ver arch tier url filename transform; do
  [ "$arch" = "-" ] && arch=""
  [ "$tier" = "-" ] && tier=""
  [ "$transform" = "-" ] && transform=""
  log "---- ${comp} ${ver} ${arch:-无架构} ${tier:-无档位}${transform:+ [${transform}]} ----"
  status_file="$download_dir/.status-${filename}"
  if sync_one "$filename" "$url" "$transform"; then
    results+=("$(cat "$status_file")")
    rm -f "$status_file"
  else
    failures=$((failures + 1))
    results+=("fail|$filename|oss://${OSS_BUCKET}/${oss_prefix}/${filename}||失败")
    log "失败: $filename"
  fi
done < <(printf '%s\n' "$resolved")

log "完成：成功 $((count - failures)) / 总计 ${count}"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "## Percona 上游镜像"
    echo ""
    echo "| 状态 | 文件 | OSS 路径 | sha256 |"
    echo "|---|---|---|---|"
    for line in "${results[@]}"; do
      IFS='|' read -r st file key sha _ <<<"$line"
      [ -n "$sha" ] || sha="—"
      # 单元格里的 | 会截断表格列（代码 span 内也生效），按 GFM 规则转义
      file=${file//|/\\|}
      key=${key//|/\\|}
      printf '| %s | `%s` | `%s` | `%s` |\n' "$st" "$file" "$key" "$sha"
    done
    echo ""
    echo "> sha256 由本脚本首次下载后自算并上传为同名 \`.sha256\`；Percona 不提供独立校验文件。arm64 XtraBackup tarball 由官方 aarch64 RPM 重打包生成。"
  } >> "$GITHUB_STEP_SUMMARY"
fi

if [ "$failures" -gt 0 ]; then
  die "${failures} 个文件失败"
fi
