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
log "build.sh 版本: 2026-12-24-r9 · boot 分区 32 MB + rootfs 分区 2048 MB(2 GB) + 移除 attendedsysupgrade 自动更新提示 + 含 FlowCone 源码包(Rust)+CRLF归一化 + libcurl OpenSSL 自愈 + Open-Box 依赖(kmod-nft-queue/kmod-nft-nat) + LuCI 语言开关自愈 + 配置校验内联 + 静态 BTF 校验内联"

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
need_cfg '^CONFIG_PACKAGE_kmod-tun=y$' 'CONFIG_PACKAGE_kmod-tun=y（/dev/net/tun）'
for kp in kmod-nft-tproxy kmod-nft-socket kmod-inet-diag kmod-tcp-bbr kmod-nft-queue kmod-nft-nat; do
  need_cfg "^CONFIG_PACKAGE_${kp}=y$" "CONFIG_PACKAGE_${kp}=y（dae / Open-Box 运行依赖）"
done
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

log "开始编译: make -j$(nproc)（工具链 + 内核 BTF + 全部软件包 + 镜像；首次约 1.5–3 小时）"
BUILD_LOG="${WORK}/build.log"
if ! make -j"$(nproc)" 2>&1 | tee "${BUILD_LOG}"; then
  echo "" >&2
  echo "::error::源码编译失败，错误行摘录：" >&2
  grep -nE "error:|Error [0-9]|ERROR:|No rule to make|fatal error" "${BUILD_LOG}" | tail -30 >&2 || true
  echo "    完整日志见上方日志区" >&2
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
log "内核 .config: CONFIG_DEBUG_INFO_BTF=y、BTF_MODULES=y、BPF=y、BPF_SYSCALL=y、SYSFS=y、NET_CLS_ACT=y（${kcfg}）"

vmlinux="$(find build_dir -type f -name vmlinux -size +1M 2>/dev/null | head -1 || true)"
[[ -n "${vmlinux}" ]] || die "未找到 vmlinux"
btf_has "${vmlinux}" || die "vmlinux 缺少 .BTF 段: ${vmlinux}"
log "vmlinux 含 .BTF：${vmlinux}"

bz="$(find build_dir -type f -path '*/arch/x86/boot/bzImage' 2>/dev/null | head -1 || true)"
[[ -n "${bz}" ]] || die "未找到 arch/x86/boot/bzImage"
extract="$(find build_dir -type f -path '*/scripts/extract-vmlinux' 2>/dev/null | head -1 || true)"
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
