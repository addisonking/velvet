#!/usr/bin/env zsh
set -euo pipefail

# waits for the release workflow on origin/main, then signs and publishes the draft it built.
# fine to run from several threads at once: there's only ever one draft and the lock keeps signing serial
REPO="addisonking/velvet"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LOCK="/tmp/velvet-release.lock"

until mkdir "$LOCK" 2>/dev/null; do
  echo "another release is in progress (rm -r $LOCK if it's stale), waiting..."
  sleep 10
done
trap 'rmdir "$LOCK"' EXIT

while true; do
  git -C "$ROOT_DIR" fetch -q origin main
  SHA=$(git -C "$ROOT_DIR" rev-parse origin/main)

  RUN=""
  for _ in {1..30}; do
    RUN=$(gh run list -R "$REPO" --workflow release.yml --commit "$SHA" --json databaseId --jq '.[0].databaseId // empty')
    [[ -n "$RUN" ]] && break
    sleep 5
  done
  [[ -n "$RUN" ]] || { echo "no release run showed up for ${SHA:0:7}" >&2; exit 1; }

  echo "waiting on release run for ${SHA:0:7}: https://github.com/$REPO/actions/runs/$RUN"
  gh run watch "$RUN" -R "$REPO" --interval 10 >/dev/null || true
  CONCLUSION=$(gh run view "$RUN" -R "$REPO" --json conclusion --jq .conclusion)
  [[ "$CONCLUSION" == "success" ]] && break
  if [[ "$CONCLUSION" == "cancelled" ]]; then
    echo "run was cancelled (newer push to main?), retrying on the latest main"
    continue
  fi
  echo "release run $CONCLUSION, see https://github.com/$REPO/actions/runs/$RUN" >&2
  exit 1
done

DRAFT=$(gh release list -R "$REPO" --json tagName,isDraft --jq '[.[] | select(.isDraft)][0].tagName // empty')
if [[ -z "$DRAFT" ]]; then
  echo "nothing to release, no feat/fix/perf since $(gh release view -R "$REPO" --json tagName --jq .tagName)"
  exit 0
fi

"$ROOT_DIR/scripts/sign-release.sh" "$DRAFT"
