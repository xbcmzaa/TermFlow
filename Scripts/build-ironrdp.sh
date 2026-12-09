#!/usr/bin/env bash
# 构建 TermFlow 的 IronRDP Rust 协议核心，并把产物放到 Rust/termflow-rdp/build/。
#
# 为什么需要先跑这个脚本：SwiftPM 不会执行 cargo。只有产物存在时，
# Package.swift 才会加入 TermFlowIronRDP target（避免干净检出直接构建失败）。
#
# 用法：
#   Scripts/build-ironrdp.sh           # release（默认，SwiftPM 链接用）
#   Scripts/build-ironrdp.sh debug     # debug
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFEST="$ROOT/Rust/termflow-rdp/Cargo.toml"
OUT="$ROOT/Rust/termflow-rdp/build"
PROFILE="${1:-release}"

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

CARGO_ARGS=(build --manifest-path "$MANIFEST")
if [[ "$PROFILE" == "release" ]]; then
  CARGO_ARGS+=(--release)
fi
cargo "${CARGO_ARGS[@]}"

TARGET_DIR="$ROOT/Rust/termflow-rdp/target/$PROFILE"
mkdir -p "$OUT"
cp "$TARGET_DIR/libtermflow_rdp.a" "$OUT/"
cp "$TARGET_DIR/libtermflow_rdp.dylib" "$OUT/"
# 固定 install_name，SwiftPM 以 @rpath 解析（rpath 由 Package.swift 注入）。
install_name_tool -id @rpath/libtermflow_rdp.dylib "$OUT/libtermflow_rdp.dylib"

echo "IronRDP core built ($PROFILE): $OUT/libtermflow_rdp.{a,dylib}"
