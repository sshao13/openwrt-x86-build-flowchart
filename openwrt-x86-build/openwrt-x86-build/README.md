# openwrt-x86-build（内核开启 BTF）

用一条 GitHub Actions 工作流，从 OpenWrt 官方 **源码**（tag `v<版本>`）编译 x86-64 固件并自动发布 Release。
内核显式开启 **BTF**（`CONFIG_KERNEL_DEBUG_INFO_BTF=y`），编译后静态校验 `.BTF` 段与 `sysfs_btf.o`，
并尽力用 QEMU 启动刚编出的内核实测运行期 **`/sys/kernel/btf/vmlinux`**（**DaeStudio 只认这个路径**）。
DaeStudio 所需的 **TUN / bpffs / eBPF** 依赖齐全，并带 **BBRv3**（`kmod-tcp-bbr`）。
产物包含 squashfs / ext4 × UEFI / BIOS 四种组合镜像，带 nginx + LuCI、Docker、常用插件与网卡驱动。

> **为什么从 ImageBuilder 改成源码编译？**
> ImageBuilder 只消费官方预编译的 kernel 包，无法更改内核编译选项；实测官方 24.10.8 的 `tun.ko`
> 等内核模块 ELF 中没有 `.BTF` 段（官方 `config.buildinfo` 也没有 `CONFIG_KERNEL_DEBUG_INFO_BTF`），
> 即官方 x86/64 内核未开启 BTF。要让内核带 BTF，只能源码编译并把 `CONFIG_KERNEL_DEBUG_INFO_BTF=y`
> 写进 OpenWrt `.config`（内核配置里对应 `CONFIG_DEBUG_INFO_BTF=y`，pahole 由 `tools/dwarves` 自动编译）。

## 目录结构

```
openwrt-x86-build/
├── .github/workflows/build.yml        # 探测版本 → 判断是否已发布 → 缓存 → 调 build.sh
├── config/
│   ├── 25-config-common               # 25.12 公共包（"-包名" 表示从默认包移除）
│   ├── 25-config-x86_64               # 25.12 x86-64 专属包（驱动 / 微码 / BBR）
│   ├── 24-config-common               # 24.10 公共包
│   └── 24-config-x86_64               # 24.10 x86-64 专属包
├── scripts/
│   ├── detect-version.sh              # 探测系列最新稳定版（版本候选取并集 + 校验上游 git tag）
│   ├── packages-for.sh                # 合并公共 + 架构清单，处理 - 排除
│   ├── render-config.py               # 包清单 → OpenWrt .config 种子（含 BTF 选项）
│   ├── assert-config.sh               # defconfig 后校验：目标 / BTF=y / tun 与 eBPF 包 / BBRv3 / 包全部选中
│   ├── assert-btf.sh                  # 编译后静态校验：内核 .config / sysfs_btf.o / vmlinux / bzImage / tun.ko / bpffs
│   ├── assert-runtime-btf.sh          # QEMU 启动产物内核，尽力实测 /sys/kernel/btf/vmlinux（失败仅告警）
│   ├── btf-init.c                     # 备用运行期探针 C 源码（当前实测脚本改用 busybox + shell /init）
│   ├── assert-manifest.sh             # 校验包真的进了镜像
│   ├── release-notes.sh               # 生成 Release 说明
│   └── build.sh                       # 克隆源码、feeds、编译、校验、打包、发布
└── files/etc/uci-defaults/
    ├── 98-ebpf-bpf                    # dae/DaeStudio 环境：bpffs 挂载 + tun 模块自动加载
    └── 99-defaults                    # 首次启动配置：主机名 / 时区 / LAN 10.0.0.1 / nginx
```

## 快速开始

1. 在 GitHub 新建仓库，把本目录所有文件按原路径提交到默认分支（注意 `.github` 是隐藏目录，不要漏）。
2. （可选）仓库 `Settings → Secrets and variables → Actions → Variables` 新建 `ROOT_PASSWORD`，
   不设置则初始密码为 `password`。
3. `Actions → Build x86-64 firmware (BTF) → Run workflow`，选择 `25.12` 或 `24.10` 后运行。
   - 首次编译 **约 1.5–3 小时**（含工具链、内核、Docker/ Samba/ OpenVPN 等 100 多个包）；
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

1. `packages-for.sh <系列>` 合并包清单；
2. `git clone --depth 1 -b v<版本>` 克隆 `openwrt/openwrt`，`./scripts/feeds update -a && install -a`；
3. 写入 `files/` 覆盖层，并用 `openssl passwd -6` 生成只含 SHA-512 哈希的 root 密码脚本；
4. `render-config.py` 生成 `.config` 种子（x86/64 generic、rootfs 1024 MB、BTF 三元组、包清单），
   再 `make defconfig`；
5. `assert-config.sh` 校验 defconfig 结果：`CONFIG_KERNEL_DEBUG_INFO_BTF=y`、`CONFIG_DWARVES=y`、
   `CONFIG_KERNEL_DEBUG_INFO_REDUCED` 未启用，且 **tun / 透明代理 / eBPF / BBRv3** 相关包全部 `=y`；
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
| eBPF 诊断 | `kmod-nft-tproxy`、`kmod-nft-socket`、`kmod-inet-diag`、`bpftool-full` |
| BBRv3 | `kmod-tcp-bbr`（Linux 6.x 的 `tcp_bbr` 即 v3，无独立 bbr3 包），自带 `tcp_congestion_control=bbr` |

