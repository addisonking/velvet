#!/bin/zsh
# builds build/Velvet.app
set -euo pipefail
cd "${0:A:h}/.."

swift build -c release
APP=build/Velvet.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/Velvet" "$APP/Contents/MacOS/Velvet"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# release builds stamp the version from the tag (release.yml); local builds keep the plist values.
# must happen before codesign, which seals Info.plist
if [[ -n "${MARKETING_VERSION:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $MARKETING_VERSION" "$APP/Contents/Info.plist"
fi
if [[ -n "${CURRENT_PROJECT_VERSION:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $CURRENT_PROJECT_VERSION" "$APP/Contents/Info.plist"
fi

clang -dynamiclib -fobjc-arc -O2 -arch arm64 -arch x86_64 -mmacosx-version-min=26.0 \
  -framework Foundation Bridge/VelvetBridge.m -o "$APP/Contents/Resources/VelvetBridge.dylib"

rm -rf build/AppIcon.iconset
swift scripts/make-icon.swift assets/icon.svg build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

SIGN_ID=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/{print $2; exit}')
SIGN_ID=${SIGN_ID:--}
codesign --force --sign "$SIGN_ID" "$APP/Contents/Resources/VelvetBridge.dylib"
codesign --force --sign "$SIGN_ID" "$APP"
echo "built $APP (signed: $SIGN_ID)"
