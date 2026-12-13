#!/usr/bin/env zsh
set -euo pipefail

# signs a CI-built draft release with the update key from your keychain and publishes it
# usage: ./scripts/sign-release.sh v1.2.3 [--replace]
TAG="${1:?usage: sign-release.sh vX.Y.Z [--replace]}"
REPLACE="${2:-}"
REPO="addisonking/velvet"
KEYCHAIN_SERVICE="com.velvet.app.update-signing-key"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
INSTALLERS=(Velvet-Setup-x64.exe Velvet-Setup-arm64.exe)
FILES=(Velvet.zip Velvet.dmg $INSTALLERS)
trap 'rm -rf "$WORK"' EXIT

[[ "$(gh release view "$TAG" -R "$REPO" --json isDraft --jq .isDraft)" == "true" ]] || {
  echo "$TAG is not a draft release" >&2
  exit 1
}
ASSETS=$(gh release view "$TAG" -R "$REPO" --json assets --jq '.assets[].name')
if [[ "$ASSETS" == *Velvet.zip.sig* && "$REPLACE" != "--replace" ]]; then
  echo "$TAG already has a signature (legacy CI key?). Pass --replace to overwrite it." >&2
  exit 1
fi

gh release download "$TAG" -R "$REPO" ${FILES/#/--pattern=} -p checksums.txt -D "$WORK"
(cd "$WORK" && shasum -a 256 -c checksums.txt)

# only sign what the release workflow on main actually built
for f in $FILES; do
  gh attestation verify "$WORK/$f" --repo "$REPO" \
    --source-ref refs/heads/main \
    --signer-workflow "$REPO/.github/workflows/release.yml" >/dev/null
done

ditto -xk "$WORK/Velvet.zip" "$WORK/app"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$WORK/app/Velvet.app/Contents/Info.plist")
[[ "v$VERSION" == "$TAG" ]] || { echo "zip contains v$VERSION, expected $TAG" >&2; exit 1; }
for f in $INSTALLERS; do
  # VS_FIXEDFILEINFO product version, which windows copies check before installing
  WIN_VERSION=$(python3 -I -c 'import struct,sys; d=open(sys.argv[1],"rb").read(); i=d.find(b"\xbd\x04\xef\xfe"); ms,ls=struct.unpack("<II",d[i+16:i+24]); print(f"{ms>>16}.{ms&0xffff}.{ls>>16}" if i>=0 else "")' "$WORK/$f")
  [[ "v$WIN_VERSION" == "$TAG" ]] || { echo "$f is v$WIN_VERSION, expected $TAG" >&2; exit 1; }
done
SHA=$(gh release view "$TAG" -R "$REPO" --json targetCommitish --jq .targetCommitish)
echo "Signing Velvet $VERSION built from $SHA"

# installed copies verify with the key the current latest release shipped, so sign for that one
PREV_TAG=$(gh release view -R "$REPO" --json tagName --jq .tagName)
git -C "$ROOT_DIR" fetch -q --tags origin
embedded_key() { # file, sed pattern
  local key
  key=$(git -C "$ROOT_DIR" show "$PREV_TAG:$1" 2>/dev/null | sed -n "$2") || true
  # first updater release: the previous release shipped no updater, so sign for the key this build embeds
  [[ -n "$key" ]] || key=$(git -C "$ROOT_DIR" show "$SHA:$1" | sed -n "$2")
  [[ -n "$key" ]] || { echo "couldn't read the update public key from $1" >&2; exit 1; }
  echo "$key"
}
MAC_KEY=$(embedded_key Sources/Velvet/UpdateChecker.swift 's/.*updatePublicKey = "\(.*\)".*/\1/p')
WIN_KEY=$(embedded_key windows/src-tauri/src/update.rs 's/.*UPDATE_PUBLIC_KEY: &str = "\(.*\)".*/\1/p')
PRIVATE_KEY="$(security find-generic-password -s "$KEYCHAIN_SERVICE" -w)"
sign() { # file, public key
  VELVET_UPDATE_PUBLIC_KEY="$2" VELVET_UPDATE_PRIVATE_KEY="$PRIVATE_KEY" \
    swift "$ROOT_DIR/scripts/sign-update.swift" "$WORK/$1" > "$WORK/$1.sig"
}
sign Velvet.zip "$MAC_KEY"
for f in $INSTALLERS; do sign "$f" "$WIN_KEY"; done
SIGS=(Velvet.zip.sig ${INSTALLERS/%/.sig})
(cd "$WORK" && shasum -a 256 $FILES $SIGS > checksums.txt)

gh release upload "$TAG" -R "$REPO" --clobber ${SIGS/#/$WORK/} "$WORK/checksums.txt"
gh release edit "$TAG" -R "$REPO" --draft=false --latest
echo "Published $TAG"
