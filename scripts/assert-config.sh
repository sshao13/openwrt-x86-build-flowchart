#!/usr/bin/env bash
# 用法: bash scripts/assert-config.sh <packages.txt>
# 在 OpenWrt 源码根目录执行，校验 `make defconfig` 之后的 .config：
#   - 目标为 x86/64 generic，rootfs 分区 1024 MB
#   - 内核 BTF 选项确实保留（没被 defconfig 因依赖不满足丢掉）
#   - 清单里的包全部 =y，排除项全部未选中
# 任何一项不满足都立即失败，不让缺 BTF / 缺包的构建继续跑几个小时。
set -euo pipefail

list="${1:?用法: assert-config.sh <packages.txt>}"
cfg=".config"
[[ -f "${cfg}" ]] || { echo "::error::当前目录没有 .config"; exit 1; }

fail=0

need() { # need <正则> <说明>
  if ! grep -qE "$1" "${cfg}"; then
    echo "::error::.config 不满足: $2"
    fail=1
  fi
}

need '^CONFIG_TARGET_x86=y$' 'CONFIG_TARGET_x86=y'
need '^CONFIG_TARGET_x86_64=y$' 'CONFIG_TARGET_x86_64=y'
if ! grep -qE '^CONFIG_TARGET_x86_64_(DEVICE_generic|Generic)=y$|^CONFIG_TARGET_DEVICE_x86_64_DEVICE_generic=y$' "${cfg}"; then
  echo "::error::未选中 x86/64 generic profile（期望 CONFIG_TARGET_x86_64_DEVICE_generic=y）"
  fail=1
fi
need '^CONFIG_TARGET_ROOTFS_PARTSIZE=1024$' 'CONFIG_TARGET_ROOTFS_PARTSIZE=1024'

# --- 内核 BTF ---
need '^CONFIG_KERNEL_DEBUG_INFO=y$' 'CONFIG_KERNEL_DEBUG_INFO=y'
if grep -q '^CONFIG_KERNEL_DEBUG_INFO_REDUCED=y$' "${cfg}"; then
  echo "::error::CONFIG_KERNEL_DEBUG_INFO_REDUCED=y 会禁用 BTF，必须为 n"
  fail=1
fi
if ! grep -q '^CONFIG_KERNEL_DEBUG_INFO_BTF=y$' "${cfg}"; then
  echo "::error::CONFIG_KERNEL_DEBUG_INFO_BTF 未保留为 y（依赖: KERNEL_DEBUG_INFO=y 且 KERNEL_DEBUG_INFO_REDUCED=n）"
  fail=1
fi
if ! grep -q '^CONFIG_DWARVES=y$' "${cfg}"; then
  echo "::error::CONFIG_DWARVES 未选中：不会编译 host pahole，内核 BTF 生成会失败"
  fail=1
fi

# --- 软件包 ---
missing=()
excluded_present=()
total=0
while IFS= read -r pkg; do
  [[ -z "${pkg}" || "${pkg}" == \#* ]] && continue
  if [[ "${pkg}" == -* ]]; then
    name="${pkg#-}"
    if grep -q "^CONFIG_PACKAGE_${name}=y$" "${cfg}"; then
      excluded_present+=("${name}")
    fi
  else
    total=$((total + 1))
    grep -q "^CONFIG_PACKAGE_${pkg}=y$" "${cfg}" || missing+=("${pkg}")
  fi
done <"${list}"

if ((${#missing[@]} > 0)); then
  echo "::error::以下包在 make defconfig 后未选中（不存在于当前版本，或依赖不满足）：" >&2
  printf '  - %s\n' "${missing[@]}" >&2
  fail=1
fi
if ((${#excluded_present[@]} > 0)); then
  echo "::error::以下排除项仍被选中：" >&2
  printf '  - %s\n' "${excluded_present[@]}" >&2
  fail=1
fi

if ((fail != 0)); then
  echo "::error::.config 校验失败；请根据上面提示修改 config/ 清单后重试" >&2
  exit 1
fi
echo "配置校验通过：x86/64 generic · CONFIG_KERNEL_DEBUG_INFO_BTF=y · 应装 ${total} 个包全部选中"
