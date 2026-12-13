#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARCH="${1:-x64}"

case "$ARCH" in
  x64|win-x64)
    TARGET="x86_64-pc-windows-msvc"
    OUT_DIR="$ROOT/build/win-x64"
    ;;
  arm64|win-arm64)
    TARGET="aarch64-pc-windows-msvc"
    OUT_DIR="$ROOT/build/win-arm64"
    ;;
  *)
    echo "usage: $0 [x64|arm64]" >&2
    exit 1
    ;;
esac

export PATH="/opt/homebrew/opt/llvm/bin:/opt/homebrew/opt/lld/bin:$HOME/.cargo/bin:$PATH"

echo "building frontend..."
(cd "$ROOT" && bun run build)

echo "building Velvet.exe ($TARGET)..."
(cd "$ROOT/src-tauri" && cargo xwin build --release --target "$TARGET")

mkdir -p "$OUT_DIR"
cp "$ROOT/src-tauri/target/$TARGET/release/Velvet.exe" "$OUT_DIR/Velvet.exe"
ls -lh "$OUT_DIR/Velvet.exe"
