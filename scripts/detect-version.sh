#!/usr/bin/env bash
# 用法: bash scripts/detect-version.sh <系列>    例: 25.12 / 24.10
# 输出该系列最新的稳定版本号（忽略 rc 版本），例如 25.12.6
set -euo pipefail

SERIES="${1:-25.12}"
DL="https://downloads.openwrt.org"

from_json() {
  curl -fsS --connect-timeout 15 --retry 3 --retry-delay 3 "${DL}/.versions.json" 2>/dev/null |
    python3 -c 'import json,sys; print("\n".join(json.load(sys.stdin).get("versions_list") or []))' 2>/dev/null |
    grep -E "^${SERIES}\.[0-9]+$" | sort -V | tail -1 || true
}

from_listing() {
  curl -fsS --connect-timeout 15 --retry 3 --retry-delay 3 "${DL}/releases/" 2>/dev/null |
    grep -oE "${SERIES}\.[0-9]+" | sort -uV | tail -1 || true
}

version="$(from_json)"
[[ -n "${version}" ]] || version="$(from_listing)"
[[ "${version}" =~ ^${SERIES}\.[0-9]+$ ]] || {
  echo "::error::无法探测 ${SERIES}.x 的最新版本" >&2
  exit 1
}
echo "${version}"
10
scripts/packages-for.sh
合并公共清单 + 架构清单，处理“-包名”排除项：同一个包被排除时优先排除，并去重。

复制
#!/usr/bin/env bash
# 用法: bash scripts/packages-for.sh <系列>    → 每行一个包，输出合并后的清单
# 规则: 公共清单 + 架构清单；"-包名" 表示从默认包中移除；同名的 "-包名" 排除项优先
set -euo pipefail

series="${1:?series required}"
cd "$(dirname "$0")/.."

case "${series}" in
24.10) prefix="24" ;;
25.12) prefix="25" ;;
*)
  echo "未知系列: ${series}（可选 24.10 / 25.12）" >&2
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
