#!/usr/bin/env bash
# 公共构建函数。由 scripts/<pkg>.sh source，不直接执行。
#
# 所需环境变量（workflow 通过 --env-file 注入）：
#   TARGET_OS        el7 | el8 | el9 | el10
#   BUILD_SOURCE_DIR 源码目录（默认 /data/src）
#   OUTPUT_DIR       产物输出目录（挂载回宿主机）

set -euo pipefail

# shellcheck source=lib/archive.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/archive.sh"
# shellcheck source=lib/el7.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/el7.sh"

log() { printf '[build] %s\n' "$*" >&2; }
die() { printf '[build] ERROR: %s\n' "$*" >&2; exit 1; }

nproc_jobs() { getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2; }

# dnf 元数据偶发从镜像站拿到空文件（"repomd.xml parser error: Document is empty"），
# 重试并清掉元数据缓存，迫使重新选镜像。
dnf_retry() {
  local attempt=1
  until dnf -y -q --setopt=retries=5 --setopt=timeout=60 "$@"; do
    if [ "$attempt" -ge 3 ]; then
      return 1
    fi
    log "dnf 失败，清理元数据后重试（第 ${attempt} 次）"
    dnf clean metadata >/dev/null 2>&1 || true
    sleep 5
    attempt=$((attempt + 1))
  done
}

# 在临时 rpmdb 里核对 key 短 ID，防止镜像站给出伪造 key；通过后再导入系统 rpmdb。
el7_import_key() {
  local key="$1" id="$2" keydb
  keydb=$(mktemp -d)
  rpm --dbpath "$keydb" --initdb
  rpm --dbpath "$keydb" --import "$key" >/dev/null 2>&1 \
    || die "无法导入 GPG key: ${key}"
  rpm --dbpath "$keydb" -q "gpg-pubkey-${id}-*" >/dev/null 2>&1 \
    || die "GPG key 短 ID 不符（期望 ${id}）: ${key}"
  rm -rf "$keydb"
  rpm --import "$key"
}

# 配置 yum/dnf 源。el7 官方源已下线，重写为 vault；el8+ 启用 CRB/PowerTools。
configure_repos() {
  case "${TARGET_OS:?}" in
    el7)
      # x86_64 在 /centos/7.9.2009 下，aarch64 在 /altarch/7.9.2009 下
      local vault="${EL7_VAULT_BASE:-https://vault.centos.org}" base arch gpgkey
      local key=/etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-7
      arch=$(uname -m)
      if [ "$arch" = "aarch64" ]; then
        base="${vault}/altarch/7.9.2009"
      else
        base="${vault}/centos/7.9.2009"
      fi
      # vault 的包仍带 CentOS-7 官方 key 的签名；镜像自带 key 缺失时从同一 base 补下载
      if [ ! -s "$key" ]; then
        curl -fsSL --retry 3 -o "$key" "${base}/os/${arch}/RPM-GPG-KEY-CentOS-7" \
          || die "下载 CentOS 7 GPG key 失败: ${base}/os/${arch}/RPM-GPG-KEY-CentOS-7"
      fi
      el7_import_key "$key" f4a80eb5
      gpgkey="file://${key}"
      # aarch64 的包由 AltArch SIG 的 AArch64 key（305d49d6）签名，官方 aarch64
      # repo 也同时配置两个 gpgkey；该 key 不在 vault 的 repo 目录里，由镜像自带的
      # centos-release 包提供
      if [ "$arch" = "aarch64" ]; then
        local alt_key=/etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-7-aarch64
        [ -s "$alt_key" ] || die "缺少 AltArch AArch64 GPG key: ${alt_key}"
        el7_import_key "$alt_key" 305d49d6
        gpgkey="${gpgkey} file://${alt_key}"
      fi
      rm -f /etc/yum.repos.d/CentOS-*.repo
      cat > /etc/yum.repos.d/CentOS-Vault.repo <<REPO
[base]
name=CentOS-7 Vault - Base
baseurl=${base}/os/\$basearch/
gpgcheck=1
gpgkey=${gpgkey}
enabled=1

[updates]
name=CentOS-7 Vault - Updates
baseurl=${base}/updates/\$basearch/
gpgcheck=1
gpgkey=${gpgkey}
enabled=1

[extras]
name=CentOS-7 Vault - Extras
baseurl=${base}/extras/\$basearch/
gpgcheck=1
gpgkey=${gpgkey}
enabled=1
REPO
      ;;
    el8)
      dnf_retry install dnf-plugins-core >/dev/null
      dnf config-manager --set-enabled powertools >/dev/null 2>&1 \
        || dnf config-manager --set-enabled PowerTools >/dev/null 2>&1 || true
      ;;
    el9 | el10)
      dnf_retry install dnf-plugins-core >/dev/null
      dnf config-manager --set-enabled crb >/dev/null 2>&1 || true
      ;;
    *)
      die "不支持的目标档位: ${TARGET_OS}"
      ;;
  esac
}

install_packages() {
  log "安装系统依赖: $*"
  if [ "${TARGET_OS}" = "el7" ]; then
    yum install -y -q "$@"
  else
    dnf_retry install "$@"
  fi
}

