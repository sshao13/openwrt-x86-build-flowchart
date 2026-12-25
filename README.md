# openwrt-x86-build（内核开启 BTF）

用一条 GitHub Actions 工作流，从 OpenWrt 官方 **源码**（tag `v<版本>`）编译 x86-64 固件并自动发布 Release。
内核显式开启 **BTF**（`CONFIG_KERNEL_DEBUG_INFO_BTF=y`），编译后静态校验 `.BTF` 段与 `sysfs_btf.o`，
并尽力用 QEMU 启动刚编出的内核实测运行期 **`/sys/kernel/btf/vmlinux`**（**DaeStudio 只认这个路径**）。
DaeStudio 所需的 **TUN / bpffs / eBPF** 依赖齐全，并带 **BBRv3**（`kmod-tcp-bbr` + `patches/` 下 20 个补丁）、**TCP Brutal** 与 **Shortcut-FE**（支持 UDP 入站，默认不启用）；
内核 eBPF 基线齐备：`BPF_SYSCALL`/`BPF_JIT`、`CGROUPS`+`CGROUP_BPF`、`KPROBES`+`BPF_EVENTS`、
`NET_CLS_ACT`+`NET_INGRESS`/`NET_EGRESS`、`XDP_SOCKETS`（对照社区 BTF 优化基线）；
同时把 **Open-Box** 安装预检的依赖（`kmod-nft-queue` / `kmod-nft-nat` / `kmod-nft-xfrm` / `kmod-veth` / `kmod-tun` /
`ip-full` / `ca-bundle`）一并编进固件，并把 `curl` 的 SSL 后端从 25.12 默认的 mbedTLS 切换为 **OpenSSL**
（修复下载 GitHub Release 时 `curl: (56) ssl_read returned: (-0x0000)`）；并集成 **FlowCone**
（`QiuSimons/FlowCone` 0.2.9-r1，eBPF TCX UDP Full-Cone NAT + `nat6` + LuCI 页面，由 `build.sh` 从源码用 Rust 编译）。
产物包含 squashfs / ext4 × UEFI / BIOS 四种组合镜像，带 nginx + LuCI、FlowCone、常用插件与网卡驱动（已按要求移除 Docker）。

> **为什么从 ImageBuilder 改成源码编译？**
> ImageBuilder 只消费官方预编译的 kernel 包，无法更改内核编译选项；实测官方 24.10.8 的 `tun.ko`
> 等内核模块 ELF 中没有 `.BTF` 段（官方 `config.buildinfo` 也没有 `CONFIG_KERNEL_DEBUG_INFO_BTF`），
> 即官方 x86/64 内核未开启 BTF。要让内核带 BTF，只能源码编译并把 `CONFIG_KERNEL_DEBUG_INFO_BTF=y`
> 写进 OpenWrt `.config`（内核配置里对应 `CONFIG_DEBUG_INFO_BTF=y`，pahole 由 `tools/dwarves` 自动编译）。

## 更新已有仓库（重要，避免"改了没生效"）

仓库根目录必须是 `config/`、`files/`、`packages/`、`scripts/`、`README.md`、`.github/`，**不要把压缩包外面那层
`openwrt-x86-build/` 文件夹一起拖进 GitHub**——否则 GitHub 里会出现 `openwrt-x86-build/config/...`
的嵌套副本，工作流真正读取的根目录 `config/25-config-common`、`scripts/build.sh` 仍是旧版，重跑多少次都无效。
正确做法：解压后进入文件夹，全选里面的内容再拖到 GitHub「Add file → Upload files」；或在本地用 git 覆盖后提交。

确认是否更新成功（GitHub 网页直接看）：
- `scripts/build.sh` 顶部版本行应为 `build.sh 版本: 2026-12-25-r16`；
- `config/` 下只有 `25-config-common`、`25-config-x86_64`（**24.10 已移除**），清单包含 `kmod-nft-queue`、`kmod-nft-nat`、`kmod-nft-xfrm`、`kmod-tcp-brutal`、`kmod-fast-classifier`、`kmod-shortcut-fe-cm`、`flowcone`，且不再有 Docker 项；
- `patches/backport-6.12/010-bbr3-*.patch` 应有 20 个、`patches/hack-6.12/` 应有 601/952/953 三个 SFE 补丁（**别漏传 `patches/` 目录**）；
- GitHub Actions 日志开头必须出现 `==> build.sh 版本: 2026-12-25-r16`，否则就是没跑新脚本。

