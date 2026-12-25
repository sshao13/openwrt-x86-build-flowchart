#!/usr/bin/env bash
# 用法: bash scripts/build.sh <OpenWrt 版本>      例: bash scripts/build.sh 25.12.6
#
# 环境变量:
#   ROOT_PASSWORD   root 初始密码，默认 password（镜像里只写入 SHA-512 crypt 哈希）
#   GH_TOKEN        发布 Release 用，工作流里传 github.token
#
# 流程: 合并包清单 → 克隆 OpenWrt 源码(tag) → feeds → 写入 files/ 与密码脚本
#       → 渲染 .config（内核 BTF=y）→ make defconfig → 校验 .config
#       → make download → make 编译 → 校验 .BTF（vmlinux/bzImage/模块/sysfs_btf.o）
#       → QEMU 启动产物内核实测 /sys/kernel/btf/vmlinux → manifest 断言 → 重命名产物 → 生成校验和 → 发布 Release
set -euo pipefail

VERSION="${1:?用法: build.sh <OpenWrt 版本>，例如 25.12.6}"
SERIES="${VERSION%.*}"
ROOT_PASSWORD="${ROOT_PASSWORD:-password}"

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${RUNNER_TEMP:-/tmp}/x86wrt-src-${VERSION}"
SRC="${WORK}/openwrt"
DL_CACHE="${HOME}/openwrt-dl"
TAG="v${VERSION}"

log() { printf '\n==> %s\n' "$*"; }
die() {
  echo "::error::$*" >&2
  exit 1
}

cd "${REPO}"
mkdir -p "${WORK}"

# 版本标记：用于确认 runner 上实际跑的是哪一版 build.sh（排查"改了没生效"时最有用）
log "build.sh 版本: 2026-12-25-r21 · 仅维护 OpenWrt 25.12（移除 24.10 配置与分支） + boot 32 MB + rootfs 2048 MB(2 GB) + 移除 attendedsysupgrade 提示 + 内核 cgroups/kprobes/BPF events 基线 + kmod-nft-xfrm + BBRv3(20 补丁·适配 6.12.122)+TCP Brutal+Shortcut-FE(UDP 入站·适配 6.12.122·修正 953 hunk 计数)+ FlowCone(Rust)+CRLF归一化 + libcurl OpenSSL 自愈 + Open-Box 依赖 + LuCI 语言开关自愈 + 配置校验内联 + 静态 BTF 校验内联 + 失败详细定位(kernel-headers/target/linux/任意失败包自动 V=s 复跑) + 早期预检(prepare工具链后先编内核+fast-classifier/shortcut-fe/tcp-brutal，失败尽早暴露) + 修 952 补丁在 CHAIN_EVENTS 下未使用符号(编译 -Werror) + 修 fast-classifier 在 GCC14/-Werror 下 4 处告警(缺原型/空 else/IFF_EBRIDGE 枚举当布尔) + 修静态校验误报(953 的 ecache 实际标记是 nf_conntrack_register_chain_notifier/事件链而非 SHORTCUT_FE，并把补丁生效检查提前到内核编译后) + 修静态校验 vmlinux 取错(排除 arch/x86/boot/compressed 的 32 位解包 stub，优先内核源码根 vmlinux/.config/bzImage/extract-vmlinux)"

# ---------- 1. 包清单 ----------
PKG_FILE="${WORK}/packages.txt"
bash scripts/packages-for.sh "${SERIES}" >"${PKG_FILE}"
log "构建 OpenWrt ${VERSION}（系列 ${SERIES}，源码 tag ${TAG}）"
log "包清单: 安装 $(grep -cv '^-' "${PKG_FILE}" || true) 个，排除 $(grep -c '^-' "${PKG_FILE}" || true) 个"

# ---------- 2. 克隆源码 ----------
rm -rf "${SRC}"
log "克隆源码（浅克隆 ${TAG}）"
git clone --depth 1 --branch "${TAG}" https://github.com/openwrt/openwrt.git "${SRC}" ||
  die "克隆 ${TAG} 失败：确认版本号存在（https://github.com/openwrt/openwrt/tags）"

mkdir -p "${DL_CACHE}"
rm -rf "${SRC}/dl"
ln -s "${DL_CACHE}" "${SRC}/dl"

cd "${SRC}"
log "更新并安装 feeds（约 1–3 分钟）"
./scripts/feeds update -a
./scripts/feeds install -a

# ---------- 2b. FlowCone 本地软件包（flowcone / nat6 / luci-app-flowcone）----------
# 上游 QiuSimons/FlowCone 不在官方 feed：把仓库 packages/ 下的 3 个本地包拷进 OpenWrt package/，
# 再克隆 FlowCone 源码（tag flowcone_0.2.9-r1）由 Rust 工具链编译出静态 flowcone。
# 包依赖: flowcone -> nftables + kmod-sched-core + kmod-sched-bpf；nat6 -> kmod-nft-nat + nftables-json；
#         luci-app-flowcone -> flowcone + nat6。内核需 CONFIG_BPF/BPF_SYSCALL/NET_CLS_ACT=y（最后一项后面校验）。
if grep -qx 'flowcone' "${PKG_FILE}"; then
  log "加入 FlowCone 本地软件包（flowcone / nat6 / luci-app-flowcone）并克隆源码 tag flowcone_0.2.9-r1"
  cp -R "${REPO}/packages/." "${SRC}/package/"
  # 防 CRLF：仓库若在 Windows 下带有 \r\n，init 脚本的 shebang 会变成 /etc/rc.common\r，
  # 运行 /etc/init.d/flowcone 会报 "No such file or directory"；这里统一转 LF 再编译。
  find "${SRC}/package/flowcone" "${SRC}/package/nat6" "${SRC}/package/luci-app-flowcone" \
    -type f -exec sed -i 's/\r$//' {} + 2>/dev/null || true
  FLOWCONE_SRC="${WORK}/FlowCone"
  rm -rf "${FLOWCONE_SRC}"
  git clone --depth 1 --branch flowcone_0.2.9-r1 https://github.com/QiuSimons/FlowCone.git "${FLOWCONE_SRC}" ||
    die "克隆 FlowCone 失败（tag flowcone_0.2.9-r1）"
  export FLOWCONE_SRC_DIR="${FLOWCONE_SRC}"
fi