# el8+ 镜像自带 curl-minimal，与完整 curl 包冲突；只在缺失时补装。
ensure_curl() {
  command -v curl >/dev/null 2>&1 && return 0
  if [ "${TARGET_OS}" = "el7" ]; then
    yum install -y -q curl
  else
    dnf_retry install curl-minimal || dnf_retry install curl
  fi
}

# fetch_source <url> <dest> <显示名>
# 下载后仅做压缩包完整性检查，不校验哈希；整体重试 3 次。
fetch_source() {
  local url="$1" dest="$2" name="$3" attempt
  for attempt in 1 2 3; do
    log "下载 ${name}: ${url}（第 ${attempt}/3 次）"
    if curl -fSL --retry 3 --connect-timeout 20 --max-time 900 -o "$dest" "$url"; then
      if check_archive_integrity "$dest"; then
        log "${name} 完整性自检通过"
        return 0
      fi
      log "${name} 内容不是有效压缩包（上游可能返回错误页），重试"
    fi
    rm -f "$dest"
    sleep 5
  done
  die "${name} 连续 3 次下载失败或完整性自检不通过: ${url}"
}

# extract_source <archive> <destdir>
extract_source() {
  local archive="$1" dest="$2"
  tar -xf "$archive" -C "$dest"
}

# verify_static_embed <bin> <name> [extra_regex]
# 校验二进制未动态依赖本应静态植入的库。判定依据是 readelf 的 NEEDED 项。
# extra_regex：调用方额外的库名正则片段（追加到默认的被禁库列表）。
verify_static_embed() {
  local bin="$1" name="$2" extra="${3:-}" needed pattern
  # readelf 自身失败（文件缺失/不是 ELF）必须显式失败：吞掉 stderr 再 grep
  # 空输出会得到「无 NEEDED、校验通过」，把缺产物放行到打包
  needed=$(readelf -d "$bin") || die "${name} 二进制不存在或无法读取: ${bin}"
  needed=$(printf '%s\n' "$needed" | grep -E '\(NEEDED\)' || true)
  pattern='lib(ssl|crypto|pcre2?(-[0-9]+)?|z|crypt)\.so'
  if [ -n "$extra" ]; then
    pattern="lib(ssl|crypto|pcre2?(-[0-9]+)?|z|crypt|${extra})\.so"
  fi
  if printf '%s\n' "$needed" | grep -E "$pattern" >/dev/null; then
    printf '%s\n' "$needed" >&2
    die "${name} 仍动态依赖应静态植入的库"
  fi
  log "${name} 静态植入校验通过"
}

glibc_tag() {
  local out v
  out=$(ldd --version 2>&1 || true)
  # 用 awk 一次读完输入，避免 head/grep -q 提前退出在 pipefail 下触发 SIGPIPE
  v=$(printf '%s\n' "$out" \
    | awk 'match($0, /[0-9]+\.[0-9]+/) { print substr($0, RSTART, RLENGTH); exit }')
  [ -n "$v" ] || die "无法从 ldd --version 解析 glibc 版本: ${out}"
  printf 'glibc%s' "$v"
}

# package_install_dir <安装前缀> <输出目录> [归档基目录]
# 传入归档基目录（仓库内各构建脚本统一传 /data）后剥离该层，归档条目为 <pkg>/...，
# 需解压到该基目录下落回原前缀；不传则 tar -C / 保留绝对路径结构。
package_install_dir() {
  local prefix="$1" outdir="$2" base="${3:-/}" file tag arch rel
  tag=$(glibc_tag)
  arch=$(uname -m)
  file="${PKG}-${PKG_VERSION}-linux-${tag}-${arch}.tar.gz"

  base="${base%/}"
  [ -n "$base" ] || base=/
  if [ "$base" = / ]; then
    rel="${prefix#/}"
  else
    case "$prefix" in
      "$base"/*) rel="${prefix#"$base"/}" ;;
      *) die "安装前缀 ${prefix} 不在归档基目录 ${base} 下" ;;
    esac
  fi

  # 上游源码包自带的属主会经 tar 解压、cp -a 带进安装树，目标机以 root 解压时原样还原
  chown -R root:root "$prefix"

  # 可复现打包：固定属主与时间戳（SOURCE_DATE_EPOCH，默认 0），条目按名排序。
  # --sort=name 需要 tar >= 1.28；el7 是 1.26，探测失败时退回文件系统顺序。
  local epoch="${SOURCE_DATE_EPOCH:-0}"
  local tar_opts=(--owner=0 --group=0 --numeric-owner --mtime="@${epoch}")
  if tar --sort=name -cf /dev/null --files-from /dev/null 2>/dev/null; then
    tar_opts+=(--sort=name)
  else
    log "tar 不支持 --sort=name（< 1.28），条目顺序不可控"
  fi

  mkdir -p "$outdir"
  tar "${tar_opts[@]}" -czf "$outdir/$file" -C "$base" "$rel"
  (cd "$outdir" && sha256sum "$file" > "$file.sha256")

  cat > "$outdir/manifest.env" <<EOF
ARTIFACT_FILE=$file
ARTIFACT_SHA256=$(cut -d' ' -f1 "$outdir/$file.sha256")
GLIBC_TAG=$tag
ARCH_NAME=$arch
EOF
  log "产物: ${file}"
}
