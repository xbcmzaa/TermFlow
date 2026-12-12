#!/usr/bin/env bash
# 构建 TermFlow 的 IronRDP Rust 协议核心，并把产物放到 Rust/termflow-rdp/build/。
#
# 产物为 arm64 + x86_64 通用二进制（Apple Silicon 与 Intel 共用同一安装包）。
#
# 为什么需要先跑这个脚本：SwiftPM 不会执行 cargo。Package.swift 把 Rust 产物
# 作为硬依赖：产物缺失时 manifest 直接报错退出，不做静默回退，因此干净检出
# 必须先运行本脚本再构建。
#
# 用法：
#   Scripts/build-ironrdp.sh           # release（默认，SwiftPM 链接用）
#   Scripts/build-ironrdp.sh debug     # debug
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFEST="$ROOT/Rust/termflow-rdp/Cargo.toml"
OUT="$ROOT/Rust/termflow-rdp/build"
PROFILE="${1:-release}"
TARGETS=(aarch64-apple-darwin x86_64-apple-darwin)

if [[ "$PROFILE" != "release" && "$PROFILE" != "debug" ]]; then
  echo "usage: $0 [release|debug]" >&2
  exit 64
fi

if ! command -v cargo >/dev/null 2>&1; then
  if [[ -x "$HOME/.cargo/bin/cargo" ]]; then
    export PATH="$HOME/.cargo/bin:$PATH"
  else
    echo "cargo not found; install Rust (rustup) or add ~/.cargo/bin to PATH" >&2
    exit 69
  fi
fi

INSTALLED_TARGETS="$(rustup target list --installed 2>/dev/null || true)"
for target in "${TARGETS[@]}"; do
  if ! grep -qx "$target" <<<"$INSTALLED_TARGETS"; then
    echo "缺少 Rust target $target；先执行: rustup target add $target" >&2
    exit 69
  fi
done

CARGO_ARGS=(build --manifest-path "$MANIFEST")
if [[ "$PROFILE" == "release" ]]; then
  CARGO_ARGS+=(--release)
fi

LIPO_INPUTS=()
for target in "${TARGETS[@]}"; do
  echo "==> cargo build ($PROFILE, $target)"
  cargo "${CARGO_ARGS[@]}" --target "$target"
  LIPO_INPUTS+=("$ROOT/Rust/termflow-rdp/target/$target/$PROFILE")
done

mkdir -p "$OUT"
lipo -create \
  "${LIPO_INPUTS[@]/%//libtermflow_rdp.dylib}" \
  -output "$OUT/libtermflow_rdp.dylib"
lipo -create \
  "${LIPO_INPUTS[@]/%//libtermflow_rdp.a}" \
  -output "$OUT/libtermflow_rdp.a"

# 固定 install_name，SwiftPM 以 @rpath 解析（rpath 由 Package.swift 注入）。
install_name_tool -id @rpath/libtermflow_rdp.dylib "$OUT/libtermflow_rdp.dylib"

echo "IronRDP core built ($PROFILE): $OUT/libtermflow_rdp.{a,dylib}"
lipo -info "$OUT/libtermflow_rdp.dylib"