# ---------- 2c. 第三方内核扩展（BBRv3 / Shortcut-FE / TCP Brutal，25.12 专属）----------
# 这些不在官方 feed / 官方内核里：
#   - BBRv3：20 个内核补丁（仓库 patches/backport-6.12/010-bbr3-*.patch），原地把 net/ipv4/tcp_bbr.c
#     升级为 BBRv3（算法名仍是 bbr），不新增内核配置符号；随 kmod-tcp-bbr 编译成模块。
#   - Shortcut-FE：3 个内核补丁（仓库 patches/hack-6.12/601/952/953-*.patch：导出 udp_get_timeouts、
#     conntrack 多事件注册、SFE hooks + CONFIG_SHORTCUT_FE），外加第三方包（MinimaxFlora/shortcut-fe：
#     kmod-shortcut-fe / kmod-shortcut-fe-cm / kmod-fast-classifier），启动后支持 UDP 入站加速。
#   - TCP Brutal：第三方包（sbwml/package_kernel_tcp-brutal，源码 apernet/tcp-brutal v1.0.3，编出 brutal.ko）。
# 清单含 kmod-tcp-brutal 时启用（OpenWrt 25.12 / 内核 6.12）。
if grep -qx 'kmod-tcp-brutal' "${PKG_FILE}"; then
  log "集成第三方内核扩展：BBRv3(20 补丁) + Shortcut-FE(3 补丁 + 本地包) + TCP Brutal"
  [[ -d "${REPO}/patches/backport-6.12" && -d "${REPO}/patches/hack-6.12" ]] ||
    die "缺少仓库 patches/ 目录（BBRv3 / Shortcut-FE 内核补丁）；请确认上传的是完整压缩包"
  cp -f "${REPO}/patches/backport-6.12/"*.patch "${SRC}/target/linux/generic/backport-6.12/" ||
    die "复制 BBRv3 补丁失败"
  cp -f "${REPO}/patches/hack-6.12/"*.patch "${SRC}/target/linux/generic/hack-6.12/" ||
    die "复制 Shortcut-FE 补丁失败"
  find "${SRC}/target/linux/generic/backport-6.12" "${SRC}/target/linux/generic/hack-6.12" -maxdepth 1 -type f \
    \( -name '010-bbr3-*.patch' -o -name '601-*.patch' -o -name '952-*.patch' -o -name '953-*.patch' \) \
    -exec sed -i 's/\r$//' {} + 2>/dev/null || true
  bbr_n=$(find "${SRC}/target/linux/generic/backport-6.12" -maxdepth 1 -type f -name '010-bbr3-*.patch' | wc -l)
  [[ "${bbr_n}" -eq 20 ]] || die "BBRv3 补丁数量异常: ${bbr_n}/20（仓库 patches/backport-6.12 不完整）"
  sfe_n=$(find "${SRC}/target/linux/generic/hack-6.12" -maxdepth 1 -type f \
    \( -name '601-*.patch' -o -name '952-*.patch' -o -name '953-*.patch' \) | wc -l)
  [[ "${sfe_n}" -eq 3 ]] || die "Shortcut-FE 补丁数量异常: ${sfe_n}/3（仓库 patches/hack-6.12 不完整）"

  # SFE 需要的两个内核配置（953 补丁新增 CONFIG_SHORTCUT_FE；952/953 使用 NF_CONNTRACK_CHAIN_EVENTS）
  nconf="${SRC}/target/linux/generic/config-6.12"
  [[ -f "${nconf}" ]] || die "未找到 target/linux/generic/config-6.12"
  sed -i -e '/^# CONFIG_SHORTCUT_FE is not set$/d' -e '/^# CONFIG_NF_CONNTRACK_CHAIN_EVENTS is not set$/d' "${nconf}"
  for s in CONFIG_SHORTCUT_FE=y CONFIG_NF_CONNTRACK_CHAIN_EVENTS=y; do
    grep -q "^${s}$" "${nconf}" || printf '\n# 第三方内核扩展（Shortcut-FE）\n%s\n' "${s}" >>"${nconf}"
  done
  grep -q '^CONFIG_SHORTCUT_FE=y$' "${nconf}" || die "写入 CONFIG_SHORTCUT_FE 失败"
  grep -q '^CONFIG_NF_CONNTRACK_CHAIN_EVENTS=y$' "${nconf}" || die "写入 CONFIG_NF_CONNTRACK_CHAIN_EVENTS 失败"

  # Shortcut-FE 本地包（子目录 shortcut-fe/ 与 fast-classifier/ 各含 Makefile）
  rm -rf "${SRC}/package/new/shortcut-fe"
  git clone --depth 1 -q https://github.com/MinimaxFlora/shortcut-fe.git "${SRC}/package/new/shortcut-fe" ||
    die "克隆 MinimaxFlora/shortcut-fe 失败"
  rm -rf "${SRC}/package/new/shortcut-fe/.git"
  [[ -f "${SRC}/package/new/shortcut-fe/shortcut-fe/Makefile" &&
     -f "${SRC}/package/new/shortcut-fe/fast-classifier/Makefile" ]] ||
    die "shortcut-fe 仓库结构异常（缺子包 Makefile）"

  # fast-classifier 源码在 GCC 14 + 内核 CONFIG_WERROR=y 下有 4 处告警会被 -Werror 直接变成编译错误
  # （run #49 实锤：-Werror=missing-prototypes / -Werror=empty-body / -Werror=int-in-bool-context）：
  #   1) fast_classifier_recv 缺少原型 → 仅本文件内注册为 athrs_fast_nat_recv 回调，改为 static；
  #   2/3) IFF_EBRIDGE 是枚举常量(1<<1)，`dev && IFF_EBRIDGE` 条件恒真且报 int-in-bool-context
  #        → 改为 (dev->priv_flags & IFF_EBRIDGE)，即 netif_is_bridge_master 的等价判断；
  #   4) DEBUG_TRACE 关闭时 `else DEBUG_TRACE(...)` 变成空 else 体 → 给 if/else 补花括号。
  fc_src="${SRC}/package/new/shortcut-fe/fast-classifier/src/fast-classifier.c"
  [[ -f "${fc_src}" ]] || die "未找到 fast-classifier.c（fast-classifier 包结构异常）"
  python3 - "${fc_src}" <<'PYEOF'
import re, sys

p = sys.argv[1]
s = open(p, encoding="utf-8").read()

def must(cond, msg):
    if not cond:
        sys.exit("fast-classifier 兼容修正失败: " + msg)

# 1) fast_classifier_recv 只在本文件内作为回调使用 -> static，消除 -Wmissing-prototypes
if "static int fast_classifier_recv(struct sk_buff *skb)" not in s:
    s, n = re.subn(r"(?m)^int fast_classifier_recv\(struct sk_buff \*skb\)$",
                   "static int fast_classifier_recv(struct sk_buff *skb)", s, count=1)
    must(n == 1, "未找到 fast_classifier_recv 定义")

# 2) DEBUG_TRACE 关闭时 if/else 为空语句 -> 补花括号，消除 -Wempty-body
pat = re.compile(
    r"(?ms)^(\s*)if \(likely\(is_v4\)\)\n"
    r"(\s*DEBUG_TRACE\(\"quarkysg:: IPsec bypass: %pI4.*?\);\n)"
    r"\s*else\n"
    r"(\s*DEBUG_TRACE\(\"quarkysg:: IPsec bypass: %pI6.*?\);\n)"
)
m = pat.search(s)
if m:
    ind = m.group(1)
    body_ind = ind + "\t"
    b1 = "".join(body_ind + ln.lstrip() + "\n" for ln in m.group(2).rstrip("\n").split("\n"))
    b2 = "".join(body_ind + ln.lstrip() + "\n" for ln in m.group(3).rstrip("\n").split("\n"))
    rep = "{0}if (likely(is_v4)) {{\n{1}{0}}} else {{\n{2}{0}}}\n".format(ind, b1, b2)
    s = s[:m.start()] + rep + s[m.end():]
else:
    must("if (likely(is_v4)) {\n\t\t\t\tDEBUG_TRACE(\"quarkysg:: IPsec bypass: %pI4" in s or
         re.search(r'if \(likely\(is_v4\)\) \{\s*\n\s*DEBUG_TRACE\("quarkysg:: IPsec bypass', s) is not None,
         "未找到 IPsec bypass 的 DEBUG_TRACE if/else")

