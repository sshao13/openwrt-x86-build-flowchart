#!/usr/bin/env bash
# 用法: bash scripts/packages-for.sh [系列]    → 每行一个包，输出合并后的清单
# 仅维护 OpenWrt 25.12（内核 6.12）；参数可省略，传了也只接受 25.12。
# 规则: 公共清单 + 架构清单；"-包名" 表示从默认包中移除；同名的 "-包名" 排除项优先
set -euo pipefail

series="${1:-25.12}"
cd "$(dirname "$0")/.."

case "${series}" in
25.12) prefix="25" ;;
*)
  echo "仅支持 OpenWrt 25.12（收到: ${series}）；24.10 已移除" >&2
  exit 1
  ;;
esac

grep -hEv '^[[:space:]]*(#|$)' \
  "config/${prefix}-config-common" "config/${prefix}-config-x86_64" |
  sed 's/[[:space:]]*$//' | awk '
    { line[++n] = $0; if ($0 ~ /^-/) excluded[substr($0, 2)] = 1 }
    END {
      for (i = 1; i <= n; i++) {
        if (line[i] ~ /^-/ || !(line[i] in excluded)) {
          if (!(line[i] in seen)) { seen[line[i]] = 1; print line[i] }
        }
      }
    }'
