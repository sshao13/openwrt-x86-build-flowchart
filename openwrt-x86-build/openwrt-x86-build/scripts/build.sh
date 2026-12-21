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
log "渲染 .config 种子（x86/64 generic · rootfs 1024 MB · CONFIG_KERNEL_DEBUG_INFO_BTF=y）"
python3 "${REPO}/scripts/render-config.py" "${PKG_FILE}" >"${SRC}/.config"

log "make defconfig"
make defconfig

log "校验 defconfig 结果（目标 / BTF / 包是否全部保留）"
bash "${REPO}/scripts/assert-config.sh" "${PKG_FILE}"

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

# ---------- 6. 核对 BTF 真的编进内核 ----------
log "校验 BTF（内核 .config / sysfs_btf.o / vmlinux / bzImage / 内核模块）"
bash "${REPO}/scripts/assert-btf.sh" "${SRC}"

log "在 QEMU 中启动刚编出的 bzImage，尽力实测 /sys/kernel/btf/vmlinux（DaeStudio 认的路径；失败仅告警不阻塞）"
bash "${REPO}/scripts/assert-runtime-btf.sh" "${SRC}"

# ---------- 7. manifest 断言 ----------
OUT_DIR="${SRC}/bin/targets/x86/64"
[[ -d "${OUT_DIR}" ]] || die "构建结束但没有 ${OUT_DIR}"

MANIFEST="$(find "${OUT_DIR}" -maxdepth 1 -type f -name '*-generic.manifest' | head -1 || true)"
[[ -n "${MANIFEST}" ]] ||
  MANIFEST="$(find "${OUT_DIR}" -maxdepth 1 -type f -name '*.manifest' | head -1 || true)"
[[ -f "${MANIFEST}" ]] || die "未生成 manifest 文件"
log "核对 manifest"
bash "${REPO}/scripts/assert-manifest.sh" "${MANIFEST}" "${PKG_FILE}"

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