种子中的 `CONFIG_KERNEL_*` 会被 OpenWrt 的 `Kernel/Configure` 去掉 `KERNEL_` 前缀写入内核 `.config`
（见 `include/kernel-defaults.mk`），所以最终是 `CONFIG_DEBUG_INFO_BTF=y`；`tools/dwarves`（pahole）
由 `CONFIG_DEBUG_INFO_BTF` 的 `select DWARVES` 自动触发编译。

## 本地运行

需要 Linux（或 WSL）+ bash、curl、python3、openssl、git、gcc/make 等 OpenWrt 构建依赖，以及 `gh` CLI；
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
- 25.12 用 apk、24.10 用 opkg，两个系列包名不完全通用，建议分别核对。
- 不需要 Docker 时，把配置文件里「容器」整组删掉可明显缩短编译时间、缩小镜像。

## 排错

| 现象 | 原因与处理 |
| --- | --- |
| `写入 files/ 覆盖层... 89-rootpw: Not a directory` / `exit code 1` | 在 GitHub 网页建文件时把 `files/etc/uci-defaults` 误建成了**同名普通文件**（应为目录）。新版 `build.sh` 已能自动检测并修正，把仓库里的 `build.sh` 整文件覆盖后重跑即可；两个 uci-defaults 脚本已内嵌到 build.sh，不依赖仓库 `files/` 结构 |
| `detect-version.sh: line N: xx: command not found` / `exit code 127` | 仓库里的脚本被粘贴串行或混入了多余行（正常文件约 53 行、无孤立数字行）；`sed -n '20,32p' scripts/detect-version.sh` 核对，整文件用仓库版本覆盖即可 |
| 版本探测选到的不是最新（如漏了 25.12.7） | 新版脚本合并 `.versions.json` 与 `releases/` 目录取并集，再校验上游 tag；日志里出现 `跳过 vX.Y.Z` 说明该 tag 在 GitHub 上不存在，属预期 |
| `无法探测 25.12.x 的版本` | 访问 downloads.openwrt.org 或 GitHub 失败，或系列号写错（`abc` 之类）；重跑或检查系列输入 |
| 克隆失败 `Remote branch vX.Y.Z not found` | 版本 tag 不存在；检查版本号或官方是否已发版 |
| `assert-config` 报 `CONFIG_KERNEL_DEBUG_INFO_BTF 未保留` | 种子里的 `CONFIG_KERNEL_DEBUG_INFO_REDUCED` 被改回 y 或 `DEBUG_INFO` 被关；保持 `render-config.py` 原样 |
| `assert-config` 报一批 `luci-i18n-*-zh-cn` 未选中 | 25.12 的语言包是 `HIDDEN:=1` 隐藏包，不能用 `CONFIG_PACKAGE_luci-i18n-xxx-zh-cn=y` 选中；新版 `render-config.py` 已自动转成全局开关 `CONFIG_LUCI_LANG_zh_Hans=y`，`assert-config.sh` 也按开关校验——把这两个脚本整文件覆盖后重跑即可；清单里的 `luci-i18n-*-zh-cn` 行不用删 |
| `make defconfig` 打印 `recursive dependency detected`（dnsdist/snort3/knot-resolver 等） | `feeds install -a` 装进来的无关包自依赖，是上游 feed 的噪音，屏幕上仍会写 `configuration written to .config`，**不影响构建**；忽略即可，真正失败以 `assert-config` 的输出为准 |
| `assert-config` 报某包未选中 | 包名不在该版本源码/软件源或依赖冲突；按提示删改 `config/` 清单 |
| `assert-btf` 报缺少 `.BTF` / `sysfs_btf.o` | 内核没用上 BTF 或缺少 BPF/SYSFS；看 `build.log` 中 `CONFIG_DEBUG_INFO_BTF`、pahole 相关行 |
| `assert-btf` 报 `未找到 tun.ko` | `kmod-tun` 没被选中（内核 `CONFIG_TUN` 默认 not set）；确认 `config/` 清单含 `kmod-tun` |
| `assert-runtime-btf` 报缺少 qemu/busybox | 仅告警不阻塞；本地补齐用 `sudo apt-get install -y qemu-system-x86 busybox-static`，Actions 已安装 |
| `assert-runtime-btf` 未通过（WARN） | 测试脚手架问题，不影响固件；按脚本打印的串口日志排查；设 `STRICT_RUNTIME_BTF=1` 可转为硬失败 |
| 固件里 DaeStudio 体检某项不通过 | 对照上文「DaeStudio 依赖落点一览」：BTF 看 `/sys/kernel/btf/vmlinux`，tun 看 `/dev/net/tun`，bpffs 看 `/sys/fs/bpf`，BBR 看 `sysctl net.ipv4.tcp_congestion_control` |
| `make download` 失败 | 下载源网络问题；重跑即可，`~/openwrt-dl` 已缓存 |
| 编译超时 / 磁盘不足 | 去掉 Docker 整组或减少包；日志里看 `No space left on device` |
| 定时任务不重建 | 同版本 Release 已存在会跳过；手动触发一次即可强制重建 |
