#!/usr/bin/env bash
# OSS 凭据、远程哈希与下载辅助。由 scripts/mirror.sh、scripts/upstream-percona.sh
# 与 _build.yml 的上传步骤 source。
# oss_init/oss_remote_sha/oss_download 依赖调用方定义的 log/die；
# oss_init 负责解析 OSSUTIL 并设置全局 oss_auth。

# oss_region <endpoint>：ossutil v2 的 V4 签名必须带 region；
# 优先 OSS_REGION，未配置时从 endpoint 推导（oss-cn-hangzhou.aliyuncs.com -> cn-hangzhou）
oss_region() {
  local region="${OSS_REGION:-}"
  if [ -z "$region" ]; then
    region="${1#oss-}"
    region="${region%%.*}"
  fi
  printf '%s\n' "$region"
}

# oss_init：解析 OSSUTIL、校验 bucket/endpoint，构造全局 oss_auth；
# 无 AK/SK 时退回 ossutil 自身配置文件。
oss_init() {
  OSSUTIL="${OSSUTIL:-$(command -v ossutil || true)}"
  [ -n "$OSSUTIL" ] && [ -x "$OSSUTIL" ] || die "找不到 ossutil（设置 OSSUTIL 或放进 PATH）"
  : "${OSS_BUCKET:?缺少 OSS_BUCKET}"
  : "${OSS_ENDPOINT:?缺少 OSS_ENDPOINT}"

  if [ -n "${OSS_ACCESS_KEY_ID:-}" ] && [ -n "${OSS_ACCESS_KEY_SECRET:-}" ]; then
    oss_auth=(-e "$OSS_ENDPOINT" --region "$(oss_region "$OSS_ENDPOINT")" \
      -i "$OSS_ACCESS_KEY_ID" -k "$OSS_ACCESS_KEY_SECRET")
  else
    oss_auth=(-e "$OSS_ENDPOINT")
    log "未提供 AK/SK 环境变量，使用 ossutil 自身配置"
  fi
}

# oss_remote_sha <key>：读 OSS 上的 .sha256 侧车，返回记录的哈希；没有则输出空
oss_remote_sha() {
  local key="$1" tmp
  tmp=$(mktemp)
  if "$OSSUTIL" cp -f "$key.sha256" "$tmp" "${oss_auth[@]}" >/dev/null 2>&1; then
    cut -d' ' -f1 "$tmp" | head -n1
  fi
  rm -f "$tmp"
}

# oss_download <url> <dest>：上游曾出现只给低速不给断开的情况，用低速阈值兜底；
# 不用 --max-time（大文件慢在带宽而非卡死），断点续传支持重试
oss_download() {
  local url="$1" dest="$2"
  log "下载: ${dest##*/}"
  curl -fSL --retry 5 --retry-delay 10 --connect-timeout 30 \
    --speed-limit 10240 --speed-time 60 --continue-at - \
    -o "$dest" "$url"
}
