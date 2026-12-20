#!/usr/bin/env python3
"""把 config/<系列>-config-* 的包清单渲染成 OpenWrt 源码构建的 .config 种子。

用法: python3 scripts/render-config.py <packages.txt> > openwrt/.config
      （packages.txt 由 scripts/packages-for.sh <系列> 生成，一行一个包，"包名" 选中、"-包名" 排除）

种子只写"必须显式指定"的项：x86/64 generic、分区大小、内核 BTF、包清单；
其余依赖、默认包、工具链项交给 `make defconfig` 补齐。
"""
import pathlib
import sys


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

    out = [
        "# 由 scripts/render-config.py 生成，不要手改；改 config/ 清单后重新生成。",
        "",
        "# --- 目标：x86/64 generic（同时生成 ext4 / squashfs × BIOS / UEFI 镜像）---",
        "CONFIG_TARGET_x86=y",
        "CONFIG_TARGET_x86_64=y",
        "CONFIG_TARGET_x86_64_DEVICE_generic=y",
        "CONFIG_TARGET_KERNEL_PARTSIZE=16",
        "CONFIG_TARGET_ROOTFS_PARTSIZE=1024",
        "CONFIG_TARGET_IMAGES_GZIP=y",
        "",
        "# --- 内核 BTF：CONFIG_DEBUG_INFO_BTF=y ---",
        "# BTF 依赖 DEBUG_INFO=y 且 !DEBUG_INFO_REDUCED；pahole 由 OpenWrt 的",
        "# tools/dwarves 自动编译（Config-kernel.in 的 select DWARVES）。",
        "CONFIG_KERNEL_DEBUG_INFO=y",
        "# CONFIG_KERNEL_DEBUG_INFO_REDUCED is not set",
        "CONFIG_KERNEL_DEBUG_INFO_BTF=y",
        "",
        "# --- 构建机磁盘优化：编完一个包即清理它的 build_dir（不影响内核目录）---",
        "CONFIG_AUTOREMOVE=y",
        "",
        "# --- 软件包清单（来自 config/）---",
    ]
    for pkg in pkgs:
        if pkg.startswith("-"):
            out.append(f"# CONFIG_PACKAGE_{pkg[1:]} is not set")
        else:
            out.append(f"CONFIG_PACKAGE_{pkg}=y")
    out.append("")
    sys.stdout.write("\n".join(out))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
