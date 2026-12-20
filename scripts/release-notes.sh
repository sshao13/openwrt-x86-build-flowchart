#!/usr/bin/env bash
# 用法: bash scripts/release-notes.sh <OpenWrt 版本> <sha256sums.txt> > release-notes.md
set -euo pipefail

version="${1:?version required}"
sums="${2:?sha256 file required}"

cat <<EOF
## x86wrt ${version} (BTF)

基于 OpenWrt **${version}** 官方源码（tag \`v${version}\`）编译的 x86-64 固件（generic 配置）。

### 内核

- **启用 BTF**：\`CONFIG_KERNEL_DEBUG_INFO_BTF=y\`（\`CONFIG_KERNEL_DEBUG_INFO=y\`、\`CONFIG_KERNEL_DEBUG_INFO_REDUCED=n\`），
  vmlinux、bzImage 与内核模块均含 \`.BTF\` 段；发布前已在 QEMU 中实际启动该 bzImage，
  确认运行期 \`/sys/kernel/btf/vmlinux\` 存在且为合法 BTF（DaeStudio 等只认这个路径）
- 开机后可这样确认：\`ls -l /sys/kernel/btf/vmlinux\`；\`dd if=/sys/kernel/btf/vmlinux bs=1 count=2 2>/dev/null | od -An -tx1\` 应输出 \`9f eb\`
- 其余内核 / 软件包配置与官方同版本一致

### 默认设置

- 管理地址 \`http://10.0.0.1\`，用户 \`root\`，初始密码见仓库变量 \`ROOT_PASSWORD\`（未设置时为 \`password\`），首次登录后请立即修改
- 主机名 \`OpenWrt-X86\`，时区 \`Asia/Shanghai\`
- Web 服务 nginx + LuCI（\`luci-nginx\`），rootfs 分区 1024 MB

### 产物说明

| 文件 | 说明 |
| --- | --- |
| \`x86wrt-${version}-x86-64-generic-squashfs-combined-efi.img.gz\` | UEFI 启动 + 只读 squashfs（推荐首选） |
| \`x86wrt-${version}-x86-64-generic-squashfs-combined.img.gz\` | 传统 BIOS 启动 + squashfs |
| \`x86wrt-${version}-x86-64-generic-ext4-combined-efi.img.gz\` | UEFI 启动 + 可写 ext4 |
| \`x86wrt-${version}-x86-64-generic-ext4-combined.img.gz\` | 传统 BIOS 启动 + ext4 |
| \`x86wrt-${version}-x86-64-generic-rootfs.tar.gz\` | 根文件系统（容器 / LXC） |
| \`x86wrt-${version}-x86-64.manifest\` | 已安装软件包与版本清单 |
| \`sha256sums.txt\` | 全部产物的 SHA256 |

### 校验与刷写

\`\`\`bash
sha256sum -c sha256sums.txt
# /dev/sdX 换成 U 盘设备，执行前先用 lsblk 核对容量与型号
gunzip -c x86wrt-${version}-x86-64-generic-squashfs-combined-efi.img.gz \\
  | sudo dd of=/dev/sdX bs=4M status=progress conv=fsync
sync
\`\`\`

### SHA256

\`\`\`
$(cat "${sums}")
\`\`\`
EOF
