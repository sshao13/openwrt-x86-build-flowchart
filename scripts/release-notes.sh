#!/usr/bin/env bash
# 用法: bash scripts/release-notes.sh <OpenWrt 版本> <sha256sums.txt> > release-notes.md
set -euo pipefail

version="${1:?version required}"
sums="${2:?sha256 file required}"

cat <<EOF
## x86wrt ${version} (BTF)

基于 OpenWrt **${version}** 官方源码（tag \`v${version}\`）编译的 x86-64 固件（generic 配置）。

### 内核与 DaeStudio 运行环境

- **启用 BTF**：\`CONFIG_KERNEL_DEBUG_INFO_BTF=y\`（\`CONFIG_KERNEL_DEBUG_INFO=y\`、\`CONFIG_KERNEL_DEBUG_INFO_REDUCED=n\`），
  vmlinux、bzImage 与 tun.ko 等内核模块均含 \`.BTF\` 段；\`sysfs_btf.o\` 已编入，
  运行期 \`/sys/kernel/btf/vmlinux\` 由内核自动注册（DaeStudio 等只认这个路径）。
  发布前在 QEMU 中尽力实测该路径；若受测试脚手架限制未通过，静态校验仍是硬保证。
- **TUN 依赖齐全**：\`kmod-tun\`（\`CONFIG_TUN=m\`，提供 \`/dev/net/tun\`）、\`kmod-nft-tproxy\`、
  \`kmod-nft-socket\`、\`kmod-nft-xfrm\`、\`kmod-inet-diag\`；开机自动加载 tun 模块并确保 \`/dev/net/tun\` 就绪。
- **eBPF 内核基线**：\`BPF_SYSCALL\`/\`BPF_JIT\`、\`CGROUPS\`+\`CGROUP_BPF\`、\`KPROBES\`+\`BPF_EVENTS\`、
  \`NET_CLS_ACT\`+\`NET_INGRESS\`/\`NET_EGRESS\`、\`XDP_SOCKETS\`（内核与模块 BTF 一并开启）。
- **bpffs**：开机自动挂载 \`/sys/fs/bpf\`（DaeStudio System Doctor 的必检项）。
- **BBRv3**：\`kmod-tcp-bbr\` + 20 个内核补丁（\`010-bbr3-*.patch\`，含自适应 LFN 容错）原地升级 \`tcp_bbr\`，
  算法名仍为 \`bbr\`，模块自带 \`net.ipv4.tcp_congestion_control=bbr\`；\`sysctl net.ipv4.tcp_bbr_lfn_loss_thresh_pct\` 可验证。
- **TCP Brutal**：第三方 \`kmod-tcp-brutal\`（apernet/tcp-brutal v1.0.3，\`brutal.ko\`），
  \`modprobe brutal\` 后 \`tcp_available_congestion_control\` 出现 \`brutal\`，可按需切换（与 bbr 并存）。
- **Shortcut-FE（支持 UDP 入站）**：3 个内核补丁（601/952/953）+ \`kmod-shortcut-fe\` / \`kmod-shortcut-fe-cm\` /
  \`kmod-fast-classifier\`，**默认不启用**（与 fw4 Software flow offloading 二选一，勿叠加）；
  需要时：\`uci set firewall.@defaults[0].shortcut_fe='1'; uci set firewall.@defaults[0].shortcut_fe_module='fast-classifier'; uci commit firewall; /etc/init.d/shortcut-fe enable; /etc/init.d/shortcut-fe start\`。
- **dae / daed**：已内置 \`kmod-tun\`、\`kmod-inet-diag\`、\`kmod-nft-tproxy\`、\`kmod-nft-socket\`、
  \`kmod-nft-offload\`、\`kmod-sched-core\`、\`kmod-sched-bpf\`、\`kmod-xdp-sockets-diag\`、
  \`v2ray-geoip\`、\`v2ray-geosite\`、\`bpftool-full\`。
- **Open-Box 依赖**：已内置 \`kmod-nft-queue\`（\`nft_queue.ko\`）、\`kmod-nft-nat\`、\`kmod-nft-xfrm\`、\`kmod-veth\`、
  \`kmod-tun\`、\`ip-full\`、\`ca-bundle\`；安装预检不再缺 \`kmod-nft-queue\`。
- **curl 使用 OpenSSL 后端**：\`CONFIG_LIBCURL_OPENSSL=y\`（关闭默认 mbedTLS），
  修复下载 GitHub Release 等 HTTPS 文件时 \`curl: (56) ssl_read returned: (-0x0000)\`。
- 开机后可现场确认：\`ls -l /sys/kernel/btf/vmlinux /dev/net/tun\`；
  \`dd if=/sys/kernel/btf/vmlinux bs=1 count=2 2>/dev/null | od -An -tx1\` 应输出 \`9f eb\`；
  \`sysctl net.ipv4.tcp_congestion_control\` 应为 \`bbr\`。
- 除上述 BTF / eBPF 基线 / 第三方内核扩展外，其余内核与软件包配置与官方同版本一致

### 默认设置

- 管理地址 \`http://10.0.0.1\`，用户 \`root\`，初始密码见仓库变量 \`ROOT_PASSWORD\`（未设置时为 \`password\`），首次登录后请立即修改
- 主机名 \`OpenWrt-X86\`，时区 \`Asia/Shanghai\`
- Web 服务 nginx + LuCI（\`luci-nginx\`），boot 分区 32 MB，rootfs 分区 2048 MB（2 GB）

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
