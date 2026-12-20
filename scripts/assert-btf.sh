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

# 4. 内核模块
ko="$(find build_dir/target-* -type f -name 'tun.ko' 2>/dev/null | head -1 || true)"
[[ -n "${ko}" ]] || ko="$(find build_dir/target-* -type f -name '*.ko' 2>/dev/null | head -1 || true)"
[[ -n "${ko}" ]] || die "未找到编译出来的内核模块 .ko"
has_btf "${ko}" || die "内核模块缺少 .BTF（CONFIG_DEBUG_INFO_BTF_MODULES 未生效）: ${ko}"
log "内核模块含 .BTF：${ko}"

# 5. sysfs_btf.o：运行期 /sys/kernel/btf/vmlinux 的注册代码
sysfs_btf="$(find build_dir -type f -path '*/kernel/bpf/sysfs_btf.o' 2>/dev/null | head -1 || true)"
[[ -n "${sysfs_btf}" ]] ||
  die "未找到 kernel/bpf/sysfs_btf.o：/sys/kernel/btf/vmlinux 的注册代码没有被编进内核（需 CONFIG_DEBUG_INFO_BTF + CONFIG_BPF + CONFIG_SYSFS）"
log "sysfs_btf.o 已编入内核（运行期由它注册 /sys/kernel/btf/vmlinux）：${sysfs_btf}"

log "静态 BTF 校验通过：vmlinux / bzImage / 内核模块均带 .BTF 段，且 sysfs_btf.o 已编译（随后由 QEMU 实测运行期路径）"