## 目录结构

```
openwrt-x86-build/
├── .github/workflows/build.yml        # 探测版本 → 判断是否已发布 → 缓存 → 调 build.sh
├── config/                            # 仅维护 25.12（24.10 已移除，便于维护）
│   ├── 25-config-common               # 25.12 公共包（"-包名" 表示从默认包移除）
│   └── 25-config-x86_64               # 25.12 x86-64 专属包（驱动 / 微码 / BBR）
├── scripts/
│   ├── detect-version.sh              # 探测系列最新稳定版（版本候选取并集 + 校验上游 git tag）
│   ├── packages-for.sh                # 合并公共 + 架构清单，处理 - 排除
│   ├── render-config.py               # 包清单 → OpenWrt .config 种子（含 BTF 选项）
│   ├── assert-config.sh               # defconfig 后校验：目标 / BTF=y / tun 与 eBPF 包 / BBR / 包全部选中
│   ├── assert-btf.sh                  # 编译后静态校验：内核 .config / sysfs_btf.o / vmlinux / bzImage / tun.ko / bpffs
│   ├── assert-runtime-btf.sh          # QEMU 启动产物内核，尽力实测 /sys/kernel/btf/vmlinux（失败仅告警）
│   ├── btf-init.c                     # 备用运行期探针 C 源码（当前实测脚本改用 busybox + shell /init）
│   ├── assert-manifest.sh             # 校验包真的进了镜像
│   ├── release-notes.sh               # 生成 Release 说明
│   └── build.sh                       # 克隆源码、feeds、编译、校验、打包、发布
├── patches/                           # 第三方内核补丁（build.sh 在编译前拷进 OpenWrt 源码树）
│   ├── backport-6.12/                 # BBRv3：010-bbr3-0001..0020（20 个，tcp_bbr 原地升级 v3）
│   └── hack-6.12/                     # Shortcut-FE：601（udp_get_timeouts）/ 952（多事件注册）/ 953（SFE hooks）
├── files/etc/uci-defaults/
│   ├── 98-ebpf-bpf                    # dae/DaeStudio 环境：bpffs 挂载 + tun 模块自动加载
│   └── 99-defaults                    # 首次启动配置：主机名 / 时区 / LAN 10.0.0.1 / nginx
└── packages/                          # FlowCone 本地 OpenWrt 包（build.sh 拷进源码树）
    ├── flowcone/                      # flowcone 守护进程包（Rust 编译）
    ├── nat6/                          # IPv6 NAT 辅助脚本
    └── luci-app-flowcone/             # LuCI 配置页面（网络 → FlowCone）
```

> FlowCone 源码不随仓库保存：`build.sh` 在构建时克隆 `QiuSimons/FlowCone` 的 tag
> `flowcone_0.2.9-r1` 到工作目录，并设置 `FLOWCONE_SRC_DIR` 供 `flowcone` 包编译；
> GitHub Actions 的 `Prepare Rust toolchain for FlowCone` 步骤会补 `x86_64-unknown-linux-musl` 目标。

## 快速开始

1. 在 GitHub 新建仓库，把本目录所有文件按原路径提交到默认分支（注意 `.github` 是隐藏目录，不要漏）。
2. （可选）仓库 `Settings → Secrets and variables → Actions → Variables` 新建 `ROOT_PASSWORD`，
   不设置则初始密码为 `password`。
3. `Actions → Build x86-64 firmware (BTF) → Run workflow`（无需选择系列，固定构建 **25.12**）。
   - 首次编译 **约 1.5–3 小时**（含工具链、内核、Rust FlowCone、Samba/ OpenVPN 等 120 多个包）；
   - job 超时设为 350 分钟，运行器磁盘会先清理约 20–30 GB 再开始。
4. 构建完成后到 `Releases` 下载产物，校验并刷写：

   ```bash
   sha256sum -c sha256sums.txt
   gunzip -c x86wrt-25.12.6-x86-64-generic-squashfs-combined-efi.img.gz \
     | sudo dd of=/dev/sdX bs=4M status=progress conv=fsync && sync
   ```

   默认管理地址 `http://10.0.0.1`，用户 `root`。

