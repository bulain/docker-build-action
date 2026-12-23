#!/usr/bin/env bash
# 归档完整性检查与下载残片判定。由 scripts/common.sh、scripts/mirror.sh、
# scripts/upstream-percona.sh source；不定义 log/die，输出与失败处理由调用方决定。

# archive_kind <file>：按扩展名判定归档类型（gz / xz / zip），无法识别输出空串。
archive_kind() {
  case "$1" in
    *.tar.gz|*.tgz|*.gz) printf 'gz' ;;
    *.tar.xz|*.txz|*.xz) printf 'xz' ;;
    *.zip|*.jar) printf 'zip' ;;
    *.rpm) printf 'rpm' ;;
    *) printf '' ;;
  esac
}

# check_archive_integrity <file>：整包完整性测试，未知类型视为通过。
# zip/jar 优先用 unzip，缺省回退 python3 的 zipfile。
check_archive_integrity() {
  local file="$1" kind
  kind=$(archive_kind "$file")
  case "$kind" in
    gz) gzip -t "$file" >/dev/null 2>&1 ;;
    xz) xz -t "$file" >/dev/null 2>&1 ;;
    zip)
      if command -v unzip >/dev/null 2>&1; then
        unzip -tqq "$file" >/dev/null 2>&1
      elif command -v python3 >/dev/null 2>&1; then
        python3 -m zipfile -t "$file" >/dev/null 2>&1
      else
        return 0
      fi
      ;;
    rpm)
      if command -v rpm >/dev/null 2>&1; then
        rpm -K --nosignature "$file" >/dev/null 2>&1
      else
        # 没有 rpm 工具时只核对 lead magic；完整 payload 校验由重打包脚本完成
        [ "$(od -An -tx1 -N4 "$file" 2>/dev/null | tr -d ' \n')" = "edabeedb" ]
      fi
      ;;
    *) return 0 ;;
  esac
}

# archive_header_ok <file>：只看文件头魔数，判断断点续传的残片是否仍属同类归档。
# 截断的归档通过（可继续续传），HTML 错误页等错格式内容不通过。
archive_header_ok() {
  local file="$1" kind magic
  kind=$(archive_kind "$file")
  [ -n "$kind" ] || return 0
  magic=$(od -An -tx1 -N6 "$file" 2>/dev/null | tr -d ' \n')
  case "$kind" in
    gz) [ "${magic:0:4}" = "1f8b" ] ;;
    xz) [ "${magic:0:12}" = "fd377a585a00" ] ;;
    zip) [ "${magic:0:4}" = "504b" ] ;;
    rpm) [ "${magic:0:8}" = "edabeedb" ] ;;
    *) return 0 ;;
  esac
}
