#!/usr/bin/env bash
set -euo pipefail

# cross-builds the windows installer from macos with cargo-xwin and makensis
# usage: VERSION=1.2.3 ./windows/scripts/build.sh [x64|arm64]
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARCH="${1:-x64}"
VERSION="${VERSION:-0.0.0}"

case "$ARCH" in
  x64|win-x64) ARCH=x64 TARGET="x86_64-pc-windows-msvc" ;;
  arm64|win-arm64) ARCH=arm64 TARGET="aarch64-pc-windows-msvc" ;;
  *)
    echo "usage: $0 [x64|arm64]" >&2
    exit 1
    ;;
esac

export PATH="/opt/homebrew/opt/llvm/bin:/opt/homebrew/opt/lld/bin:$HOME/.cargo/bin:$PATH"

cd "$ROOT"
bun install --frozen-lockfile
bun tauri build --runner cargo-xwin --target "$TARGET" --bundles nsis --config "{\"version\":\"$VERSION\"}"

OUT_DIR="$ROOT/build"
mkdir -p "$OUT_DIR"
cp "src-tauri/target/$TARGET/release/bundle/nsis/Velvet_${VERSION}_${ARCH}-setup.exe" "$OUT_DIR/Velvet-Setup-$ARCH.exe"
ls -lh "$OUT_DIR/Velvet-Setup-$ARCH.exe"