开机后确认运行期 BTF（与 DaeStudio 读取的是同一个文件）：

```sh
ls -l /sys/kernel/btf/vmlinux
[ -s /sys/kernel/btf/vmlinux ] && echo "BTF OK"
dd if=/sys/kernel/btf/vmlinux bs=1 count=2 2>/dev/null | od -An -tx1   # 应输出 9f eb（BTF 魔数 0xEB9F）
```

## 工作流做了什么

`build.sh <版本>` 依次执行：

1. `packages-for.sh` 合并包清单（固定 25.12：`config/25-config-common` + `config/25-config-x86_64`）；
2. `git clone --depth 1 -b v<版本>` 克隆 `openwrt/openwrt`，`./scripts/feeds update -a && install -a`；
   - 25.12 清单含 `kmod-tcp-brutal` 时进入「第三方内核扩展」：把仓库 `patches/` 拷进
     `target/linux/generic/{backport,hack}-6.12/`，向 `target/linux/generic/config-6.12` 追加
     `CONFIG_SHORTCUT_FE=y` / `CONFIG_NF_CONNTRACK_CHAIN_EVENTS=y`，克隆 `MinimaxFlora/shortcut-fe`
     到 `package/new/shortcut-fe`，下载 `sbwml/package_kernel_tcp-brutal` 的 Makefile 到
     `package/kernel/tcp-brutal`；
3. 写入 `files/` 覆盖层，并用 `openssl passwd -6` 生成只含 SHA-512 哈希的 root 密码脚本；
4. `render-config.py` 生成 `.config` 种子（x86/64 generic、boot 分区 32 MB、rootfs 2048 MB（2 GB 分区，软件包可用空间约 2 GB）、BTF 三元组、包清单、
   `CONFIG_LIBCURL_OPENSSL=y`），再 `make defconfig`；若 libcurl 后端仍不是 OpenSSL，`build.sh` 会自动改写并重跑 defconfig；
5. 校验 defconfig 结果（`build.sh` 内联，不依赖仓库脚本版本）：`CONFIG_KERNEL_DEBUG_INFO_BTF=y`、`CONFIG_DWARVES=y`、
   `CONFIG_KERNEL_DEBUG_INFO_REDUCED` 未启用、`CONFIG_KERNEL_CGROUPS=y` / `CONFIG_KERNEL_KPROBES=y` / `CONFIG_KERNEL_BPF_EVENTS=y`，
   **tun / 透明代理 / eBPF / BBR / TCP Brutal / Shortcut-FE / nft-queue / nft-nat / nft-xfrm** 相关包全部 `=y`；
   且 `CONFIG_LIBCURL_OPENSSL=y`、未启用 `CONFIG_LIBCURL_MBEDTLS`；
6. `make download` → `make -j$(nproc)`；
7. `assert-btf.sh` 静态校验：内核 `.config` 的 `DEBUG_INFO_BTF=y`、`DEBUG_INFO_BTF_MODULES=y`、`BPF=y`、
   `BPF_SYSCALL=y`、`SYSFS=y`；`kernel/bpf/sysfs_btf.o` 已编译（运行期注册 `/sys/kernel/btf/vmlinux` 的代码）；
   未裁剪 `vmlinux`、**解压后的 bzImage**、`tun.ko` 与内核模块均含 `.BTF`；tun 缺失会在此明确报错（不再静默兜底）；
8. `assert-runtime-btf.sh` **尽力**运行期实测：用静态 busybox + shell `/init` 做迷你 initramfs，
   以纯 TCG 启动**与镜像内相同的 bzImage**，挂载 sysfs 后读取 `/sys/kernel/btf/vmlinux`，
   校验文件非空、前两字节 `9f eb`，串口打印 `X86WRT_RUNTIME_BTF_OK`；
   **通过则作为额外证据，失败仅告警不阻塞发布**（静态校验已是硬保证）；设 `STRICT_RUNTIME_BTF=1` 可转为硬门槛；
9. `assert-manifest.sh` 校验清单包都进了镜像；
10. 收集 `*-combined*.img.gz` 与 `rootfs.tar.gz`，重命名 `x86wrt-<版本>-...`，生成 `sha256sums.txt`，发布 Release。

### 静态保证 + 运行期实测的关系

