#!/usr/bin/env bash
# 监控组件镜像入口。通用驱动在 mirror.sh，按 --section 区分镜像通道；
# 组件名作参数：scripts/monitoring.sh <component> [--option ...]，见 docs/adr/0004。
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
exec bash "$SCRIPT_DIR/mirror.sh" --section monitoring "$@"
