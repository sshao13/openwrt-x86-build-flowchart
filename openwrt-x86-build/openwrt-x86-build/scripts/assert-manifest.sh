#!/usr/bin/env bash
# 用法: bash scripts/assert-manifest.sh <manifest 文件> <packages.txt>
# 构建后核对：清单里每个包都真的进了镜像，"-排除"的包确实没进去
set -euo pipefail

manifest="${1:?manifest required}"
list="${2:?package list required}"
[[ -f "${manifest}" ]] || { echo "::error::manifest 不存在: ${manifest}"; exit 1; }
[[ -f "${list}" ]] || { echo "::error::包列表不存在: ${list}"; exit 1; }

missing=0
total=0

while IFS= read -r pkg; do
  [[ -z "${pkg}" || "${pkg}" == \#* ]] && continue

  if [[ "${pkg}" == -* ]]; then
    name="${pkg#-}"
    if grep -qE "^${name}([0-9]{6,})?([[:space:]]|$)" "${manifest}"; then
      echo "::error::不应出现的包仍在 manifest 中: ${name}"
      missing=1
    fi
    continue
  fi

  total=$((total + 1))
  # 兼容两种 manifest 行格式: "pkg - 版本"(opkg/apk 模拟) 与 "pkg-版本"，
  # 以及 libustream-openssl20201210 这类带数字 ABI 后缀的名字
  if ! grep -qE "^${pkg}([0-9]{6,})?([[:space:]]|-[0-9])" "${manifest}"; then
    echo "::error::manifest 缺少软件包: ${pkg}"
    missing=1
  fi
done <"${list}"

# dnsmasq 与 dnsmasq-full 共存会互相覆盖配置
if grep -qE "^dnsmasq([[:space:]]|$)" "${manifest}"; then
  echo "::error::manifest 中同时存在 dnsmasq 与 dnsmasq-full"
  missing=1
fi

((missing == 0)) || exit 1
echo "manifest 断言通过: 应装 ${total} 个包，manifest 共 $(wc -l <"${manifest}") 行"
