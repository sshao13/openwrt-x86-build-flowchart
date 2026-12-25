#!/usr/bin/env bash
# 用法: bash scripts/detect-version.sh [系列]    仅支持 25.12（内核 6.12）
# 输出该系列最新的稳定版本号（忽略 rc 版本），例如 25.12.7
set -euo pipefail

SERIES="${1:-25.12}"
DL="https://downloads.openwrt.org"
UPSTREAM="https://github.com/openwrt/openwrt.git"

case "${SERIES}" in
  25.12) ;;
  *)
    echo "::error::仅支持 OpenWrt 25.12（收到: ${SERIES}）；24.10 已移除" >&2
    exit 1
    ;;
esac

fetch() {
  curl -fsSL --connect-timeout 15 --max-time 60 --retry 3 --retry-delay 3 "$1" 2>/dev/null || true
}

# 候选版本 = 官方 .versions.json ∪ releases 目录列表
# .versions.json 偶尔滞后（如刚发布 25.12.7 时仍写 25.12.6），所以两处取并集
candidates="$(
  {
    fetch "${DL}/.versions.json" |
      grep -oE "\"${SERIES}\.[0-9]+\"" | tr -d '"' || true
    fetch "${DL}/releases/" |
      grep -oE "href=\"${SERIES}\.[0-9]+/\"" |
      grep -oE "${SERIES}\.[0-9]+" || true
  } | grep -E "^${SERIES}\.[0-9]+(\.[0-9]+)?$" | sort -uVr || true
)"

if [[ -z "${candidates}" ]]; then
  echo "::error::无法探测 ${SERIES}.x 的版本（网络异常或系列不存在）" >&2
  exit 1
fi

# 从新到旧挑第一个在上游仓库真实存在 tag 的版本
version=""
while IFS= read -r v; do
  [[ -n "${v}" ]] || continue
  if git ls-remote --exit-code --tags "${UPSTREAM}" "refs/tags/v${v}" >/dev/null 2>&1; then
    version="${v}"
    break
  fi
  echo "跳过 ${v}：未找到上游 tag v${v}（或无法访问 GitHub）" >&2
done <<<"${candidates}"

# git 查询不可用时的兜底：取最高候选
[[ -n "${version}" ]] || version="${candidates%%$'\n'*}"

echo "${version}"
