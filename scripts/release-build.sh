#!/usr/bin/env bash
# Build pure-static Release assets for Qingya (unified single Rust binary).
# Usage: ./scripts/release-build.sh [output-dir]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFEST="$ROOT/backend/Cargo.toml"
OUT="${1:-"$ROOT/dist/release"}"
TARGET_DIR="${CARGO_TARGET_DIR:-"$ROOT/backend/target"}"
mkdir -p "$OUT"

export PATH="${HOME}/.cargo/bin:${PATH:-}"

if ! command -v cargo >/dev/null 2>&1; then
  echo "cargo not found in PATH" >&2
  exit 1
fi
if ! command -v zig >/dev/null 2>&1; then
  echo "zig not found in PATH (required by cargo-zigbuild)" >&2
  exit 1
fi
if ! command -v cargo-zigbuild >/dev/null 2>&1; then
  echo "cargo-zigbuild not found in PATH (install via: cargo install --locked cargo-zigbuild)" >&2
  exit 1
fi

VERSION_TAG="${QINGYA_BUILD_VERSION:-${AGENT_STATUS_VERSION:-${GITHUB_REF_NAME:-}}}"
if [[ -z "$VERSION_TAG" ]]; then
  VERSION_TAG="$(git -C "$ROOT" describe --tags --always 2>/dev/null || echo dev)"
fi
export QINGYA_BUILD_VERSION="$VERSION_TAG"
echo "QINGYA_BUILD_VERSION=$QINGYA_BUILD_VERSION"

# 强制 Linux musl 目标启用纯静态 CRT 链接，确保零宿主机 libc/OpenSSL 动态依赖
export CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_RUSTFLAGS="${CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_RUSTFLAGS:-} -C target-feature=+crt-static"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUSTFLAGS="${CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUSTFLAGS:-} -C target-feature=+crt-static"

build_one() {
  local target="$1" asset_name="$2" bin_name="$3"
  echo "building ${asset_name} (${target})"
  cargo zigbuild --release --locked \
    --manifest-path "$MANIFEST" \
    --bin qingya \
    --target "$target"
  local built="${TARGET_DIR}/${target}/release/${bin_name}"
  if [[ ! -f "$built" ]]; then
    echo "expected binary not found: $built" >&2
    exit 1
  fi
  cp -f "$built" "$OUT/$asset_name"
  if [[ "$bin_name" != *.exe ]]; then
    chmod 755 "$OUT/$asset_name"
  fi
}

build_one x86_64-unknown-linux-musl qingya-linux-amd64 qingya
build_one aarch64-unknown-linux-musl qingya-linux-arm64 qingya
build_one x86_64-pc-windows-gnu qingya-windows-amd64.exe qingya.exe

if [[ "$(uname -s)" == "Linux" && "$(uname -m)" == "x86_64" ]]; then
  echo "smoke check: qingya-linux-amd64 --version"
  "$OUT/qingya-linux-amd64" --version
  if command -v ldd >/dev/null 2>&1; then
    ldd_out="$(ldd "$OUT/qingya-linux-amd64" 2>&1 || true)"
    echo "ldd: $ldd_out"
    if ! printf '%s' "$ldd_out" | grep -Eqi 'not a dynamic executable|statically linked'; then
      echo "error: qingya-linux-amd64 is not statically linked" >&2
      exit 1
    fi
  fi
fi

(
  cd "$OUT"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum qingya-linux-amd64 qingya-linux-arm64 qingya-windows-amd64.exe >sha256sums.txt
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 qingya-linux-amd64 qingya-linux-arm64 qingya-windows-amd64.exe >sha256sums.txt
  else
    echo "warning: no sha256 tool; skip sha256sums.txt" >&2
  fi
)

echo "done: $OUT"
ls -la "$OUT"