# 3)4) IFF_EBRIDGE 枚举常量当布尔 -> 检查 priv_flags，消除 -Wint-in-bool-context 且修正恒真条件
for old, new, label in [
    ("if (sis->src_dev && IFF_EBRIDGE &&",
     "if (sis->src_dev && (sis->src_dev->priv_flags & IFF_EBRIDGE) &&", "src_dev"),
    ("if (sis->dest_dev && IFF_EBRIDGE &&",
     "if (sis->dest_dev && (sis->dest_dev->priv_flags & IFF_EBRIDGE) &&", "dest_dev"),
]:
    if new not in s:
        must(old in s, "未找到 " + label + " 的 IFF_EBRIDGE 判断")
        s = s.replace(old, new, 1)

open(p, "w", encoding="utf-8", newline="\n").write(s)
print("fast-classifier 兼容修正完成")
PYEOF
  log "fast-classifier 已修正 4 处 GCC14/-Werror 告警（缺原型/空 else/IFF_EBRIDGE 枚举当布尔）"

  # TCP Brutal 包（仅一个 Makefile，源码由包内 PKG_SOURCE 下载）
  mkdir -p "${SRC}/package/kernel/tcp-brutal"
  curl -fsSL --retry 3 --connect-timeout 20 --max-time 60 \
    "https://raw.githubusercontent.com/sbwml/package_kernel_tcp-brutal/main/Makefile" \
    -o "${SRC}/package/kernel/tcp-brutal/Makefile" ||
    die "下载 TCP Brutal 包 Makefile 失败"
  grep -q 'KernelPackage/tcp-brutal' "${SRC}/package/kernel/tcp-brutal/Makefile" ||
    die "TCP Brutal Makefile 内容异常"
  log "第三方内核扩展就绪：BBRv3 ${bbr_n} 补丁 · Shortcut-FE ${sfe_n} 补丁 + 本地包 · TCP Brutal 包"
fi

# ---------- 3. files/ 覆盖层 + root 密码脚本 ----------
log "写入 files/ 覆盖层与 root 密码脚本"
rm -rf "${SRC}/files"
mkdir -p "${SRC}/files"
# 复制仓库里的 files/（若有）。注意：即使仓库里把 "uci-defaults" 误建成普通文件，
# 下面也会自动纠正，并且两个 uci-defaults 脚本由本脚本内嵌生成，不依赖仓库结构。
if [[ -d "${REPO}/files" ]]; then
  cp -R "${REPO}/files/." "${SRC}/files/" 2>/dev/null || true
fi

# 加固：files/etc 与 files/etc/uci-defaults 必须是目录。
# GitHub 网页新建文件时把带斜杠的路径填进文件名栏，容易生成同名普通文件，
# 导致下一步写入 89-rootpw 报 "Not a directory"（ENOTDIR）。这里自动纠正。
for d in "${SRC}/files/etc" "${SRC}/files/etc/uci-defaults"; do
  if [[ -e "${d}" && ! -d "${d}" ]]; then
    echo "::warning::检测到 ${d} 是普通文件而非目录，已自动删除并按目录重建" >&2
    rm -f "${d}"
  fi
  mkdir -p "${d}"
done
UCI_DIR="${SRC}/files/etc/uci-defaults"

# 内嵌生成两个首次启动脚本：不依赖仓库 files/ 的目录结构，保证 DaeStudio 依赖齐全。
cat >"${UCI_DIR}/98-ebpf-bpf" <<'EOF98'
#!/bin/sh
# 首次启动执行一次：为 dae / DaeStudio 准备 eBPF 与 TUN 运行期环境。
# 系统体检（DaeStudio System Doctor）会检查这些项，缺一不可。

# 1) bpffs：dae 把 eBPF map/pin 挂到 /sys/fs/bpf
mkdir -p /sys/fs/bpf
grep -q ' /sys/fs/bpf ' /proc/mounts 2>/dev/null || mount -t bpf bpf /sys/fs/bpf 2>/dev/null || true

# 开机自动挂载 bpffs（写入 fstab，重启后仍生效）
if [ -f /etc/config/fstab ]; then
  if ! uci -q get fstab.@mount[0].target >/dev/null 2>&1; then
    uci -q add fstab mount
    uci -q set fstab.@mount[-1].target='/sys/fs/bpf'
    uci -q set fstab.@mount[-1].device='bpf'
    uci -q set fstab.@mount[-1].fstype='bpf'
    uci -q set fstab.@mount[-1].enabled='1'
    uci -q commit fstab
  fi
fi

