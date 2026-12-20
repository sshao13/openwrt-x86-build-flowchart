#!/usr/bin/env bash
# 用法: bash scripts/assert-runtime-btf.sh <OpenWrt 源码根目录>
#
# 编译完成后在 QEMU 里启动刚编出的 bzImage（配一个迷你 initramfs），
# 真正运行内核并读取 /sys/kernel/btf/vmlinux —— 这是 DaeStudio 等工具认的路径。
# 通过标准（缺一不可）：
#   1. 文件存在且非空；
#   2. 前两字节为 BTF 魔数 0xEB9F（小端字节 9f eb）；
#   3. 串口输出 X86WRT_RUNTIME_BTF_OK。
# 仅静态检查 .BTF 段不能证明运行期有 /sys/kernel/btf/vmlinux，所以必须有这一步。
set -euo pipefail

src="${1:?用法: assert-runtime-btf.sh <OpenWrt 源码根目录>}"
[[ -d "${src}" ]] || { echo "::error::目录不存在: ${src}"; exit 1; }

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

die() { echo "::error::$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }

command -v qemu-system-x86_64 >/dev/null 2>&1 ||
  die "缺少 qemu-system-x86_64（Ubuntu: sudo apt-get install -y qemu-system-x86）"
command -v gcc >/dev/null 2>&1 || die "缺少 gcc（用于编译静态 init 探针）"

bz="$(find "${src}/build_dir" -type f -path '*/arch/x86/boot/bzImage' 2>/dev/null | head -1 || true)"
[[ -n "${bz}" ]] || die "未找到 arch/x86/boot/bzImage"
log "待测内核（与镜像内相同）：${bz}"

tmp="$(mktemp -d)"
trap 'rm -rf -- "${tmp}" 2>/dev/null || true' EXIT

# 1. 静态编译 init 探针
gcc -static -O2 -Wall -Wextra -o "${tmp}/init" "${REPO}/scripts/btf-init.c" ||
  die "静态编译 btf-init.c 失败（需要 libc 静态库，如 libc6-dev）"

# 2. 生成 newc cpio initramfs：/init + /dev/console + /dev/null + /sys 挂载点
#    （不依赖 devtmpfs：cpio 里直接放字符设备节点，内核才能在启动 init 前打开 /dev/console）
python3 - "${tmp}/initrd.cpio" "${tmp}/init" <<'PY'
import stat
import sys
import time

out_path, init_path = sys.argv[1], sys.argv[2]
now = int(time.time())
entries = [
    ("dev", stat.S_IFDIR | 0o755, b"", 0, 0, 2),
    ("dev/console", stat.S_IFCHR | 0o600, b"", 5, 1, 1),
    ("dev/null", stat.S_IFCHR | 0o666, b"", 1, 3, 1),
    ("sys", stat.S_IFDIR | 0o755, b"", 0, 0, 2),
    ("init", stat.S_IFREG | 0o755, open(init_path, "rb").read(), 0, 0, 1),
]

buf = bytearray()

def pad4():
    while len(buf) % 4:
        buf.append(0)

def add(name, mode, data, rmaj, rmin, nlink, ino):
    namez = name.encode() + b"\0"
    hdr = "070701" + "".join(
        f"{v:08x}"
        for v in (
            ino, mode, 0, 0, nlink, now, len(data), 0, 0, rmaj, rmin,
            len(namez), 0,
        )
    )
    buf.extend(hdr.encode("ascii"))
    buf.extend(namez)
    pad4()
    buf.extend(data)
    pad4()

for ino, (name, mode, data, rmaj, rmin, nlink) in enumerate(entries, 1):
    add(name, mode, data, rmaj, rmin, nlink, ino)

add("TRAILER!!!", 0, b"", 0, 0, 1, 0)
while len(buf) % 512:
    buf.append(0)
with open(out_path, "wb") as f:
    f.write(buf)
PY
log "initramfs 已生成"

# 3. QEMU 启动：优先 KVM，不可用时自动回退 TCG 纯软件模拟
serial="${tmp}/serial.log"
set +e
timeout 240 qemu-system-x86_64 \
  -machine q35,accel=kvm:tcg \
  -cpu qemu64 -m 512M -smp 2 \
  -nographic -no-reboot \
  -kernel "${bz}" -initrd "${tmp}/initrd.cpio" \
  -append "console=ttyS0 rdinit=/init panic=-1 loglevel=6" \
  >"${serial}" 2>&1
rc=$?
set -e

if grep -q '^X86WRT_RUNTIME_BTF_OK$' "${serial}"; then
  info="$(grep '^X86WRT_RUNTIME_BTF size=' "${serial}" | tail -1 || true)"
  log "运行期输出: ${info}"
  log "运行期校验通过：bzImage 启动后 /sys/kernel/btf/vmlinux 存在且为合法 BTF（qemu rc=${rc}）"
  exit 0
fi

echo "::error::QEMU 启动产物内核后未得到 /sys/kernel/btf/vmlinux（qemu rc=${rc}）" >&2
grep -E 'X86WRT_RUNTIME_BTF|Kernel panic|No working init|Unable to open an initial console|VFS:' "${serial}" | tail -15 >&2 || true
echo "----- 串口日志末尾 -----" >&2
tail -40 "${serial}" >&2 || true
exit 1
