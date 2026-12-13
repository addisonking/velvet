#!/usr/bin/env zsh
set -euo pipefail

# prints the next release tag from conventional commits since the last tag, or nothing if
# there's nothing worth releasing. breaking -> major, feat -> minor, fix/perf -> patch
cd "$(dirname "$0")/.."
LAST=$(git describe --tags --abbrev=0 --match 'v[0-9]*')
SUBJECTS=$(git log --format=%s "$LAST..HEAD")
BODIES=$(git log --format=%b "$LAST..HEAD")
SCOPE='(\([a-z0-9-]+\))?'

if grep -qE "^[a-z]+$SCOPE!:" <<< "$SUBJECTS" || grep -qE '^BREAKING[ -]CHANGE:' <<< "$BODIES"; then
  BUMP=major
elif grep -qE "^feat$SCOPE:" <<< "$SUBJECTS"; then
  BUMP=minor
elif grep -qE "^(fix|perf)$SCOPE:" <<< "$SUBJECTS"; then
  BUMP=patch
else
  exit 0
fi

IFS=. read -r MAJOR MINOR PATCH <<< "${LAST#v}"
case $BUMP in
  major) echo "v$((MAJOR + 1)).0.0" ;;
  minor) echo "v$MAJOR.$((MINOR + 1)).0" ;;
  patch) echo "v$MAJOR.$MINOR.$((PATCH + 1))" ;;
esac