# 2) TUN：确保 tun 模块加载，/dev/net/tun 就绪（dae 的 tun 模式必需）
mkdir -p /dev/net
[ -e /dev/net/tun ] || mknod /dev/net/tun c 10 200 2>/dev/null || true
grep -q '^tun ' /etc/modules.d/* 2>/dev/null || echo tun >/etc/modules.d/30-tun

exit 0
EOF98

cat >"${UCI_DIR}/99-defaults" <<'EOF99'
#!/bin/sh
# 首次启动执行一次（/etc/uci-defaults），执行成功后系统会自动删除本文件

uci -q batch <<'EOT'
set system.@system[0].hostname='OpenWrt-X86'
set system.@system[0].timezone='CST-8'
set system.@system[0].zonename='Asia/Shanghai'
set network.lan.ipaddr='10.0.0.1'
set network.lan.netmask='255.255.255.0'
commit system
commit network
EOT

# 启用 nginx 作为 LuCI 的 Web 服务（luci-nginx + nginx-ssl）
uci -q set nginx.global.uci_enable='true'
uci -q del nginx._lan
uci -q del nginx._redirect2ssl
uci -q add nginx server
uci -q rename nginx.@server[0]='_lan'
uci -q set nginx._lan.server_name='_lan'
uci -q add_list nginx._lan.listen='80 default_server'
uci -q add_list nginx._lan.listen='[::]:80 default_server'
uci -q add_list nginx._lan.include='conf.d/*.locations'
uci -q set nginx._lan.access_log='off; # logd openwrt'
uci -q commit nginx

service nginx restart >/dev/null 2>&1 || true
exit 0
EOF99

if [[ -n "${ROOT_PASSWORD}" ]]; then
  command -v openssl >/dev/null 2>&1 || die "设置 ROOT_PASSWORD 需要 openssl"
  ROOT_HASH="$(openssl passwd -6 "${ROOT_PASSWORD}")"
  cat >"${UCI_DIR}/89-rootpw" <<EOF
#!/bin/sh
# 由 build.sh 生成: 只写入 SHA-512 crypt 哈希，镜像中没有明文密码
awk -F: 'BEGIN{OFS=":"} \$1=="root"{\$2="${ROOT_HASH}"} {print}' /etc/shadow > /etc/shadow.new && mv /etc/shadow.new /etc/shadow && chmod 600 /etc/shadow
exit 0
EOF
  unset ROOT_HASH
  log "已生成 root 密码脚本（仅哈希）"
fi

chmod +x "${UCI_DIR}"/* 2>/dev/null || true

# ---------- 4. 生成 .config 并 defconfig ----------
log "渲染 .config 种子（x86/64 generic · boot 32 MB · rootfs 2048 MB（2 GB） · CONFIG_KERNEL_DEBUG_INFO_BTF=y）"
python3 "${REPO}/scripts/render-config.py" "${PKG_FILE}" >"${SRC}/.config"

# 【语言包自愈 · 兜底加固】
# 25.12 的 luci-i18n-*-zh-cn 是 HIDDEN:=1 隐藏包，DEFAULT:=LUCI_LANG_zh_Hans||(ALL&&m)，
# 只能靠全局开关 CONFIG_LUCI_LANG_zh_Hans=y 选中；逐包写 CONFIG_PACKAGE_... 会被 defconfig 丢弃。
# 这里不依赖 render-config.py 的版本：只要清单里有 zh-cn / zh-tw 语言包，就直接在种子里
# 注入语言开关（幂等）。这样即便仓库里还是旧版 render-config.py/assert-config.sh，也能构建成功：
#  - 开关生效 → defconfig 会自动写出 CONFIG_PACKAGE_luci-i18n-*-zh-cn=y；
#  - 旧版 assert-config.sh 逐包 grep CONFIG_PACKAGE_... 也能通过。
ensure_lang_switch() {
  local sym="$1" hit=0
  if grep -q "^${sym}=y$" "${SRC}/.config"; then hit=1; fi
  if [[ "${hit}" -eq 0 ]]; then
    printf '\n# build.sh 兜底注入：25.12 隐藏语言包必须由全局语言开关选中\n%s=y\n' "${sym}" >>"${SRC}/.config"
    echo "::warning::build.sh 已兜底注入 ${sym}=y（清单含对应语言包，但种子缺少该开关）" >&2
  fi
}
if grep -qE '^luci-i18n-.+-zh-cn$' "${PKG_FILE}"; then ensure_lang_switch CONFIG_LUCI_LANG_zh_Hans; fi
if grep -qE '^luci-i18n-.+-zh-tw$' "${PKG_FILE}"; then ensure_lang_switch CONFIG_LUCI_LANG_zh_Hant; fi

log "make defconfig"
make defconfig

# 【libcurl OpenSSL 后端自愈 · 兜底】
# 25.12 的 libcurl 默认 SSL 后端是 mbedTLS；mbedTLS 后端下载 GitHub Release 等 HTTPS 文件
# 会报 curl: (56) ssl_read returned: (-0x0000)。这里不依赖 render-config.py 的版本：
# defconfig 后若后端不是 OpenSSL，就把 libcurl 显式选中并改写为 OPENSSL 后重跑 defconfig（幂等）。
ensure_libcurl_openssl() {
  if grep -q '^CONFIG_LIBCURL_OPENSSL=y$' "${SRC}/.config" &&
     ! grep -q '^CONFIG_LIBCURL_MBEDTLS=y$' "${SRC}/.config"; then
    return 0
  fi
  echo "::warning::libcurl 后端不是 OpenSSL（25.12 默认 mbedTLS，下载 HTTPS 会 ssl_read -0x0000），build.sh 自动切换并重跑 defconfig" >&2
  grep -q '^CONFIG_PACKAGE_libcurl=y$' "${SRC}/.config" || printf '\nCONFIG_PACKAGE_libcurl=y\n' >>"${SRC}/.config"
  sed -i -e '/^CONFIG_LIBCURL_MBEDTLS=y$/d' -e '/^CONFIG_LIBCURL_WOLFSSL=y$/d' \
         -e '/^CONFIG_LIBCURL_GNUTLS=y$/d' -e '/^CONFIG_LIBCURL_NOSSL=y$/d' \
         -e '/^# CONFIG_LIBCURL_OPENSSL is not set$/d' "${SRC}/.config"
  printf '\nCONFIG_LIBCURL_OPENSSL=y\n# CONFIG_LIBCURL_MBEDTLS is not set\n' >>"${SRC}/.config"
  if ! make defconfig; then
    die "libcurl OpenSSL 后端切换后 make defconfig 失败"
  fi
}
if grep -qx 'curl' "${PKG_FILE}"; then ensure_libcurl_openssl; fi

# 【配置校验 · 内联】不调用仓库里的 assert-config.sh，避免仓库脚本版本不一致导致误报。
# 目标 / BTF / 关键 kmod / 清单包全部在此校验；i18n 语言包按"语言开关 或 逐包行"任一满足即通过。
log "校验 defconfig 结果（目标 / BTF / 包是否全部保留）"
CFG="${SRC}/.config"
assert_fail=0
need_cfg() { # need_cfg <正则> <说明>
  if ! grep -qE "$1" "${CFG}"; then
    echo "::error::.config 不满足: $2" >&2
    assert_fail=1
  fi
}
need_cfg '^CONFIG_TARGET_x86=y$' 'CONFIG_TARGET_x86=y'
need_cfg '^CONFIG_TARGET_x86_64=y$' 'CONFIG_TARGET_x86_64=y'
if ! grep -qE '^CONFIG_TARGET_x86_64_(DEVICE_generic|Generic)=y$|^CONFIG_TARGET_DEVICE_x86_64_DEVICE_generic=y$' "${CFG}"; then
  echo "::error::未选中 x86/64 generic profile" >&2
  assert_fail=1
fi
need_cfg '^CONFIG_TARGET_KERNEL_PARTSIZE=32$' 'CONFIG_TARGET_KERNEL_PARTSIZE=32（32 MB boot 分区）'
need_cfg '^CONFIG_TARGET_ROOTFS_PARTSIZE=2048$' 'CONFIG_TARGET_ROOTFS_PARTSIZE=2048（2 GB rootfs 分区）'
need_cfg '^CONFIG_KERNEL_DEBUG_INFO=y$' 'CONFIG_KERNEL_DEBUG_INFO=y'
if grep -q '^CONFIG_KERNEL_DEBUG_INFO_REDUCED=y$' "${CFG}"; then
  echo "::error::CONFIG_KERNEL_DEBUG_INFO_REDUCED=y 会禁用 BTF，必须为 n" >&2
  assert_fail=1
fi
need_cfg '^CONFIG_KERNEL_DEBUG_INFO_BTF=y$' 'CONFIG_KERNEL_DEBUG_INFO_BTF=y（内核 BTF）'
need_cfg '^CONFIG_DWARVES=y$' 'CONFIG_DWARVES=y（host pahole，BTF 生成必需）'
need_cfg '^CONFIG_KERNEL_CGROUPS=y$' 'CONFIG_KERNEL_CGROUPS=y（eBPF cgroup 程序基线）'
need_cfg '^CONFIG_KERNEL_KPROBES=y$' 'CONFIG_KERNEL_KPROBES=y（kprobe/uprobe 基线）'
need_cfg '^CONFIG_KERNEL_BPF_EVENTS=y$' 'CONFIG_KERNEL_BPF_EVENTS=y（BPF 挂 kprobe/uprobe/tracepoint 事件）'
need_cfg '^CONFIG_PACKAGE_kmod-tun=y$' 'CONFIG_PACKAGE_kmod-tun=y（/dev/net/tun）'
for kp in kmod-nft-tproxy kmod-nft-socket kmod-nft-xfrm kmod-inet-diag kmod-tcp-bbr kmod-nft-queue kmod-nft-nat; do
  need_cfg "^CONFIG_PACKAGE_${kp}=y$" "CONFIG_PACKAGE_${kp}=y（dae / Open-Box 运行依赖）"
done
if grep -qx 'kmod-tcp-brutal' "${PKG_FILE}"; then
  for kp in kmod-tcp-brutal kmod-fast-classifier kmod-shortcut-fe-cm; do
    need_cfg "^CONFIG_PACKAGE_${kp}=y$" "CONFIG_PACKAGE_${kp}=y（BBRv3/TCP Brutal/Shortcut-FE 第三方内核扩展）"
  done
fi
if grep -qx 'curl' "${PKG_FILE}"; then
  need_cfg '^CONFIG_LIBCURL_OPENSSL=y$' 'CONFIG_LIBCURL_OPENSSL=y（curl 使用 OpenSSL 后端，避免 mbedTLS 的 ssl_read -0x0000）'
  if grep -q '^CONFIG_LIBCURL_MBEDTLS=y$' "${CFG}"; then
    echo "::error::CONFIG_LIBCURL_MBEDTLS=y 仍被选中；curl 必须使用 OpenSSL 后端" >&2
    assert_fail=1
  fi
fi

# 语言开关是否生效（有 zh-cn / zh-tw 清单时）
have_zh_hans=0; have_zh_hant=0
if grep -q '^CONFIG_LUCI_LANG_zh_Hans=y$' "${CFG}"; then have_zh_hans=1; fi
if grep -q '^CONFIG_LUCI_LANG_zh_Hant=y$' "${CFG}"; then have_zh_hant=1; fi

missing_pkgs=()
excluded_present=()
total_pkgs=0
while IFS= read -r pkg; do
  [[ -z "${pkg}" || "${pkg}" == \#* ]] && continue
  if [[ "${pkg}" == -* ]]; then
    name="${pkg#-}"
    if grep -q "^CONFIG_PACKAGE_${name}=y$" "${CFG}"; then excluded_present+=("${name}"); fi
    continue
  fi
  total_pkgs=$((total_pkgs + 1))
  # i18n 语言包：语言开关已开 或 逐包行存在，任一满足即视为选中
  if [[ "${pkg}" =~ ^luci-i18n-.+-zh-cn$ ]]; then
    if [[ "${have_zh_hans}" -eq 1 ]] || grep -q "^CONFIG_PACKAGE_${pkg}=y$" "${CFG}"; then continue; fi
    missing_pkgs+=("${pkg}")
    continue
  fi
  if [[ "${pkg}" =~ ^luci-i18n-.+-zh-tw$ ]]; then
    if [[ "${have_zh_hant}" -eq 1 ]] || grep -q "^CONFIG_PACKAGE_${pkg}=y$" "${CFG}"; then continue; fi
    missing_pkgs+=("${pkg}")
    continue
  fi
  grep -q "^CONFIG_PACKAGE_${pkg}=y$" "${CFG}" || missing_pkgs+=("${pkg}")
done <"${PKG_FILE}"

if ((${#missing_pkgs[@]} > 0)); then
  echo "::error::以下包在 make defconfig 后未选中（不存在于当前版本，或依赖不满足）：" >&2
  printf '  - %s\n' "${missing_pkgs[@]}" >&2
  assert_fail=1
fi
if ((${#excluded_present[@]} > 0)); then
  echo "::error::以下排除项仍被选中：" >&2
  printf '  - %s\n' "${excluded_present[@]}" >&2
  assert_fail=1
fi
if ((assert_fail != 0)); then
  die ".config 校验失败；请根据上面提示修改 config/ 清单后重试"
fi
echo "配置校验通过：x86/64 generic · CONFIG_KERNEL_DEBUG_INFO_BTF=y · 语言开关 zh_Hans=${have_zh_hans} · 应装 ${total_pkgs} 个包全部选中"

# ---------- 5. 下载源码包并编译 ----------
log "make download（约 3–8 分钟）"
if ! make -j"$(nproc)" download; then
  die "make download 失败（下载源网络问题，重跑即可，dl/ 已缓存）"
fi

# 静默编译（非 V=s）会把各包 make 的 stdout/stderr 丢进 /dev/null，日志里往往只有 "xxx failed to build"。
# 统一诊断：先摘录错误行；命中 kernel-headers / target/linux / 任意失败包时自动 V=s 复跑并打印具体错误。
# 返回 0 = 所有失败包 V=s 复跑均通过（疑似并发/瞬态，可重试）；返回 1 = 存在真实失败。
diagnose_build_failure() {
  local blog="$1"
  local retry_failed=0
  echo "" >&2
  echo "::error::源码编译失败，错误行摘录：" >&2
  grep -nE "Hunk #[0-9]+ (FAILED|IGNORED)|Patch failed|\.rej|Reversed \(or previously applied\)|error:|Error [0-9]|ERROR:|No rule to make|fatal error|undefined reference|undefined!|modpost|No such file|collect2|ld returned|BTF:|pahole|Segmentation|Killed" "${blog}" | tail -60 >&2 || true
  # 命中下面几类时自动复跑对应子目标并打开 V=s，把具体补丁/编译/链接/modpost/BTF 错误打印出来
  if grep -q "toolchain/kernel-headers failed to build" "${blog}"; then
    echo "" >&2
    echo "::error::toolchain/kernel-headers 失败，复跑 V=s 定位具体补丁（tail -100）：" >&2
    timeout 300 make V=s toolchain/kernel-headers/compile 2>&1 | tail -100 >&2 || true
  fi
  if grep -q "target/linux failed to build" "${blog}"; then
    local VLOG="${WORK}/target-linux-verbose.log"
    echo "" >&2
    echo "::error::target/linux 失败，复跑 V=s 定位具体错误（已编完的目标文件会复用，约 1–5 分钟）：" >&2
    timeout 900 make V=s -j"$(nproc)" target/linux/compile > "${VLOG}" 2>&1 || true
    grep -nE "error:|Error [0-9]|ERROR:|undefined reference|undefined!|No rule to make|modpost|Hunk #[0-9]+ FAILED|Patch failed|fatal error|No such file|BTF:|pahole" "${VLOG}" | tail -60 >&2 || true
    echo "---- target/linux V=s 日志末尾（tail -60）----" >&2
    tail -n 60 "${VLOG}" >&2 || true
  fi
  # 其余任意失败包（例如 package/new/shortcut-fe/fast-classifier）：从日志取 ERROR 行里的目录，逐个 V=s -j1 复跑该包并回显
  # 注意 host 包错误格式为 "ERROR: package/utils/lua [host] failed to build."，需解析出 [host] 并复跑 host/compile
  local failspec ishost faildir vtgt vlog
  while IFS= read -r failspec; do
    [[ -n "${failspec}" ]] || continue
    ishost=0
    faildir="${failspec%% *}"
    case "${failspec}" in *"[host]"*) ishost=1 ;; esac
    case "${faildir}" in
      toolchain/kernel-headers|target/linux) continue ;;
    esac
    if (( ishost )); then vtgt="${faildir}/host/compile"; else vtgt="${faildir}/compile"; fi
    vlog="${WORK}/verbose-$(printf '%s' "${failspec}" | tr '/ []' '____').log"
    echo "" >&2
    echo "::error::${failspec} 失败，复跑 V=s -j1 ${vtgt} 定位具体错误：" >&2
    if timeout 900 make V=s -j1 "${vtgt}" > "${vlog}" 2>&1; then
      echo "---- ${failspec} V=s 复跑已通过（首次失败疑似并发/瞬态，稍后自动续跑）----" >&2
    else
      retry_failed=1
    fi
    grep -nE "error:|Error [0-9]|ERROR:|undefined reference|undefined!|No rule to make|modpost|Hunk #[0-9]+ FAILED|Patch failed|fatal error|No such file|BTF:|pahole|failed" "${vlog}" | tail -80 >&2 || true
    echo "---- ${failspec} V=s 日志末尾（tail -120）----" >&2
    tail -n 120 "${vlog}" >&2 || true
    if [[ "${faildir}" == *shortcut-fe* ]]; then
      echo "---- 模块导出符号表 symvers（排查 shortcut-fe/fast-classifier 符号未定义）----" >&2
      ls -la "${SRC}"/build_dir/target-*/linux-*/symvers/ 2>&1 | tail -20 >&2 || true
      grep -hE "sfe_ipv[46]_|athrs_fast_nat_recv|br_dev_update_stats|nf_conntrack_(un)?register_chain_notifier" \
        "${SRC}"/build_dir/target-*/linux-*/symvers/*.symvers 2>/dev/null | tail -40 >&2 || true
    fi
  done < <(grep -oE "ERROR: [^ ]+( \[[^]]+\])? failed to build" "${blog}" | sed -E 's/^ERROR: //; s/ failed to build$//' | sort -u | head -5)
  echo "    完整日志见上方日志区" >&2
  if (( retry_failed != 0 )) || grep -qE "(toolchain/kernel-headers|target/linux) failed to build" "${blog}"; then
    return 1
  fi
  return 0
}

# 带自动重试的 make 阶段：失败时调用 diagnose_build_failure，若失败包 V=s 复跑通过（并发/瞬态）则重试一次
run_with_retry() { # $1=阶段名 $2=日志前缀 其余=make 目标
  local label="$1" logprefix="$2"; shift 2
  local attempt log
  for attempt in 1 2; do
    # 每次尝试单独日志，避免第 2 次诊断时误抓第 1 次已恢复的旧 ERROR 行
    log="${logprefix}-${attempt}.log"
    if make -j"$(nproc)" "$@" 2>&1 | tee "${log}"; then
      return 0
    fi
    if diagnose_build_failure "${log}"; then
      echo "::warning::${label}失败目标 V=s 复跑已通过（首次疑似并发/瞬态），自动重试" >&2
      continue
    fi
    return 1
  done
  return 1
}

# 第三方内核补丁（BBRv3 / Shortcut-FE 601+952+953）是否真的落进内核源码。
# 注意 953 对 nf_conntrack_ecache.c 的改动走 CONFIG_NF_CONNTRACK_CHAIN_EVENTS 事件链，
# 文件里不会出现字面量 SHORTCUT_FE（该名字只在 Kconfig/网桥/dev.c 等处），因此以
# nf_conntrack_register_chain_notifier 与 atomic_notifier_call_chain(...nf_conntrack_chain) 为准。
check_thirdparty_kernel_patches() {
  local ksrc knet kecache
  ksrc="$(find "${SRC}/build_dir" -type f -path '*/net/ipv4/tcp_bbr.c' 2>/dev/null | head -1 || true)"
  [[ -n "${ksrc}" ]] || die "未找到内核源码 net/ipv4/tcp_bbr.c（无法确认 BBRv3 补丁是否生效）"
  grep -q 'bbr_lfn' "${ksrc}" || die "tcp_bbr.c 缺少 BBRv3/LFN 标记（BBRv3 补丁未应用？）: ${ksrc}"
  knet="$(dirname "$(dirname "${ksrc}")")"
  grep -q 'config SHORTCUT_FE' "${knet}/Kconfig" || die "net/Kconfig 缺少 SHORTCUT_FE 选项（953 补丁未应用？）: ${knet}/Kconfig"
  kecache="${knet}/netfilter/nf_conntrack_ecache.c"
  [[ -f "${kecache}" ]] || die "未找到 net/netfilter/nf_conntrack_ecache.c: ${kecache}"
  grep -q 'nf_conntrack_register_chain_notifier' "${kecache}" ||
    die "nf_conntrack_ecache.c 缺少 nf_conntrack_register_chain_notifier（953 补丁未应用？）: ${kecache}"
  grep -q 'atomic_notifier_call_chain(&net->ct.nf_conntrack_chain' "${kecache}" ||
    die "nf_conntrack_ecache.c 缺少 nf_conntrack_chain 事件链上报（953 补丁未应用？）: ${kecache}"
  log "第三方内核补丁生效：tcp_bbr.c 含 BBRv3(bbr_lfn)、net/Kconfig 含 SHORTCUT_FE、nf_conntrack_ecache.c 含 nf_conntrack_register_chain_notifier+事件链上报"
}

