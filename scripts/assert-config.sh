#!/usr/bin/env bash
# 用法: bash scripts/assert-config.sh <packages.txt>
# 在 OpenWrt 源码根目录执行，校验 `make defconfig` 之后的 .config：
#   - 目标为 x86/64 generic，boot 分区 32 MB，rootfs 分区 2048 MB（2 GB）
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
need '^CONFIG_TARGET_KERNEL_PARTSIZE=32$' 'CONFIG_TARGET_KERNEL_PARTSIZE=32（32 MB boot 分区）'
need '^CONFIG_TARGET_ROOTFS_PARTSIZE=2048$' 'CONFIG_TARGET_ROOTFS_PARTSIZE=2048'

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

# --- eBPF 事件 / 探针 / cgroup 基线（对照社区 BTF 优化基线）---
# KPROBES + BPF_EVENTS：BPF 程序可挂 kprobe/uprobe/tracepoint；
# CGROUPS 默认 y，显式固定，其下 CGROUP_BPF 默认 y 支持 cgroup 类 BPF 程序。
need '^CONFIG_KERNEL_CGROUPS=y$' 'CONFIG_KERNEL_CGROUPS=y（eBPF cgroup 程序基线）'
need '^CONFIG_KERNEL_KPROBES=y$' 'CONFIG_KERNEL_KPROBES=y（kprobe/uprobe 基线）'
need '^CONFIG_KERNEL_BPF_EVENTS=y$' 'CONFIG_KERNEL_BPF_EVENTS=y（BPF 挂 kprobe/uprobe/tracepoint 事件）'

# --- dae / DaeStudio 运行依赖：TUN 与 eBPF 包必须选中 ---
# kmod-tun 会把内核 CONFIG_TUN 编成模块，生成 /dev/net/tun；缺它 dae 无法建 tun 设备
need '^CONFIG_PACKAGE_kmod-tun=y$' 'CONFIG_PACKAGE_kmod-tun=y（dae 的 /dev/net/tun 依赖）'
for p in kmod-nft-tproxy kmod-nft-socket kmod-inet-diag; do
  need "^CONFIG_PACKAGE_${p}=y$" "CONFIG_PACKAGE_${p}=y（dae 透明代理 / eBPF 依赖）"
done
# BBR：Linux 6.x 主线 tcp_bbr 即 BBRv1（v3 需 backport 补丁，官方源无）；确认已选中（模块自带 bbr sysctl）
need '^CONFIG_PACKAGE_kmod-tcp-bbr=y$' 'CONFIG_PACKAGE_kmod-tcp-bbr=y（BBR 拥塞控制）'

# --- Open-Box 运行依赖（与 dae 共用）：nft queue / nft nat / nft xfrm ---
# kmod-nft-queue: nft_queue.ko；缺它 Open-Box 会告警「缺少系统依赖:kmod-nft-queue」
need '^CONFIG_PACKAGE_kmod-nft-queue=y$' 'CONFIG_PACKAGE_kmod-nft-queue=y（Open-Box 首包预判 / nft_queue）'
need '^CONFIG_PACKAGE_kmod-nft-nat=y$' 'CONFIG_PACKAGE_kmod-nft-nat=y（Open-Box NAT / nft_redir）'
need '^CONFIG_PACKAGE_kmod-nft-xfrm=y$' 'CONFIG_PACKAGE_kmod-nft-xfrm=y（nft_xfrm：IPsec/XFRM 策略匹配）'

# --- 第三方内核扩展（25.12 清单含 kmod-tcp-brutal 时）：BBRv3 随 kmod-tcp-bbr；TCP Brutal / Shortcut-FE ---
if grep -qx 'kmod-tcp-brutal' "${list}"; then
  for p in kmod-tcp-brutal kmod-fast-classifier kmod-shortcut-fe-cm; do
    need "^CONFIG_PACKAGE_${p}=y$" "CONFIG_PACKAGE_${p}=y（BBRv3/TCP Brutal/Shortcut-FE 内核扩展）"
  done
fi

# --- curl 必须用 OpenSSL 后端 ---
# 25.12 默认 mbedTLS，下载 GitHub Release 会报 curl: (56) ssl_read returned: (-0x0000)
need '^CONFIG_LIBCURL_OPENSSL=y$' 'CONFIG_LIBCURL_OPENSSL=y（curl 使用 OpenSSL 后端）'
if grep -q '^CONFIG_LIBCURL_MBEDTLS=y$' "${cfg}"; then
  echo "::error::CONFIG_LIBCURL_MBEDTLS=y 仍被选中；curl 必须使用 OpenSSL 后端"
  fail=1
fi

# --- 软件包 ---
# luci-i18n-*-zh-cn / -zh-tw 是 HIDDEN 包，靠全局语言开关选中：
#   luci-i18n-*-zh-cn -> CONFIG_LUCI_LANG_zh_Hans=y
#   luci-i18n-*-zh-tw -> CONFIG_LUCI_LANG_zh_Hant=y
# 逐个校验 CONFIG_PACKAGE_luci-i18n-*-zh-cn=y 会永远失败（defconfig 忽略隐藏包）。
missing=()
excluded_present=()
total=0
lang_flags=()
while IFS= read -r pkg; do
  [[ -z "${pkg}" || "${pkg}" == \#* ]] && continue
  if [[ "${pkg}" == -* ]]; then
    name="${pkg#-}"
    if grep -q "^CONFIG_PACKAGE_${name}=y$" "${cfg}"; then
      excluded_present+=("${name}")
    fi
  elif [[ "${pkg}" =~ ^luci-i18n-.+-zh-cn$ ]]; then
    total=$((total + 1))
    lang_flags+=("zh_Hans")
    grep -q '^CONFIG_LUCI_LANG_zh_Hans=y$' "${cfg}" || missing+=("${pkg}(需 CONFIG_LUCI_LANG_zh_Hans=y)")
  elif [[ "${pkg}" =~ ^luci-i18n-.+-zh-tw$ ]]; then
    total=$((total + 1))
    lang_flags+=("zh_Hant")
    grep -q '^CONFIG_LUCI_LANG_zh_Hant=y$' "${cfg}" || missing+=("${pkg}(需 CONFIG_LUCI_LANG_zh_Hant=y)")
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
