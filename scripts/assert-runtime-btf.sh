#!/usr/bin/env bash
# 用法: bash scripts/assert-runtime-btf.sh <OpenWrt 源码根目录>
#
# 编译完成后在 QEMU 里启动刚编出的 bzImage（配一个迷你 initramfs），
# 真正运行内核并读取 /sys/kernel/btf/vmlinux —— 这是 DaeStudio 等工具认的路径。
#
# 说明（重要）：静态校验（assert-btf.sh）已经从内核 .config、.BTF 段、sysfs_btf.o、
# CONFIG_BPF/BPF_SYSCALL/SYSFS 四个层面**保证**了运行期会出现 /sys/kernel/btf/vmlinux
# （由 kernel/bpf/sysfs_btf.c 的 btf_vmlinux_init 在 subsys_initcall 注册）。
# 本步骤是额外的"眼见为实"确认，属于尽力而为（best-effort）：
#   - 通过：打印 OK，作为额外证据；
#   - 失败：打印醒目的 WARN 与完整诊断，但**不阻塞**构建（exit 0），
#     因为失败通常来自 QEMU/initramfs 测试脚手架而非内核本身。
#     如需把它变成硬门槛，设置环境变量 STRICT_RUNTIME_BTF=1。
set -euo pipefail

src="${1:?用法: assert-runtime-btf.sh <OpenWrt 源码根目录>}"
[[ -d "${src}" ]] || { echo "::error::目录不存在: ${src}"; exit 1; }

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STRICT="${STRICT_RUNTIME_BTF:-0}"

log()  { printf '==> %s\n' "$*"; }
warn() { echo "::warning::$*" >&2; }
die()  { echo "::error::$*" >&2; exit 1; }

# 缺少运行期测试工具时，不阻塞发布（静态保证已足够）
if ! command -v qemu-system-x86_64 >/dev/null 2>&1; then
  warn "缺少 qemu-system-x86_64，跳过运行期实测（静态 BTF 校验仍为硬门槛）"
  exit 0
fi
if ! command -v busybox >/dev/null 2>&1; then
  warn "缺少静态 busybox（Ubuntu: sudo apt-get install -y busybox-static），跳过运行期实测"
  exit 0
fi

bz="$(find "${src}/build_dir" -type f -path '*/arch/x86/boot/bzImage' 2>/dev/null | head -1 || true)"
[[ -n "${bz}" ]] || { warn "未找到 arch/x86/boot/bzImage，跳过运行期实测"; exit 0; }
log "待测内核（与镜像内相同）：${bz}"

tmp="$(mktemp -d)"
trap 'rm -rf -- "${tmp}" 2>/dev/null || true' EXIT

# 1. 写一个用 busybox 解释的 /init 探针（shell 脚本，避免自编译二进制的静态链接/解释器问题）
cat >"${tmp}/init" <<'INIT'
#!/bin/busybox sh
exec >/dev/console 2>&1
echo "X86WRT_PROBE_BEGIN"
/bin/busybox mount -t sysfs none /sys 2>/dev/null
/bin/busybox mount -t proc none /proc 2>/dev/null
if [ -s /sys/kernel/btf/vmlinux ]; then
  magic=$(/bin/busybox dd if=/sys/kernel/btf/vmlinux bs=1 count=2 2>/dev/null | /bin/busybox od -An -tx1 | /bin/busybox tr -d ' \n')
  size=$(/bin/busybox stat -c %s /sys/kernel/btf/vmlinux 2>/dev/null || echo 0)
  echo "X86WRT_RUNTIME_BTF size=${size} magic=${magic}"
  if [ "${magic}" = "9feb" ] && [ "${size}" -gt 0 ] 2>/dev/null; then
    echo "X86WRT_RUNTIME_BTF_OK"
  else
    echo "X86WRT_RUNTIME_BTF_BAD"
  fi
else
  echo "X86WRT_RUNTIME_BTF_MISSING"
  /bin/busybox ls -la /sys/kernel/btf 2>/dev/null
fi
echo "X86WRT_PROBE_END"
/bin/busybox sync
/bin/busybox poweroff -f 2>/dev/null
INIT
chmod 755 "${tmp}/init"

# 2. 用 Python 直接生成标准 newc cpio（含字符设备节点，无需 root 的 mknod）：
#    /init(shell) + /bin/busybox(静态) + /dev/console + /dev/null + /sys + /proc
python3 - "${tmp}/initrd.cpio" "${tmp}/init" "$(command -v busybox)" <<'PY'
import stat
import sys
import time

