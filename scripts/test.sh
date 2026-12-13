#!/usr/bin/env zsh
set -euo pipefail

# runs the test suite and builds the app. same script ci runs
cd "$(dirname "$0")/.."

swift test
./scripts/build.sh