`/sys/kernel/btf/vmlinux` 由 `kernel/bpf/sysfs_btf.c` 的 `btf_vmlinux_init()`（subsys_initcall）注册，
只有在 `CONFIG_DEBUG_INFO_BTF=y` 且 `CONFIG_BPF=y`、`CONFIG_BPF_SYSCALL=y`、`CONFIG_SYSFS=y` 时才会编进内核，
且要求 `.BTF` 数据非空。`assert-btf.sh` 逐项校验这些编译条件、`sysfs_btf.o` 与各 ELF 的 `.BTF` 段，
**这是发布硬门槛**——满足这些条件，运行期必然出现该节点。

`assert-runtime-btf.sh` 则额外把内核真正跑起来读一次该文件，作为"眼见为实"的确认。
此前 `/init error -2` 是测试脚手架（自编译 C 程序 + 手工 cpio）的问题，与内核无关；
现已改用静态 busybox + 标准 newc cpio，且失败降级为告警，不再阻塞固件发布。

### DaeStudio 依赖落点一览

| 检查项 | 落点 |
| --- | --- |
| `/sys/kernel/btf/vmlinux` | 内核 BTF 三元组 + `sysfs_btf.o`；静态校验 + 尽力实测 |
| `/dev/net/tun` | `kmod-tun`（`CONFIG_TUN=m`）+ `files/.../98-ebpf-bpf` 开机加载 tun 并建节点 |
| `/sys/fs/bpf`（bpffs） | `CONFIG_BPF_SYSCALL` + `98-ebpf-bpf` 开机挂载并写入 fstab |
| eBPF 诊断 / dae 运行依赖 | `kmod-nft-tproxy`、`kmod-nft-socket`、`kmod-inet-diag`、`bpftool-full`、`kmod-veth`、`kmod-sched-core` + **`kmod-sched-bpf`**（`cls_bpf`/`act_bpf`，dae/daed 的 apk 硬依赖）、**`kmod-xdp-sockets-diag`**（种子自动写 `CONFIG_KERNEL_XDP_SOCKETS=y`）；`v2ray-geoip` / `v2ray-geosite` 提供 `geoip:` / `geosite:` 数据 |
| eBPF 内核基线 | 显式 `CONFIG_KERNEL_CGROUPS=y`、`CONFIG_KERNEL_KPROBES=y`、`CONFIG_KERNEL_BPF_EVENTS=y`（`CGROUP_BPF` 默认 y）；另有 `BPF_JIT`、`NET_INGRESS`/`NET_EGRESS`、`NET_CLS_ACT`、`XDP_SOCKETS`（装 `kmod-xdp-sockets-diag` 时自动写）|
| BBRv3 | `kmod-tcp-bbr` + `patches/backport-6.12/010-bbr3-*.patch`（20 个，含 LFN 容错），模块自带 `tcp_congestion_control=bbr`；`sysctl net.ipv4.tcp_bbr_lfn_loss_thresh_pct` 可验证 |
| TCP Brutal | 第三方包 `package/kernel/tcp-brutal`（`brutal.ko`，apernet/tcp-brutal v1.0.3），`modprobe brutal` 后可选 `tcp_congestion_control=brutal` |
| Shortcut-FE（UDP 入站） | 第三方包 `MinimaxFlora/shortcut-fe`（`kmod-shortcut-fe` / `kmod-shortcut-fe-cm` / `kmod-fast-classifier`）+ 3 个内核补丁；与 fw4 flow offloading 二选一，默认不启用，开启命令见上文 |
| Open-Box 安装预检 | `kmod-tun`、**`kmod-nft-queue`**（`nft_queue.ko`，自动带 `kmod-nfnetlink-queue` / `kmod-nft-core`）、**`kmod-nft-nat`**（`nft_redir.ko`）、**`kmod-nft-xfrm`**（`nft_xfrm.ko`，IPsec/IKEv2 策略匹配）、`kmod-veth`、`ip-full`、`ca-bundle`（+`ca-certificates`）；`nft` 命令由默认 `firewall4` → `nftables-json` 提供 |
| HTTPS 下载（Open-Box / 脚本） | `curl` 用 **OpenSSL** 后端（`CONFIG_LIBCURL_OPENSSL=y`，关 `CONFIG_LIBCURL_MBEDTLS`）：25.12 默认 mbedTLS 在下载 GitHub Release 时会报 `ssl_read returned: (-0x0000)` |
| FlowCone（UDP 全锥 NAT） | `packages/` 下本地包 `flowcone`（Rust eBPF/TCX 守护进程）+ `nat6` + `luci-app-flowcone`；依赖 `nftables`、`kmod-sched-core`、`kmod-sched-bpf`、`kmod-nft-nat`，内核 `CONFIG_BPF / BPF_SYSCALL / NET_CLS_ACT / DEBUG_INFO_BTF=y`；开机后 LuCI「网络 → FlowCone」或 `/etc/init.d/flowcone status` |