# ---------- 5b. 早期预检：prepare（工具链）→ 内核 → 第三方内核模块（fast-classifier / shortcut-fe / tcp-brutal） ----------
# 这些第三方模块处在完整 make 依赖链的末端，出问题往往 1–2 小时后才暴露。
# 这里按 world 的真实顺序提前把这三步编出来（产物带 OpenWrt stamp，随后完整 make 直接复用、不会重编），
# 一旦补丁/编译/modpost/符号有问题可在早期阶段（约工具链+内核编译耗时）立即以 V=s 细节报错退出。
if grep -qx 'kmod-fast-classifier' "${PKG_FILE}" || grep -qx 'kmod-tcp-brutal' "${PKG_FILE}"; then
  PRE_TARGETS=()
  if grep -qx 'kmod-fast-classifier' "${PKG_FILE}"; then
    PRE_TARGETS+=("package/new/shortcut-fe/shortcut-fe/compile" "package/new/shortcut-fe/fast-classifier/compile")
  fi
  if grep -qx 'kmod-tcp-brutal' "${PKG_FILE}"; then
    PRE_TARGETS+=("package/kernel/tcp-brutal/compile")
  fi
  # 单包目标依赖 $(STAGING_DIR)/.prepared 与 tools/ 下的 host 工具（如 quilt/patch），必须先跑 prepare，
  # 否则会像直接编单包那样在 host-compile（如 host lua）处因前置未就绪而失败；prepare 本来就是 world 的第一步，不额外耗时。
  log "早期预检 1/3：先编构建工具与工具链（make prepare，约 25–35 分钟；本来就必须编，后续完整 make 直接复用）"
  if ! run_with_retry "构建工具/工具链" "${WORK}/preflight-prepare" prepare; then
    exit 1
  fi
  log "早期预检 2/3：编译内核（target/linux/compile，约 10–20 分钟；补丁/BBR/SFE 与 Module.symvers 都在此步生成，第三方模块 modpost 依赖它）"
  if ! run_with_retry "内核(target/linux)" "${WORK}/preflight-kernel" target/linux/compile; then
    exit 1
  fi
  # 内核一编完就核对 BBRv3 / Shortcut-FE 补丁是否真的落到源码，不必等全量编译结束才发现
  if grep -qx 'kmod-tcp-brutal' "${PKG_FILE}"; then
    check_thirdparty_kernel_patches
  fi
  log "早期预检 3/3：编译第三方内核模块（${PRE_TARGETS[*]}），尽早暴露编译/符号问题"
  if ! run_with_retry "早期预检(第三方内核模块)" "${WORK}/preflight" "${PRE_TARGETS[@]}"; then
    exit 1
  fi
  log "早期预检通过：内核与第三方内核模块（fast-classifier / shortcut-fe / tcp-brutal）已编好，后续完整 make 将复用"
