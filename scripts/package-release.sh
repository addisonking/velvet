#!/usr/bin/env zsh
set -euo pipefail

# local equivalent of the release workflow's packaging step. honors MARKETING_VERSION /
# CURRENT_PROJECT_VERSION from the environment, like build.sh does
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT_DIR/dist"

cd "$ROOT_DIR"
./scripts/build.sh

APP_PATH="$ROOT_DIR/build/Velvet.app"
rm -rf "$DIST"
mkdir -p "$DIST"

ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$DIST/Velvet.zip"
hdiutil create -volname "Velvet" -srcfolder "$APP_PATH" -ov -format UDZO "$DIST/Velvet.dmg"
(cd "$DIST" && shasum -a 256 Velvet.zip Velvet.dmg > checksums.txt)

echo "Packaged into $DIST:"
ls -lh "$DIST"