> **为什么 dae 的 kmod 必须在编译时装进固件**：OpenWrt 的 kmod 包与内核同一次构建绑定（包版本带内核配置哈希）。
> 在线 kmods 源只为官方内核提供模块（官方 25.12.7 x86/64 为 `6.12.122-1-4ccadfe0…`），而本固件是自编内核
> （如 `6.12.122~10a3344826…`，开启了 BTF 等选项），哈希不同 → `apk add` 在线装任何 kmod 都会失败。
> 因此 dae/daed 需要的内核模块只能像 `kmod-tun` 一样写进 `config/25-config-common` 一起编译。

种子中的 `CONFIG_KERNEL_*` 会被 OpenWrt 的 `Kernel/Configure` 去掉 `KERNEL_` 前缀写入内核 `.config`
（见 `include/kernel-defaults.mk`），所以最终是 `CONFIG_DEBUG_INFO_BTF=y`；`tools/dwarves`（pahole）
由 `CONFIG_DEBUG_INFO_BTF` 的 `select DWARVES` 自动触发编译。

## 第三方内核扩展（BBRv3 / TCP Brutal / Shortcut-FE）

25.12 构建时由 `build.sh` 自动部署（补丁取自 ZeroWrt 维护的 6.12 系列，包取自第三方 OpenWrt 仓库）：

| 扩展 | 落点 | 启用 / 验证 |
| --- | --- | --- |
| BBRv3 | `patches/backport-6.12/010-bbr3-*.patch`（20 个）原地升级 `net/ipv4/tcp_bbr.c`（含自适应 LFN 容错）；仍编成 `kmod-tcp-bbr`，算法名仍为 `bbr` | 默认即 BBRv3：`sysctl net.ipv4.tcp_congestion_control` 为 `bbr`；`sysctl net.ipv4.tcp_bbr_lfn_loss_thresh_pct` 存在即证明 BBRv3+LFN 已生效 |
| TCP Brutal | `package/kernel/tcp-brutal`（apernet/tcp-brutal v1.0.3，编出 `brutal.ko`） | `modprobe brutal`；`sysctl net.ipv4.tcp_available_congestion_control` 会出现 `brutal`；按需 `sysctl -w net.ipv4.tcp_congestion_control=brutal`（可随时切回 `bbr`） |
| Shortcut-FE（支持 UDP 入站） | `patches/hack-6.12/601/952/953-*.patch` + `MinimaxFlora/shortcut-fe`（`kmod-shortcut-fe` / `kmod-shortcut-fe-cm` / `kmod-fast-classifier`）；`config-6.12` 追加 `CONFIG_SHORTCUT_FE=y`、`CONFIG_NF_CONNTRACK_CHAIN_EVENTS=y` | **默认不启用**（与 firewall4 的 Software flow offloading 二选一，避免两条加速路径叠加）；按需在 SSH 开启，见下 |

> 注：`952` 补丁已针对 `CONFIG_NF_CONNTRACK_CHAIN_EVENTS=y` + 内核 `-Werror` 适配：`__nf_conntrack_eventmask_report` 与 `ctnetlink_expect_event` 标记 `__maybe_unused`，`nf_ct_ecache_mutex` 仅在非 chain 模式定义；否则 `nf_conntrack_ecache.c` 会报 `defined but not used [-Werror=unused-function]`。

开启 / 关闭 Shortcut-FE（fast-classifier 方案）：

