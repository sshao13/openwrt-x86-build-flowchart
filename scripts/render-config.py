#!/usr/bin/env python3
"""把 config/<系列>-config-* 的包清单渲染成 OpenWrt 源码构建的 .config 种子。

用法: python3 scripts/render-config.py <packages.txt> > openwrt/.config
      （packages.txt 由 scripts/packages-for.sh <系列> 生成，一行一个包，"包名" 选中、"-包名" 排除）

种子只写"必须显式指定"的项：x86/64 generic、分区大小、内核 BTF、eBPF 基线（cgroups/kprobes/BPF_EVENTS）、语言开关、包清单；
其余依赖、默认包、工具链项交给 `make defconfig` 补齐。

关于 luci-i18n-*-zh-cn 语言包（重要，25.12 的机制）：
  在 OpenWrt 25.12 的 luci.mk 里，语言包是 HIDDEN:=1 的隐藏包，
  用 CONFIG_PACKAGE_luci-i18n-xxx-zh-cn=y 写了也会被 defconfig 忽略（表现为"未选中"）。
  正确的开关是全局语言选项 CONFIG_LUCI_LANG_zh_Hans=y：
  选中它之后，所有已选中 LuCI 组件的简体中文翻译会自动拉起。
  因此本脚本把清单里的 luci-i18n-*-zh-cn / -zh-tw 转换成对应的语言开关，
  不再逐包写 CONFIG_PACKAGE_。

关于 dae / DaeStudio 需要的三样东西，说明落点（避免写出被 defconfig 忽略的符号）：
  - 内核 BTF：这里写 CONFIG_KERNEL_DEBUG_INFO_BTF=y（并显式关掉 DEBUG_INFO_REDUCED，
    因为它在 OpenWrt 里默认 y、会与 BTF 冲突）。BTF_MODULES 是 def_bool y 自动跟随。
  - eBPF 运行期：CONFIG_BPF / CONFIG_BPF_SYSCALL / CONFIG_SYSFS 在官方
    target/linux/generic/config-6.12 里默认已是 y，无需（也不能）在顶层 .config 覆盖。
  - TUN 设备：CONFIG_TUN 官方默认 not set，靠 config/ 清单里的 kmod-tun 包自动
    select 成 =m，编译出 drivers/net/tun.ko（/dev/net/tun 由 udev 在插入模块时创建）。
"""
import pathlib
import re
import sys

# luci-i18n-<组件>-<后缀> 的后缀 -> Kconfig 语言开关（见 luci.mk 的 LUCI_LANG / LUCI_LC_ALIAS）
# zh_Hans 的别名是 zh-cn，zh_Hant 的别名是 zh-tw；但选中开关用的是语言代码，不是别名。
LANG_SUFFIX_TO_KCONFIG = {
    "zh-cn": "zh_Hans",
    "zh-tw": "zh_Hant",
}
I18N_RE = re.compile(
    r"^luci-i18n-(.+)-(" + "|".join(re.escape(s) for s in LANG_SUFFIX_TO_KCONFIG) + r")$"
)


