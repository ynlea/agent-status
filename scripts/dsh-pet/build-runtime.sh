#!/usr/bin/env bash
set -euo pipefail

# 可复现构建基于 PC2005-cloud/dsh-pet（MIT）的补丁运行时绿色包。
# 用法：bash scripts/dsh-pet/build-runtime.sh [upstream_tag] [win32|linux] [out_dir]

UPSTREAM_REPO="${DSH_PET_UPSTREAM_REPO:-https://github.com/PC2005-cloud/dsh-pet.git}"
UPSTREAM_TAG="${1:-v0.4.12}"
TARGET_PLATFORM="${2:-linux}"
OUT_DIR="${3:-$(pwd)/dist/dsh-pet-runtime}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORK_DIR="$(mktemp -d)"

cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

mkdir -p "$OUT_DIR"

echo "[dsh-pet-build] 克隆上游 ${UPSTREAM_REPO} @ ${UPSTREAM_TAG}"
git clone --depth 1 --branch "$UPSTREAM_TAG" "$UPSTREAM_REPO" "$WORK_DIR/upstream"

PKG_DIR="$WORK_DIR/upstream/dsh-pet"
echo "[dsh-pet-build] 应用最小运行时落盘补丁"
node "$SCRIPT_DIR/apply-patch.mjs" "$PKG_DIR"

pushd "$PKG_DIR" >/dev/null
pnpm install --frozen-lockfile
pnpm run bundle
pnpm run build:desktop-core
pnpm run typecheck
DSH_PET_ALLOW_ELECTRON_DOWNLOAD=1 npm run dist -- "$TARGET_PLATFORM"

if [ "$TARGET_PLATFORM" = "win32" ]; then
  UNPACKED="dist-app/win-unpacked"
  cp "$WORK_DIR/upstream/LICENSE" "$UNPACKED/LICENSE.dsh-pet"
  ASSET_NAME="dsh-pet-runtime-windows-amd64.zip"
  (cd "$UNPACKED" && zip -qr "$OUT_DIR/$ASSET_NAME" .)
elif [ "$TARGET_PLATFORM" = "linux" ]; then
  UNPACKED="dist-app/linux-unpacked"
  cp "$WORK_DIR/upstream/LICENSE" "$UNPACKED/LICENSE.dsh-pet"
  ASSET_NAME="dsh-pet-runtime-linux-amd64.tar.gz"
  tar -czf "$OUT_DIR/$ASSET_NAME" -C "$UNPACKED" .
else
  echo "[dsh-pet-build] 不支持的平台：$TARGET_PLATFORM（仅支持 win32 / linux）" >&2
  exit 2
fi
popd >/dev/null

(cd "$OUT_DIR" && sha256sum "$ASSET_NAME" > "${ASSET_NAME}.sha256")
echo "[dsh-pet-build] 完成：$OUT_DIR/$ASSET_NAME"