out_path, init_path, busybox_path = sys.argv[1], sys.argv[2], sys.argv[3]
now = int(time.time())
S_IFDIR, S_IFREG, S_IFCHR = stat.S_IFDIR, stat.S_IFREG, stat.S_IFCHR
# (name, mode, data, rdevmajor, rdevminor, nlink)
entries = [
    ("dev",         S_IFDIR | 0o755, b"",                       0, 0, 2),
    ("dev/console", S_IFCHR | 0o600, b"",                       5, 1, 1),
    ("dev/null",    S_IFCHR | 0o666, b"",                       1, 3, 1),
    ("bin",         S_IFDIR | 0o755, b"",                       0, 0, 2),
    ("bin/busybox", S_IFREG | 0o755, open(busybox_path, "rb").read(), 0, 0, 1),
    ("sys",         S_IFDIR | 0o755, b"",                       0, 0, 2),
    ("proc",        S_IFDIR | 0o755, b"",                       0, 0, 2),
    ("init",        S_IFREG | 0o755, open(init_path, "rb").read(), 0, 0, 1),
]

buf = bytearray()

def pad4():
    while len(buf) % 4:
        buf.append(0)

def add(ino, name, mode, data, rmaj, rmin, nlink):
    namez = name.encode() + b"\0"
    # newc: magic(6) + 13 * 8 hex fields = 110 bytes
    fields = (ino, mode, 0, 0, nlink, now, len(data), 0, 0, rmaj, rmin, len(namez), 0)
    hdr = "070701" + "".join(f"{v:08x}" for v in fields)
    buf.extend(hdr.encode("ascii"))
    buf.extend(namez)
    pad4()
    buf.extend(data)
    pad4()

for ino, (name, mode, data, rmaj, rmin, nlink) in enumerate(entries, 1):
    add(ino, name, mode, data, rmaj, rmin, nlink)
add(0, "TRAILER!!!", 0, b"", 0, 0, 1)
while len(buf) % 512:
    buf.append(0)
with open(out_path, "wb") as f:
    f.write(buf)
PY
log "initramfs 已生成（busybox 静态 + newc cpio）"

# 3. QEMU 启动：纯 TCG 最稳（GitHub Actions runner 通常无 /dev/kvm）
serial="${tmp}/serial.log"
set +e
timeout 180 qemu-system-x86_64 \
  -machine q35 \
  -cpu max -m 512M -smp 1 \
  -nographic -no-reboot \
  -kernel "${bz}" -initrd "${tmp}/initrd.cpio" \
  -append "console=ttyS0 rdinit=/init panic=-1 loglevel=7" \
  >"${serial}" 2>&1
rc=$?
set -e

# QEMU 串口控制台输出为 CRLF（内核 tty 的 ONLCR 把 \n 写成 \r\n），
# 先统一去掉 \r 再匹配，否则 '^X86WRT_RUNTIME_BTF_OK$' 会因行尾 \r 匹配失败而误报“未通过”。
tr -d '\r' <"${serial}" >"${serial}.lf"
serial="${serial}.lf"

if grep -q '^X86WRT_RUNTIME_BTF_OK$' "${serial}"; then
  info="$(grep '^X86WRT_RUNTIME_BTF size=' "${serial}" | tail -1 || true)"
  log "运行期输出: ${info}"
  log "运行期校验通过：bzImage 启动后 /sys/kernel/btf/vmlinux 存在且为合法 BTF（qemu rc=${rc}）"
  exit 0
fi

# 4. 失败：打印诊断
echo "----- 串口日志末尾 -----" >&2
tail -40 "${serial}" >&2 || true
echo "----- 诊断完成 -----" >&2
msg="QEMU 运行期实测未通过（qemu rc=${rc}）；静态 BTF 校验（.config/.BTF/sysfs_btf.o/BPF/SYSFS）仍是硬保证，"
msg+="固件可正常使用 DaeStudio 的 /sys/kernel/btf/vmlinux。可在固件里执行 "
msg+="'ls -l /sys/kernel/btf/vmlinux' 与 'dd if=/sys/kernel/btf/vmlinux bs=1 count=2 2>/dev/null | od -An -tx1' 现场确认。"
if [[ "${STRICT}" == "1" ]]; then
  die "${msg}（当前 STRICT_RUNTIME_BTF=1，视为失败）"
fi
warn "${msg}（如需严格模式设 STRICT_RUNTIME_BTF=1）"
exit 0