def main() -> int:
    if len(sys.argv) != 2:
        print("用法: render-config.py <packages.txt>", file=sys.stderr)
        return 2

    pkgs = []
    for raw in pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        pkgs.append(line)

    # 收集语言开关：luci-i18n-*-zh-* 是 HIDDEN 包，只能靠全局语言选项选中
    lang_switches = set()
    for pkg in pkgs:
        if pkg.startswith("-"):
            continue
        m = I18N_RE.match(pkg)
        if m:
            lang_switches.add(LANG_SUFFIX_TO_KCONFIG[m.group(2)])

    out = [
        "# 由 scripts/render-config.py 生成，不要手改；改 config/ 清单后重新生成。",
        "",
        "# --- 目标：x86/64 generic（同时生成 ext4 / squashfs × BIOS / UEFI 镜像）---",
        "CONFIG_TARGET_x86=y",
        "CONFIG_TARGET_x86_64=y",
        "CONFIG_TARGET_x86_64_DEVICE_generic=y",
        "# boot(内核) 分区 32 MB（OpenWrt 默认 16 MB；加大到 32 MB 给内核+BTF 留余量，"
        "代价仅多占 16 MB 磁盘，与社区常见 x86 镜像一致）",
        "CONFIG_TARGET_KERNEL_PARTSIZE=32",
        "CONFIG_TARGET_ROOTFS_PARTSIZE=2048",
        "CONFIG_TARGET_IMAGES_GZIP=y",
        "",
        "# --- 内核 BTF：CONFIG_DEBUG_INFO_BTF=y ---",
        "# BTF 依赖 DEBUG_INFO=y 且 !DEBUG_INFO_REDUCED；pahole 由 OpenWrt 的",
        "# tools/dwarves 自动编译（Config-kernel.in 的 select DWARVES）。",
        "# DEBUG_INFO_REDUCED 在 OpenWrt 里默认 y，必须显式关掉，否则 BTF 被 Kconfig 丢弃。",
        "CONFIG_KERNEL_DEBUG_INFO=y",
        "# CONFIG_KERNEL_DEBUG_INFO_REDUCED is not set",
        "CONFIG_KERNEL_DEBUG_INFO_BTF=y",
        "",
        "# --- eBPF 事件 / 探针 / cgroup 基线（对照社区 BTF 优化基线）---",
        "# KPROBES：kprobe/uprobe 基础设施；BPF_EVENTS（select KPROBES）：允许 BPF 程序挂",
        "#   kprobe/uprobe/tracepoint 事件（BPF_MAP_TYPE_PERF_EVENT_ARRAY 等）；",
        "# CGROUPS：非 SMALL_FLASH 的 x86 默认即 y，这里显式固定，其下 CGROUP_BPF 默认 y。",
        "CONFIG_KERNEL_CGROUPS=y",
        "CONFIG_KERNEL_KPROBES=y",
        "CONFIG_KERNEL_BPF_EVENTS=y",
        "",
        "# --- 构建机磁盘优化：编完一个包即清理它的 build_dir（不影响内核目录）---",
        "CONFIG_AUTOREMOVE=y",
    ]
    if any(p == "kmod-xdp-sockets-diag" for p in pkgs):
        out += [
            "",
            "# --- XDP sockets（kmod-xdp-sockets-diag 的 DEPENDS 是 @KERNEL_XDP_SOCKETS）---",
            "# Config-kernel.in 中 KERNEL_XDP_SOCKETS 默认 n，不写这行则该 kmod 会被 defconfig 丢弃",
            "CONFIG_KERNEL_XDP_SOCKETS=y",
        ]
    if any(p == "curl" for p in pkgs):
        out += [
            "",
            "# --- libcurl 改用 OpenSSL 后端（25.12 默认 mbedTLS）---",
            "# mbedTLS 后端实测下载 GitHub Release 等 HTTPS 文件会报: curl: (56) ssl_read returned: (-0x0000)；",
            "# 切换 OpenSSL 后下载稳定（脚本/包管理器安装依赖、Open-Box 等都不再因 TLS 读失败中断）。",
            "# libcurl 的 SSL 选项在 if PACKAGE_libcurl 内，先显式选中 libcurl，再用 choice 选中 OPENSSL。",
            "CONFIG_PACKAGE_libcurl=y",
            "CONFIG_LIBCURL_OPENSSL=y",
            "# CONFIG_LIBCURL_MBEDTLS is not set",
        ]
    if lang_switches:
        out += [
            "",
            "# --- LuCI 语言开关 ---",
            "# luci-i18n-*-zh-* 是 HIDDEN 包，不能逐包写 CONFIG_PACKAGE_；",
            "# 选中下面的全局语言开关后，对应组件的翻译包会自动拉起。",
        ]
        for lang in sorted(lang_switches):
            out.append(f"CONFIG_LUCI_LANG_{lang}=y")
    out += ["", "# --- 软件包清单（来自 config/）---"]
    for pkg in pkgs:
        if pkg.startswith("-"):
            out.append(f"# CONFIG_PACKAGE_{pkg[1:]} is not set")
            continue
        if I18N_RE.match(pkg):
            continue  # 由上面的语言开关统一拉起
        out.append(f"CONFIG_PACKAGE_{pkg}=y")
    out.append("")
    sys.stdout.write("\n".join(out))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