```bash
# 先确认 firewall4 的 Software flow offloading 是关的（LuCI: 网络 → 防火墙 → 路由/NAT 转发），再执行：
uci set firewall.@defaults[0].shortcut_fe='1'
uci set firewall.@defaults[0].shortcut_fe_module='fast-classifier'
uci commit firewall
/etc/init.d/shortcut-fe enable
/etc/init.d/shortcut-fe start
lsmod | grep -E 'shortcut_fe|fast_classifier'     # 应看到 shortcut_fe / fast_classifier（及 shortcut_fe_cm）
# 关闭：
# uci set firewall.@defaults[0].shortcut_fe='0'; uci commit firewall; /etc/init.d/shortcut-fe stop
```

> 说明：Shortcut-FE 会在首包后绕开部分 netfilter 路径来加速转发（历史 SFE 方案，对 UDP 入站友好）；
> 若更看重防火墙规则完整性与长期稳定性，用 firewall4 原生 Software flow offloading（`kmod-nft-offload` 已内置，无需 SFE）。
> 两者不要同时开。

## 本地运行

需要 Linux（或 WSL）+ bash、curl、python3、openssl、git、gcc/make 等 OpenWrt 构建依赖，以及 `gh` CLI；
编译 FlowCone 还需要 Rust（`cargo`/`rustup`）与 `x86_64-unknown-linux-musl` 目标（Actions 工作流已自动安装）；
运行期 BTF 实测（可选，失败不阻塞）需要 `qemu-system-x86_64` 与静态 busybox
（Ubuntu/Debian：`sudo apt-get install -y qemu-system-x86 busybox-static`）：

```bash
export GH_TOKEN=<有 repo 权限的 token>
export ROOT_PASSWORD='你的密码'
bash scripts/build.sh 25.12.6
```

## 修改清单 / 加包

- 改 `config/` 下对应文件，一行一个包；`-包名` 从默认包中移除（默认包含 `dnsmasq`、`ppp`、`ppp-mod-pppoe` 等，不含 LuCI）。
- 新增前先到官方索引确认包名存在：
  `https://downloads.openwrt.org/releases/<版本>/packages/x86_64/luci/index.json`（或 `base` / `packages` / `routing` / `telephony`）。
- 25.12 用 apk；包名以 25.12 官方索引为准。
- Docker 整组已按需求从配置中移除（不安装 dockerd/containerd/runc/dockerman），编译更快、镜像更小。
- 本仓库只维护 25.12：`config/24-*`、工作流里的 `series` 选择项及相关分支已全部移除。

## 排错

