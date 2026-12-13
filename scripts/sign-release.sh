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

gh release download "$TAG" -R "$REPO" -p Velvet.zip -p Velvet.dmg -p checksums.txt -D "$WORK"
(cd "$WORK" && shasum -a 256 -c checksums.txt --ignore-missing)

# only sign what the release workflow on main actually built
for f in Velvet.zip Velvet.dmg; do
  gh attestation verify "$WORK/$f" --repo "$REPO" \
    --source-ref refs/heads/main \
    --signer-workflow "$REPO/.github/workflows/release.yml" >/dev/null
done

ditto -xk "$WORK/Velvet.zip" "$WORK/app"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$WORK/app/Velvet.app/Contents/Info.plist")
[[ "v$VERSION" == "$TAG" ]] || { echo "zip contains v$VERSION, expected $TAG" >&2; exit 1; }
SHA=$(gh release view "$TAG" -R "$REPO" --json targetCommitish --jq .targetCommitish)
echo "Signing Velvet $VERSION built from $SHA"

# installed copies verify with the key the current latest release shipped, so sign for that one
PREV_TAG=$(gh release view -R "$REPO" --json tagName --jq .tagName)
git -C "$ROOT_DIR" fetch -q --tags origin
PUBLIC_KEY=$(git -C "$ROOT_DIR" show "$PREV_TAG:Sources/Velvet/UpdateChecker.swift" 2>/dev/null | sed -n 's/.*updatePublicKey = "\(.*\)".*/\1/p') || true
if [[ -z "$PUBLIC_KEY" ]]; then
  # first updater release: the previous release shipped no updater, so sign for the key this build embeds
  PUBLIC_KEY=$(git -C "$ROOT_DIR" show "$SHA:Sources/Velvet/UpdateChecker.swift" | sed -n 's/.*updatePublicKey = "\(.*\)".*/\1/p')
fi
[[ -n "$PUBLIC_KEY" ]] || { echo "couldn't read the update public key at $PREV_TAG" >&2; exit 1; }
VELVET_UPDATE_PUBLIC_KEY="$PUBLIC_KEY" \
VELVET_UPDATE_PRIVATE_KEY="$(security find-generic-password -s "$KEYCHAIN_SERVICE" -w)" \
  swift "$ROOT_DIR/scripts/sign-update.swift" "$WORK/Velvet.zip" > "$WORK/Velvet.zip.sig"
(cd "$WORK" && shasum -a 256 Velvet.zip Velvet.dmg Velvet.zip.sig > checksums.txt)

gh release upload "$TAG" -R "$REPO" --clobber "$WORK/Velvet.zip.sig" "$WORK/checksums.txt"
gh release edit "$TAG" -R "$REPO" --draft=false --latest
echo "Published $TAG"