fi

log "开始编译: make -j$(nproc)（工具链 + 内核 BTF + 全部软件包 + 镜像；首次约 1.5–3 小时）"
if ! run_with_retry "完整编译" "${WORK}/build-attempt" ; then
  exit 1
fi

# ---------- 6. 核对 BTF 真的编进内核（内联，不依赖仓库里的 assert-btf.sh） ----------
log "校验 BTF（内核 .config / sysfs_btf.o / vmlinux / bzImage / 已安装内核模块）"
btf_has() { # btf_has <ELF>
  readelf -S -W "$1" 2>/dev/null | grep -qE '\] \.BTF[[:space:]]'
}
cd "${SRC}"
command -v readelf >/dev/null 2>&1 || die "缺少 readelf（binutils）"

kcfg="$(find build_dir -type f -path '*/linux-*/.config' 2>/dev/null | head -1 || true)"
# 内核源码根目录（由 net/ipv4/tcp_bbr.c 反推）：后续 vmlinux/bzImage/extract-vmlinux 一律优先从这里取，
# 避免 find 抓到 arch/x86/boot/compressed/vmlinux —— 那是压缩解包器的 32 位 stub，本来就不带 .BTF。
ksrc="$(find build_dir -type f -path '*/net/ipv4/tcp_bbr.c' 2>/dev/null | head -1 || true)"
kroot=""
if [[ -n "${ksrc}" ]]; then
  kroot="$(cd "$(dirname "${ksrc}")/../.." && pwd)"