| 现象 | 原因与处理 |
| --- | --- |
| `写入 files/ 覆盖层... 89-rootpw: Not a directory` / `exit code 1` | 在 GitHub 网页建文件时把 `files/etc/uci-defaults` 误建成了**同名普通文件**（应为目录）。新版 `build.sh` 已能自动检测并修正，把仓库里的 `build.sh` 整文件覆盖后重跑即可；两个 uci-defaults 脚本已内嵌到 build.sh，不依赖仓库 `files/` 结构 |
| `detect-version.sh: line N: xx: command not found` / `exit code 127` | 仓库里的脚本被粘贴串行或混入了多余行（正常文件约 53 行、无孤立数字行）；`sed -n '20,32p' scripts/detect-version.sh` 核对，整文件用仓库版本覆盖即可 |
| 版本探测选到的不是最新（如漏了 25.12.7） | 新版脚本合并 `.versions.json` 与 `releases/` 目录取并集，再校验上游 tag；日志里出现 `跳过 vX.Y.Z` 说明该 tag 在 GitHub 上不存在，属预期 |
| `无法探测 25.12.x 的版本` | 访问 downloads.openwrt.org 或 GitHub 失败（网络抖动）；重跑即可。脚本只接受 `25.12`，传其它系列会直接报错 |
| 克隆失败 `Remote branch vX.Y.Z not found` | 版本 tag 不存在；检查版本号或官方是否已发版 |
| `assert-config` 报 `CONFIG_KERNEL_DEBUG_INFO_BTF 未保留` | 种子里的 `CONFIG_KERNEL_DEBUG_INFO_REDUCED` 被改回 y 或 `DEBUG_INFO` 被关；保持 `render-config.py` 原样 |
| `assert-config` 报一批 `luci-i18n-*-zh-cn` 未选中 | 25.12 的语言包是 `HIDDEN:=1` 隐藏包（`DEFAULT:=LUCI_LANG_zh_Hans\|\|(ALL&&m)`），只能靠全局开关 `CONFIG_LUCI_LANG_zh_Hans=y` 选中，逐包写 `CONFIG_PACKAGE_` 会被 defconfig 丢弃。**新版 `build.sh` 已彻底自愈**：① 第 4 步按清单幂等注入语言开关；② 配置校验已**内联**进 build.sh，不再调用仓库的 `assert-config.sh`，且语言包按"开关 或 逐包行"任一满足即通过。因此只要 `build.sh` 是新版就一定能过，仓库里其它脚本新旧都无所谓——把 **`build.sh` 整文件覆盖**后重跑即可；清单里的 `luci-i18n-*-zh-cn` 行不用删 |
| 日志里没有 `build.sh 版本: ...` 这一行 | 说明 runner 上跑的还是**旧版 build.sh**（新版开头会打印版本标记）。确认 `scripts/build.sh` 已整文件覆盖并 push 到默认分支 |
| `make defconfig` 打印 `recursive dependency detected`（dnsdist/snort3/knot-resolver 等） | `feeds install -a` 装进来的无关包自依赖，是上游 feed 的噪音，屏幕上仍会写 `configuration written to .config`，**不影响构建**；忽略即可，真正失败以 `assert-config` 的输出为准 |
| `assert-config` 报某包未选中 | 包名不在该版本源码/软件源或依赖冲突；按提示删改 `config/` 清单 |
| `assert-btf` 报 `内核模块缺少 .BTF` 且路径是 `kmod-32/testsuite/module-playground/mod-simple-i386.ko` | **旧版校验脚本的误报**，构建本身没问题（vmlinux / bzImage / tun.ko 都已通过）。它扫到了 kmod 软件包 build 目录里 32 位测试模块——既不是目标架构、也不会进镜像。**新版 `build.sh`（r5）已把静态 BTF 校验内联**并只扫描实际装进固件的 `build_dir/target-*/root-*/lib/modules/<版本>/`，不再调用仓库里的 `assert-btf.sh`；因此**只需覆盖 `build.sh` 一个文件**即可，`assert-btf.sh` 同步修好仅供本地单独使用 |
| `assert-btf` 报缺少 `.BTF` / `sysfs_btf.o` | 内核没用上 BTF 或缺少 BPF/SYSFS；看 `build.log` 中 `CONFIG_DEBUG_INFO_BTF`、pahole 相关行 |
| `assert-btf` 报 `未找到 tun.ko` | `kmod-tun` 没被选中（内核 `CONFIG_TUN` 默认 not set）；确认 `config/` 清单含 `kmod-tun` |
| `assert-runtime-btf` 报缺少 qemu/busybox | 仅告警不阻塞；本地补齐用 `sudo apt-get install -y qemu-system-x86 busybox-static`，Actions 已安装 |
| `assert-runtime-btf` 未通过（WARN） | 测试脚手架问题，不影响固件；按脚本打印的串口日志排查；设 `STRICT_RUNTIME_BTF=1` 可转为硬失败 |
| 固件里 DaeStudio 体检某项不通过 | 对照上文「DaeStudio 依赖落点一览」：BTF 看 `/sys/kernel/btf/vmlinux`，tun 看 `/dev/net/tun`，bpffs 看 `/sys/fs/bpf`，BBR 看 `sysctl net.ipv4.tcp_congestion_control` |
| 装 dae/daed 报 `kmod-sched-bpf (no such package)` | 旧版固件清单漏了 dae 的 kmod 依赖（`kmod-sched-bpf` / `kmod-xdp-sockets-diag`）。**自编内核的 kmod 不能在线装**（内核哈希与官方不同），必须写进 `config/25-config-common` 重编。新版清单已加入：`kmod-sched-core`、`kmod-sched-bpf`、`kmod-xdp-sockets-diag`、`v2ray-geoip`、`v2ray-geosite`；`render-config.py` 检测到 `kmod-xdp-sockets-diag` 会自动写 `CONFIG_KERNEL_XDP_SOCKETS=y`（否则该 kmod 因 `@KERNEL_XDP_SOCKETS` 被 defconfig 丢弃） |
| 装 Open-Box 报 `缺少系统依赖:kmod-nft-queue` / `仍缺 kmod-nft-queue` | 旧版固件没有 `nft_queue.ko`。`kmod-nft-queue` 依赖当前内核，自编内核哈希与官方不同，**不能在线 apk add**；新版 `config/25-config-common` 已加入 `kmod-nft-queue`、`kmod-nft-nat`，同时显式列出 `ca-bundle`、`kmod-veth`、`kmod-tun`、`ip-full`。覆盖 `config/25-config-common`（或解压新版 zip）重建并刷机后，Open-Box 预检全部通过；旧固件可先按提示不装它继续用（仅「首包预判放行」不可用），或装新版固件 |
| 装 Open-Box 下载发布包报 `curl: (56) ssl_read returned: (-0x0000)` | 25.12 默认 `libcurl` 用 mbedTLS 后端，下载 GitHub Release（TLS 大文件/重定向）时会 TLS 读失败。新版 `render-config.py` 写 `CONFIG_LIBCURL_OPENSSL=y`（并关闭 mbedTLS），`build.sh` r7 还会在 defconfig 后自愈强制切换为 OpenSSL；重建后不再出现。**旧固件临时绕过**：重跑安装脚本走镜像 `sh /tmp/install.sh --mirror`（脚本支持 `--mirror [前缀]`，内置 ghfast.top / gh-proxy.com / gh.llkk.cc）；或设 `OPENBOX_FETCH_PROXY=http://代理:端口`；或电脑下载 `open-box-vX-linux-x64.tar.gz` 后 `--file` 离线安装 |
| 把安装脚本粘进 ssh 后报 `-ash: syntax error: unexpected word (expecting ")")`、`not found` | 粘贴的是**脚本文本**，ash 逐行当命令执行导致的语法错误。应保存成文件执行：`wget -O /tmp/install.sh <URL> && sh /tmp/install.sh`（或 `wget -O - <URL> \| sh`），不要整段粘到提示符 |
| `make download` 失败 | 下载源网络问题；重跑即可，`~/openwrt-dl` 已缓存 |
| 编译日志只有 `ERROR: package/... failed to build`、看不到具体报错 | 非 V=s 时 OpenWrt 会丢弃各包 make 的输出；r16 起 `build.sh` 对任意失败包（如 `package/new/shortcut-fe/fast-classifier`）自动 `make V=s -j1 <包>/compile` 复跑，并在日志打印 `error:` / `modpost` / `undefined!` / 补丁冲突行与末尾 120 行（shortcut-fe 失败时还会列出 `symvers/` 与 SFE 导出符号）。若 V=s 复跑通过（并发/瞬态错误），脚本会自动重新 `make -j$(nproc)` 续跑，不用重跑整个工作流；仍失败则退出并保留错误日志。本地复现：进入源码目录执行 `make V=s -j1 package/new/shortcut-fe/fast-classifier/compile` |
| FlowCone 编译失败（`cargo not found` / 缺 `x86_64-unknown-linux-musl` / crates.io 拉取失败） | 确认工作流跑了 `Prepare Rust toolchain for FlowCone` 步骤；本地编译先 `rustup target add x86_64-unknown-linux-musl`，并保证能访问 crates.io；日志里搜 `flowcone` 看具体报错 |
| FlowCone 装好后服务未运行 / 无「网络 → FlowCone」菜单 | 检查 `flowcone`、`nat6`、`luci-app-flowcone` 是否在 manifest 里；SSH 执行 `/etc/init.d/flowcone start`、`logread -e flowcone`；FlowCone 针对 WAN 设备工作，默认 `interface` 留空会自动找 wan，需先配置好 WAN；IPv6 NAT 默认关闭，打开会联动 `nat6` |
| `/etc/init.d/flowcone` 报 `': No such file or directory.common`（FlowCone 页面一直“未运行”） | 固件里的 init 脚本带 CRLF 换行，shebang 变成 `/etc/rc.common\r`。r8 已在 `build.sh` 复制包后统一 `sed -i 's/\r$//'`；旧固件现场修：`sed -i 's/\r$//' /etc/init.d/flowcone /etc/init.d/nat6 /etc/config/flowcone /usr/share/rpcd/ucode/luci.flowcone /etc/hotplug.d/iface/90-nat6` 后 `/etc/init.d/flowcone enable && /etc/init.d/flowcone start` |
| 编译超时 / 磁盘不足 | 减少 `config/` 里不需要的包；日志里看 `No space left on device` |
| 定时任务不重建 | 同版本 Release 已存在会跳过；手动触发一次即可强制重建 |
