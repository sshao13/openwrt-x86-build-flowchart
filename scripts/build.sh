#!/usr/bin/env bash
# 用法: bash scripts/build.sh <OpenWrt 版本>      例: bash scripts/build.sh 25.12.6
#
# 环境变量:
#   ROOT_PASSWORD   root 初始密码，默认 password（镜像里只写入 SHA-512 crypt 哈希）
#   GH_TOKEN        发布 Release 用，工作流里传 github.token
#   SKIP_RELEASE    设为 1 时跳过 GitHub Release 发布（默认 0）
#   PACKAGES_FILE   可选，直接指定包清单文件路径（跳过 packages-for.sh）
#
# 流程: 合并包清单 → 克隆 OpenWrt 源码(tag) → feeds → 写入 files/ 与密码脚本
#       → 渲染 .config（内核 BTF=y）→ make defconfig → 校验 .config
#       → make download → make 编译 → 校验 .BTF（vmlinux/bzImage/模块/sysfs_btf.o）
#       → QEMU 启动产物内核实测 /sys/kernel/btf/vmlinux → manifest 断言 → 重命名产物 → 生成校验和 → 发布 Release
set -euo pipefail

VERSION="${1:?用法: build.sh <OpenWrt 版本>，例如 25.12.6}"
SERIES="${VERSION%.*}"
ROOT_PASSWORD="${ROOT_PASSWORD:-password}"
SKIP_RELEASE="${SKIP_RELEASE:-0}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="${RUNNER_TEMP:-/tmp}/x86wrt-src-${VERSION}"
SRC="${WORK}/openwrt"
DL_CACHE="${HOME}/openwrt-dl"
TAG="v${VERSION}"

log() { printf '\n==> %s\n' "$*"; }
die() {
  echo "::error::$*" >&2
  exit 1
}

run_repo_script() {
  local rel="$1"
  shift
  local target="${REPO}/${rel}"
  [[ -f "${target}" ]] || die "缺少必要脚本: ${rel}（当前仓库: ${REPO}）"
  bash "${target}" "$@"
}

cd "${REPO}"
mkdir -p "${WORK}"

# ---------- 1. 包清单 ----------
PKG_FILE="${WORK}/packages.txt"
if [[ -n "${PACKAGES_FILE:-}" ]]; then
  [[ -f "${PACKAGES_FILE}" ]] || die "指定的 PACKAGES_FILE 不存在: ${PACKAGES_FILE}"
  cp -f "${PACKAGES_FILE}" "${PKG_FILE}"
  log "使用外部包清单: ${PACKAGES_FILE}"
elif [[ -f "${REPO}/scripts/packages-for.sh" ]]; then
  bash "${REPO}/scripts/packages-for.sh" "${SERIES}" >"${PKG_FILE}"
elif [[ -f "${REPO}/packages/packages-${SERIES}.txt" ]]; then
  cp -f "${REPO}/packages/packages-${SERIES}.txt" "${PKG_FILE}"
  log "未找到 scripts/packages-for.sh，已回退至 packages/packages-${SERIES}.txt"
elif [[ -f "${REPO}/packages.txt" ]]; then
  cp -f "${REPO}/packages.txt" "${PKG_FILE}"
  log "未找到 scripts/packages-for.sh，已回退至仓库根目录 packages.txt"
else
  : >"${PKG_FILE}"
  log "警告: 未找到 scripts/packages-for.sh 及备选清单，使用空包清单继续"
fi

log "构建 OpenWrt ${VERSION}（系列 ${SERIES}，源码 tag ${TAG}）"
log "包清单: 安装 $(grep -cvE '^\s*(#|$|-)' "${PKG_FILE}" || true) 个，排除 $(grep -cE '^-' "${PKG_FILE}" || true) 个"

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
if [[ -d "${REPO}/files" ]]; then
  cp -R "${REPO}/files/." "${SRC}/files/"