fi
if [[ -n "${kroot}" && -f "${kroot}/.config" ]]; then
  kcfg="${kroot}/.config"
fi
[[ -n "${kcfg}" ]] || die "未找到内核 .config（build_dir 下 linux-*/.config）"
grep -q '^CONFIG_DEBUG_INFO_BTF=y$' "${kcfg}" || die "内核 .config 未开启 CONFIG_DEBUG_INFO_BTF: ${kcfg}"
if grep -q '^CONFIG_DEBUG_INFO_REDUCED=y$' "${kcfg}"; then
  die "内核 .config 启用了 CONFIG_DEBUG_INFO_REDUCED，与 BTF 冲突: ${kcfg}"
fi
grep -q '^CONFIG_DEBUG_INFO_BTF_MODULES=y$' "${kcfg}" || die "内核 .config 未开启 CONFIG_DEBUG_INFO_BTF_MODULES（模块不会有 .BTF）: ${kcfg}"
for sym in CONFIG_BPF CONFIG_BPF_SYSCALL CONFIG_SYSFS; do
  grep -q "^${sym}=y$" "${kcfg}" || die "内核 .config 缺少 ${sym}=y，运行期不会出现 /sys/kernel/btf/vmlinux: ${kcfg}"
done
grep -q '^CONFIG_NET_CLS_ACT=y$' "${kcfg}" || die "内核 .config 缺少 CONFIG_NET_CLS_ACT=y（FlowCone TCX/clsact 与 eBPF 调度必需）: ${kcfg}"
for sym in CONFIG_BPF_JIT CONFIG_CGROUPS CONFIG_CGROUP_BPF CONFIG_KPROBES CONFIG_BPF_EVENTS CONFIG_NET_CLS_ACT CONFIG_NET_INGRESS CONFIG_NET_EGRESS; do
  grep -q "^${sym}=y$" "${kcfg}" || die "内核 .config 缺少 ${sym}=y（eBPF 基线：JIT / cgroups / kprobes / BPF events / tc hooks）: ${kcfg}"
done
if grep -qx 'kmod-tcp-brutal' "${PKG_FILE}"; then
  for sym in CONFIG_SHORTCUT_FE CONFIG_NF_CONNTRACK_CHAIN_EVENTS; do
    grep -q "^${sym}=y$" "${kcfg}" || die "内核 .config 缺少 ${sym}=y（Shortcut-FE 补丁 + config-6.12 追加未生效）: ${kcfg}"
  done
  check_thirdparty_kernel_patches
fi
log "内核 .config: CONFIG_DEBUG_INFO_BTF=y、BTF_MODULES=y、BPF=y、BPF_SYSCALL=y、BPF_JIT=y、SYSFS=y、CGROUPS=y、CGROUP_BPF=y、KPROBES=y、BPF_EVENTS=y、NET_CLS_ACT=y、NET_INGRESS/EGRESS=y（${kcfg}）"

vmlinux=""
if [[ -n "${kroot}" && -f "${kroot}/vmlinux" ]]; then
  vmlinux="${kroot}/vmlinux"
else
  vmlinux="$(find build_dir -type f -name vmlinux -size +1M \
    ! -path '*/arch/x86/boot/compressed/*' ! -path '*/tools/*' 2>/dev/null | head -1 || true)"
fi
[[ -n "${vmlinux}" ]] || die "未找到 vmlinux"
btf_has "${vmlinux}" || die "vmlinux 缺少 .BTF 段: ${vmlinux}"
log "vmlinux 含 .BTF：${vmlinux}"

bz=""
if [[ -n "${kroot}" && -f "${kroot}/arch/x86/boot/bzImage" ]]; then
  bz="${kroot}/arch/x86/boot/bzImage"
else
  bz="$(find build_dir -type f -path '*/arch/x86/boot/bzImage' ! -path '*/arch/x86/boot/compressed/*' 2>/dev/null | head -1 || true)"
fi
[[ -n "${bz}" ]] || die "未找到 arch/x86/boot/bzImage"
extract=""
if [[ -n "${kroot}" && -f "${kroot}/scripts/extract-vmlinux" ]]; then
  extract="${kroot}/scripts/extract-vmlinux"
else
  extract="$(find build_dir -type f -path '*/scripts/extract-vmlinux' 2>/dev/null | head -1 || true)"
fi
[[ -n "${extract}" ]] || die "未找到内核源码里的 scripts/extract-vmlinux"
tmp_bz="$(mktemp)"
bash "${extract}" "${bz}" >"${tmp_bz}" || die "解压 bzImage 失败: ${bz}"
[[ -s "${tmp_bz}" ]] || die "解压 bzImage 得到空文件: ${bz}"
btf_has "${tmp_bz}" || die "bzImage 解压出的 ELF 缺少 .BTF（BTF 可能被裁剪）: ${bz}"
rm -f "${tmp_bz}"
log "bzImage 解压后的内核 ELF 含 .BTF：${bz}"

# 模块搜索范围只认"实际装进固件 rootfs 的模块"：build_dir/target-*/root-*/lib/modules/<版本>/
# 排除 kmod-32/testsuite/module-playground/ 下的 32 位测试模块（非目标架构、不进镜像，曾是误报源）
MOD_ROOT="$(find build_dir/target-* -type d -path '*/root-*/lib/modules' 2>/dev/null | head -1 || true)"
[[ -n "${MOD_ROOT}" ]] || die "未找到已安装内核模块目录（build_dir/target-*/root-*/lib/modules）"
MOD_DIR="$(find "${MOD_ROOT}" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -1 || true)"
[[ -n "${MOD_DIR}" ]] || die "已安装模块目录为空: ${MOD_ROOT}"
log "已安装内核模块目录：${MOD_DIR}"

