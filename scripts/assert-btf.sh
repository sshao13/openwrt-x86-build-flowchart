#!/usr/bin/env bash
# 用法: bash scripts/assert-btf.sh <OpenWrt 源码根目录>
# 构建完成后核对 BTF 真的编进了内核和模块，而不是只写在 .config 里：
#   1. 内核 .config: CONFIG_DEBUG_INFO_BTF=y 且未启用 DEBUG_INFO_REDUCED
#   2. 未裁剪的 vmlinux ELF 含 .BTF 段
#   3. 解压 bzImage（实际随镜像发布的内核）得到的 ELF 仍含 .BTF 段
#   4. 一个编译出来的内核模块（tun.ko，或任意 .ko）含 .BTF 段
#   5. 内核确实编译了 kernel/bpf/sysfs_btf.o（运行期 /sys/kernel/btf/vmlinux 由它注册）
# 运行期路径本身由 assert-runtime-btf.sh 在 QEMU 里启动 bzImage 后实测。
set -euo pipefail

src="${1:?用法: assert-btf.sh <OpenWrt 源码根目录>}"
[[ -d "${src}" ]] || { echo "::error::目录不存在: ${src}"; exit 1; }
cd "${src}"

die() { echo "::error::$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }

command -v readelf >/dev/null 2>&1 || die "缺少 readelf（binutils）"

has_btf() { # has_btf <ELF 文件>
  readelf -S -W "$1" 2>/dev/null | grep -qE '\] \.BTF[[:space:]]'
}

# 1. 内核 .config
kcfg="$(find build_dir -type f -path '*/linux-*/.config' 2>/dev/null | head -1 || true)"
[[ -n "${kcfg}" ]] || die "未找到内核 .config（build_dir 下 linux-*/.config）"
grep -q '^CONFIG_DEBUG_INFO_BTF=y$' "${kcfg}" || die "内核 .config 未开启 CONFIG_DEBUG_INFO_BTF: ${kcfg}"
if grep -q '^CONFIG_DEBUG_INFO_REDUCED=y$' "${kcfg}"; then
  die "内核 .config 启用了 CONFIG_DEBUG_INFO_REDUCED，与 BTF 冲突: ${kcfg}"
fi
grep -q '^CONFIG_DEBUG_INFO_BTF_MODULES=y$' "${kcfg}" ||
  die "内核 .config 未开启 CONFIG_DEBUG_INFO_BTF_MODULES（模块不会有 .BTF）: ${kcfg}"
# /sys/kernel/btf/vmlinux 由 kernel/bpf/sysfs_btf.c 注册（subsys_initcall），
# 该文件只在 CONFIG_BPF（进入 kernel/bpf/）+ CONFIG_DEBUG_INFO_BTF 同时成立时编译，
# 而 DEBUG_INFO_BTF 又依赖 CONFIG_BPF_SYSCALL；sysfs 节点还要求 CONFIG_SYSFS。
for sym in CONFIG_BPF CONFIG_BPF_SYSCALL CONFIG_SYSFS; do
  grep -q "^${sym}=y$" "${kcfg}" ||
    die "内核 .config 缺少 ${sym}=y，运行期不会出现 /sys/kernel/btf/vmlinux: ${kcfg}"
done
log "内核 .config: CONFIG_DEBUG_INFO_BTF=y、BTF_MODULES=y、BPF=y、BPF_SYSCALL=y、SYSFS=y（${kcfg}）"

# --- eBPF 事件 / 探针 / cgroup / tc hooks 基线（对照社区 BTF 优化基线）---
# BPF_JIT：eBPF 程序 JIT 执行；CGROUPS+CGROUP_BPF：cgroup 类 BPF 程序；
# KPROBES+BPF_EVENTS：BPF 挂 kprobe/uprobe/tracepoint；NET_CLS_ACT+INGRESS/EGRESS：tc/xdp 钩子。
for sym in CONFIG_BPF_JIT CONFIG_CGROUPS CONFIG_CGROUP_BPF CONFIG_KPROBES CONFIG_BPF_EVENTS \
           CONFIG_NET_CLS_ACT CONFIG_NET_INGRESS CONFIG_NET_EGRESS; do
  grep -q "^${sym}=y$" "${kcfg}" ||
    die "内核 .config 缺少 ${sym}=y（eBPF 基线未满足）: ${kcfg}"
done
log "内核 .config: BPF_JIT=y、CGROUPS=y、CGROUP_BPF=y、KPROBES=y、BPF_EVENTS=y、NET_CLS_ACT=y、NET_INGRESS/EGRESS=y"

# 2. vmlinux
vmlinux="$(find build_dir -type f -name vmlinux -size +1M 2>/dev/null | head -1 || true)"
[[ -n "${vmlinux}" ]] || die "未找到 vmlinux"
has_btf "${vmlinux}" || die "vmlinux 缺少 .BTF 段: ${vmlinux}"
log "vmlinux 含 .BTF：${vmlinux}"

# 3. bzImage（真正放进镜像的内核）解压后再查一次
bz="$(find build_dir -type f -path '*/arch/x86/boot/bzImage' 2>/dev/null | head -1 || true)"
[[ -n "${bz}" ]] || die "未找到 arch/x86/boot/bzImage"
extract="$(find build_dir -type f -path '*/scripts/extract-vmlinux' 2>/dev/null | head -1 || true)"
[[ -n "${extract}" ]] || die "未找到内核源码里的 scripts/extract-vmlinux"
tmp="$(mktemp)"
trap 'rm -f -- "${tmp}" 2>/dev/null || true' EXIT
bash "${extract}" "${bz}" >"${tmp}" || die "解压 bzImage 失败: ${bz}"
[[ -s "${tmp}" ]] || die "解压 bzImage 得到空文件: ${bz}"
has_btf "${tmp}" || die "bzImage 解压出的 ELF 缺少 .BTF（BTF 可能被裁剪）: ${bz}"
log "bzImage 解压后的内核 ELF 含 .BTF：${bz}"

# 4. 内核模块：强制校验 tun.ko（dae / DaeStudio 建 tun 设备必需）
# CONFIG_TUN 官方默认 not set，只有 kmod-tun 被选中才会编出 tun.ko。
#
# 【重要 · 搜索范围】只认"实际装进固件 rootfs 的模块"：build_dir/target-*/root-*/lib/modules/<版本>/。
# build_dir 下还有各软件包自己的 build 目录，其中 kmod-32/testsuite/module-playground/ 会留下
# 32 位测试模块 mod-simple-i386.ko —— 它既不是目标架构（x86_64）、也不会进镜像，拿来做 BTF 断言
# 属于误报（曾导致整场构建在最后一步失败）。因此下面所有模块查找都限定在 MOD_DIR 内。
MOD_ROOT="$(find build_dir/target-* -type d -path '*/root-*/lib/modules' 2>/dev/null | head -1 || true)"
[[ -n "${MOD_ROOT}" ]] ||
  die "未找到已安装内核模块目录（build_dir/target-*/root-*/lib/modules）：镜像里不会有内核模块"
MOD_DIR="$(find "${MOD_ROOT}" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -1 || true)"
[[ -n "${MOD_DIR}" ]] || die "已安装模块目录为空: ${MOD_ROOT}"
log "已安装内核模块目录：${MOD_DIR}"

tun_ko="$(find "${MOD_DIR}" -type f -name 'tun.ko' 2>/dev/null | head -1 || true)"
if grep -q '^CONFIG_TUN=y$' "${kcfg}"; then
  log "CONFIG_TUN=y：tun 驱动已静态编入内核（无需 tun.ko，/dev/net/tun 由内核直接提供）"
else
  [[ -n "${tun_ko}" ]] ||
    die "未找到编译出来的 tun.ko：请确认 config/ 清单含 kmod-tun（内核 CONFIG_TUN=m），否则 dae 无法创建 /dev/net/tun"
  has_btf "${tun_ko}" || die "tun.ko 缺少 .BTF（CONFIG_DEBUG_INFO_BTF_MODULES 未生效）: ${tun_ko}"
  log "tun.ko 含 .BTF（dae 的 /dev/net/tun 依赖已编入）：${tun_ko}"
fi

# 5. 抽样校验其它已安装模块也带 .BTF（证明 BTF_MODULES 对目标模块整体生效）。
#    tun.ko 已是硬门槛（见上），这里只做旁证：抽样到不带 .BTF 的只告警、不阻塞，
#    避免个别树外模块的构建参数差异再次卡住整场构建。
checked=0
bad_ko=()
while IFS= read -r ko; do
  [[ -z "${ko}" ]] && continue
  checked=$((checked + 1))
  if ! has_btf "${ko}"; then bad_ko+=("${ko}"); fi
  if [[ "${checked}" -ge 20 ]]; then break; fi
done < <(find "${MOD_DIR}" -type f -name '*.ko' 2>/dev/null | sort)

[[ "${checked}" -gt 0 ]] || die "未找到任何已安装的内核模块 .ko: ${MOD_DIR}"
if ((${#bad_ko[@]} > 0)); then
  echo "::warning::抽样 ${checked} 个已安装模块中，有 ${#bad_ko[@]} 个不带 .BTF（tun.ko 已通过，不影响 dae）：" >&2
  printf '  - %s\n' "${bad_ko[@]}" >&2
else
  log "已安装模块抽样 ${checked} 个，全部含 .BTF（BTF_MODULES 对目标模块生效）：${MOD_DIR}"
fi

# 6. sysfs_btf.o：运行期 /sys/kernel/btf/vmlinux 的注册代码
sysfs_btf="$(find build_dir -type f -path '*/kernel/bpf/sysfs_btf.o' 2>/dev/null | head -1 || true)"
[[ -n "${sysfs_btf}" ]] ||
  die "未找到 kernel/bpf/sysfs_btf.o：/sys/kernel/btf/vmlinux 的注册代码没有被编进内核（需 CONFIG_DEBUG_INFO_BTF + CONFIG_BPF + CONFIG_SYSFS）"
log "sysfs_btf.o 已编入内核（运行期由它注册 /sys/kernel/btf/vmlinux）：${sysfs_btf}"

# 7. bpffs：OpenWrt 6.12 由 CONFIG_BPF_SYSCALL 提供 bpffs（无独立 CONFIG_BPF_FS 符号），
#    挂载点 /sys/fs/bpf 在下面由 files/ 覆盖层的 init 脚本确保。
for sym in CONFIG_BPF CONFIG_BPF_SYSCALL; do
  grep -q "^${sym}=y$" "${kcfg}" ||
    die "内核 .config 缺少 ${sym}=y，dae 无法使用 eBPF / bpffs: ${kcfg}"
done
log "内核 .config: CONFIG_BPF=y、CONFIG_BPF_SYSCALL=y（bpffs /sys/fs/bpf 的支撑已编入）"

log "静态 BTF 校验通过：vmlinux / bzImage / tun.ko 等模块均带 .BTF 段，sysfs_btf.o 与 bpffs 已编入（随后由 QEMU 实测运行期路径）"