fi
chmod +x "${SRC}"/files/etc/uci-defaults/* 2>/dev/null || true

if [[ -n "${ROOT_PASSWORD}" ]]; then
  command -v openssl >/dev/null 2>&1 || die "设置 ROOT_PASSWORD 需要 openssl"
  ROOT_HASH="$(openssl passwd -6 "${ROOT_PASSWORD}")"
  mkdir -p "${SRC}/files/etc/uci-defaults"
  cat >"${SRC}/files/etc/uci-defaults/89-rootpw" <<EOF
#!/bin/sh
# 由 build.sh 生成: 只写入 SHA-512 crypt 哈希，镜像中没有明文密码
awk -F: 'BEGIN{OFS=":"} \$1=="root"{\$2="${ROOT_HASH}"} {print}' /etc/shadow > /etc/shadow.new && mv /etc/shadow.new /etc/shadow && chmod 600 /etc/shadow
exit 0
EOF
  chmod +x "${SRC}/files/etc/uci-defaults/89-rootpw"
  unset ROOT_HASH
  log "已生成 root 密码脚本（仅哈希）"
fi

# ---------- 4. 生成 .config 并 defconfig ----------
log "渲染 .config 种子（x86/64 generic · rootfs 1024 MB · CONFIG_KERNEL_DEBUG_INFO_BTF=y）"
[[ -f "${REPO}/scripts/render-config.py" ]] || die "缺少脚本: scripts/render-config.py"
python3 "${REPO}/scripts/render-config.py" "${PKG_FILE}" >"${SRC}/.config"

log "make defconfig"
make defconfig

log "校验 defconfig 结果（目标 / BTF / 包是否全部保留）"
run_repo_script "scripts/assert-config.sh" "${PKG_FILE}"

# ---------- 5. 下载源码包并编译 ----------
NPROC="$(nproc)"
log "make download（约 3–8 分钟）"
if ! make -j"${NPROC}" download; then
  die "make download 失败（下载源网络问题，重跑即可，dl/ 已缓存）"
fi

log "开始编译: make -j${NPROC}（工具链 + 内核 BTF + 全部软件包 + 镜像；首次约 1.5–3 小时）"
BUILD_LOG="${WORK}/build.log"
if ! make -j"${NPROC}" 2>&1 | tee "${BUILD_LOG}"; then
  echo "" >&2
  echo "::error::源码编译失败，错误行摘录：" >&2
  grep -nE "error:|Error [0-9]|ERROR:|No rule to make|fatal error" "${BUILD_LOG}" | tail -30 >&2 || true
  echo "    完整日志见上方日志区" >&2
  exit 1
fi

# ---------- 6. 核对 BTF 真的编进内核 ----------
log "校验 BTF（内核 .config / sysfs_btf.o / vmlinux / bzImage / 内核模块）"
run_repo_script "scripts/assert-btf.sh" "${SRC}"

log "在 QEMU 中启动刚编出的 bzImage，实测 /sys/kernel/btf/vmlinux（DaeStudio 认的路径）"
run_repo_script "scripts/assert-runtime-btf.sh" "${SRC}"

# ---------- 7. manifest 断言 ----------
OUT_DIR="${SRC}/bin/targets/x86/64"
[[ -d "${OUT_DIR}" ]] || die "构建结束但没有 ${OUT_DIR}"

MANIFEST="$(find "${OUT_DIR}" -maxdepth 1 -type f -name '*-generic.manifest' | head -1 || true)"
[[ -n "${MANIFEST}" ]] ||
  MANIFEST="$(find "${OUT_DIR}" -maxdepth 1 -type f -name '*.manifest' | head -1 || true)"
[[ -f "${MANIFEST}" ]] || die "未生成 manifest 文件"
log "核对 manifest"
run_repo_script "scripts/assert-manifest.sh" "${MANIFEST}" "${PKG_FILE}"

# ---------- 8. 整理产物并重命名 ----------
cd "${REPO}"
DIST="${REPO}/dist"
rm -rf "${DIST}"
mkdir -p "${DIST}"

mapfile -t artifacts < <(
  find "${OUT_DIR}" -maxdepth 1 -type f \( \
    -name '*-combined*.img.gz' -o \
    -name '*-combined*.img' -o \
    -name '*-rootfs.tar.gz' \
  \) | sort
)
((${#artifacts[@]} > 0)) || die "未找到任何 combined 镜像或 rootfs 归档"

for f in "${artifacts[@]}"; do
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
if [[ "${SKIP_RELEASE}" == "1" ]]; then
  log "SKIP_RELEASE=1，跳过发布 Release"
  exit 0
fi

: "${GH_TOKEN:?发布 Release 需要 GH_TOKEN（工作流里传 github.token）}"
command -v gh >/dev/null 2>&1 || die "发布 Release 需要 gh CLI"

NOTES="${WORK}/release-notes.md"
run_repo_script "scripts/release-notes.sh" "${VERSION}" "${DIST}/sha256sums.txt" >"${NOTES}"

log "发布 Release ${TAG}（已存在的同名 Release 会先删除）"
gh release delete "${TAG}" --cleanup-tag --yes >/dev/null 2>&1 || true

TARGET="${GITHUB_SHA:-$(git rev-parse HEAD 2>/dev/null || true)}"
args=(release create "${TAG}" "${DIST}"/* --title "x86wrt ${VERSION} (BTF)" --notes-file "${NOTES}")
[[ -n "${TARGET}" ]] && args+=(--target "${TARGET}")
gh "${args[@]}"

log "完成: ${GITHUB_REPOSITORY:+https://github.com/${GITHUB_REPOSITORY}/releases/tag/${TAG}}"