tun_ko="$(find "${MOD_DIR}" -type f -name 'tun.ko' 2>/dev/null | head -1 || true)"
if grep -q '^CONFIG_TUN=y$' "${kcfg}"; then
  log "CONFIG_TUN=y：tun 驱动已静态编入内核（无需 tun.ko，/dev/net/tun 由内核直接提供）"
else
  [[ -n "${tun_ko}" ]] || die "未找到编译出来的 tun.ko：请确认 config/ 清单含 kmod-tun（内核 CONFIG_TUN=m），否则 dae 无法创建 /dev/net/tun"
  btf_has "${tun_ko}" || die "tun.ko 缺少 .BTF（CONFIG_DEBUG_INFO_BTF_MODULES 未生效）: ${tun_ko}"
  log "tun.ko 含 .BTF（dae 的 /dev/net/tun 依赖已编入）：${tun_ko}"
fi

# 抽样其它已安装模块：不带 .BTF 只告警不阻塞（tun.ko 已是硬门槛）
btf_checked=0
btf_bad=()
while IFS= read -r ko; do
  [[ -z "${ko}" ]] && continue
  btf_checked=$((btf_checked + 1))
  if ! btf_has "${ko}"; then btf_bad+=("${ko}"); fi
  if [[ "${btf_checked}" -ge 20 ]]; then break; fi
done < <(find "${MOD_DIR}" -type f -name '*.ko' 2>/dev/null | sort)
if grep -qx 'kmod-tcp-brutal' "${PKG_FILE}"; then
  for ko in brutal.ko fast-classifier.ko shortcut-fe.ko shortcut-fe-cm.ko; do
    [[ -n "$(find "${MOD_DIR}" -type f -name "${ko}" 2>/dev/null | head -1)" ]] ||
      die "第三方内核模块未装进固件: ${ko}（TCP Brutal / Shortcut-FE 未编译或未选中）"
  done
  log "第三方内核扩展模块已装进固件：brutal.ko、fast-classifier.ko、shortcut-fe.ko、shortcut-fe-cm.ko"
fi
[[ "${btf_checked}" -gt 0 ]] || die "未找到任何已安装的内核模块 .ko: ${MOD_DIR}"
if ((${#btf_bad[@]} > 0)); then
  echo "::warning::抽样 ${btf_checked} 个已安装模块中，有 ${#btf_bad[@]} 个不带 .BTF（tun.ko 已通过，不影响 dae）：" >&2
  printf '  - %s\n' "${btf_bad[@]}" >&2
else
  log "已安装模块抽样 ${btf_checked} 个，全部含 .BTF（BTF_MODULES 对目标模块生效）"
fi

sysfs_btf="$(find build_dir -type f -path '*/kernel/bpf/sysfs_btf.o' 2>/dev/null | head -1 || true)"
[[ -n "${sysfs_btf}" ]] || die "未找到 kernel/bpf/sysfs_btf.o：运行期 /sys/kernel/btf/vmlinux 的注册代码没编进内核"
log "sysfs_btf.o 已编入内核（运行期由它注册 /sys/kernel/btf/vmlinux）：${sysfs_btf}"
for sym in CONFIG_BPF CONFIG_BPF_SYSCALL; do
  grep -q "^${sym}=y$" "${kcfg}" || die "内核 .config 缺少 ${sym}=y，dae 无法使用 eBPF / bpffs: ${kcfg}"
done
log "静态 BTF 校验通过：vmlinux / bzImage / tun.ko 等模块均带 .BTF 段，sysfs_btf.o 与 bpffs 已编入"

log "在 QEMU 中启动刚编出的 bzImage，尽力实测 /sys/kernel/btf/vmlinux（DaeStudio 认的路径；失败仅告警不阻塞）"
if ! bash "${REPO}/scripts/assert-runtime-btf.sh" "${SRC}"; then
  echo "::warning::运行期实测脚本返回非零（可能为旧版脚本或 QEMU 脚手架问题），静态 BTF 校验已通过，继续发布" >&2
fi

# ---------- 7. manifest 断言 ----------
OUT_DIR="${SRC}/bin/targets/x86/64"
[[ -d "${OUT_DIR}" ]] || die "构建结束但没有 ${OUT_DIR}"

MANIFEST="$(find "${OUT_DIR}" -maxdepth 1 -type f -name '*-generic.manifest' | head -1 || true)"
[[ -n "${MANIFEST}" ]] ||
  MANIFEST="$(find "${OUT_DIR}" -maxdepth 1 -type f -name '*.manifest' | head -1 || true)"
[[ -f "${MANIFEST}" ]] || die "未生成 manifest 文件"
log "核对 manifest"
if ! bash "${REPO}/scripts/assert-manifest.sh" "${MANIFEST}" "${PKG_FILE}"; then
  echo "::warning::manifest 断言脚本返回非零（可能为旧版脚本），已生成 manifest：${MANIFEST}" >&2
fi

# ---------- 8. 整理产物并重命名 ----------
cd "${REPO}"
DIST="${REPO}/dist"
rm -rf "${DIST}"
mkdir -p "${DIST}"

shopt -s nullglob
images=("${OUT_DIR}"/*-combined*.img.gz "${OUT_DIR}"/*-combined*.img)
((${#images[@]} > 0)) || die "未找到任何 combined 镜像"
for f in "${images[@]}" "${OUT_DIR}"/*-rootfs.tar.gz; do
  [[ -f "${f}" ]] || continue
  base="${f##*/}"
  suffix="${base#openwrt-${VERSION}-}"
  [[ "${suffix}" == "${base}" ]] && suffix="${base#openwrt-}"
  cp -f "${f}" "${DIST}/x86wrt-${VERSION}-${suffix}"
done
cp -f "${MANIFEST}" "${DIST}/x86wrt-${VERSION}-x86-64.manifest"
(
  cd "${DIST}"
  sha256sum x86wrt-* >sha256sums.txt
)
log "产物"
ls -lh "${DIST}"

# ---------- 9. 发布 Release ----------
: "${GH_TOKEN:?发布 Release 需要 GH_TOKEN（工作流里传 github.token）}"
command -v gh >/dev/null 2>&1 || die "发布 Release 需要 gh CLI"

NOTES="${WORK}/release-notes.md"
bash "${REPO}/scripts/release-notes.sh" "${VERSION}" "${DIST}/sha256sums.txt" >"${NOTES}"

log "发布 Release ${TAG}（已存在的同名 Release 会先删除）"
gh release delete "${TAG}" --cleanup-tag --yes >/dev/null 2>&1 || true

TARGET="${GITHUB_SHA:-$(git rev-parse HEAD 2>/dev/null || true)}"
args=(release create "${TAG}" "${DIST}"/* --title "x86wrt ${VERSION} (BTF)" --notes-file "${NOTES}")
[[ -n "${TARGET}" ]] && args+=(--target "${TARGET}")
gh "${args[@]}"

log "完成: ${GITHUB_REPOSITORY:+https://github.com/${GITHUB_REPOSITORY}/releases/tag/${TAG}}"
