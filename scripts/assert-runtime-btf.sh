#!/usr/bin/env bash
set -euo pipefail

SRC="${1:?用法: assert-runtime-btf.sh <openwrt_src_dir>}"
BZIMAGE="${SRC}/build_dir/target-x86_64_musl/linux-x86_64/linux-6.12.122/arch/x86/boot/bzImage"
[[ -f "${BZIMAGE}" ]] || BZIMAGE="$(find "${SRC}/build_dir" -path '*/linux-*/arch/x86/boot/bzImage' | head -n 1 || true)"
[[ -n "${BZIMAGE}" && -f "${BZIMAGE}" ]] || { echo "::error::未找到 bzImage"; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

INITRAMFS="${WORK}/initramfs.cpio.gz"
SERIAL_LOG="${WORK}/serial.log"

# 生成最小 initramfs：挂载 proc/sysfs，实测 /sys/kernel/btf/vmlinux 后关机
cat >"${WORK}/init" <<'EOF'
#!/bin/sh
mount -t proc proc /proc 2>/dev/null || true
mount -t sysfs sysfs /sys 2>/dev/null || true

BTF="/sys/kernel/btf/vmlinux"
if [ -r "$BTF" ]; then
  size=$(wc -c < "$BTF" 2>/dev/null || echo 0)
  magic=$(dd if="$BTF" bs=1 count=2 2>/dev/null | od -tx1 -An | tr -d ' \n')
  echo "X86WRT_RUNTIME_BTF size=${size} magic=${magic} read=2"
  if [ "$size" -gt 0 ] && [ "$magic" = "9feb" ]; then
    echo "X86WRT_RUNTIME_BTF_OK"
  fi
else
  echo "X86WRT_RUNTIME_BTF_MISSING"
fi

echo "reboot: Power down"
poweroff -f 2>/dev/null || echo o > /proc/sysrq-trigger
EOF
chmod +x "${WORK}/init"
(cd "${WORK}" && printf 'init\n' | cpio -o -H newc --quiet | gzip -1 >"${INITRAMFS}")

QEMU_ACCEL=(-accel tcg)
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
  QEMU_ACCEL=(-enable-kvm)
fi

set +e
timeout -k 5 60 qemu-system-x86_64 \
  "${QEMU_ACCEL[@]}" \
  -m 512 \
  -nographic \
  -no-reboot \
  -kernel "${BZIMAGE}" \
  -initrd "${INITRAMFS}" \
  -append "console=ttyS0 rdinit=/init panic=-1 loglevel=4" \
  >"${SERIAL_LOG}" 2>&1
QEMU_RC=$?
set -e

# 清洗 \r 与 ANSI 转义序列，避免行尾回车导致匹配失败
CLEAN_LOG="${WORK}/serial.clean.log"
LC_ALL=C tr -d '\r' <"${SERIAL_LOG}" | sed -E 's/\x1B\[[0-9;]*[A-Za-z]//g' >"${CLEAN_LOG}"

OK_LINE="$(grep -E '^X86WRT_RUNTIME_BTF_OK$' "${CLEAN_LOG}" | tail -n 1 || true)"
META_LINE="$(grep -E '^X86WRT_RUNTIME_BTF ' "${CLEAN_LOG}" | tail -n 1 || true)"

if [[ -z "${OK_LINE}" ]]; then
  echo "::error::QEMU 启动产物内核后未得到 /sys/kernel/btf/vmlinux（qemu rc=${QEMU_RC}）"
  [[ -n "${META_LINE}" ]] && echo "${META_LINE}"
  echo "----- 串口日志末尾 -----"
  tail -n 60 "${CLEAN_LOG}" || true
  exit 1
fi

echo "运行期 BTF 校验通过（qemu rc=${QEMU_RC}）: ${META_LINE:-${OK_LINE}}"
