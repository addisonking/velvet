# Velvet

Native macOS 26+ now-playing app (SwiftPM, no Xcode project). `./scripts/build.sh` hand-assembles `build/Velvet.app` from the SwiftPM release binary, the bridge dylib, and `Resources/Info.plist`.

## Working on it

- Run `./scripts/test.sh` before you open or update a PR. It runs the tests and builds the app, the same way CI does.
- Don't bump `CFBundleShortVersionString` or `CFBundleVersion` in `Resources/Info.plist`. The release workflow stamps the real version from the tag (`build.sh` reads them from `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`).

## PRs

- PRs get squash merged, so the PR title becomes the commit on main, and the next version is picked from those titles. Use Conventional Commits:
  - `feat: ...` gives a minor bump, `fix: ...` or `perf: ...` a patch bump, and `feat!: ...` (or a `BREAKING CHANGE:` footer) a major bump.
  - `docs`, `chore`, `ci`, `refactor`, `test`, `build` and `style` don't trigger a release.
- Wait for the `CI` and `PR title` checks (and `Windows`, on PRs that touch `windows/`) before merging: `gh pr checks <n> --watch`, then `gh pr merge <n> --squash --delete-branch`.

## Releasing

"Merge and release" means: merge the PR, then run `./scripts/release.sh`.

- Each push to main runs `release.yml`. It tests the commit, works out the next version, and builds a single unsigned draft release, replacing any older draft.
- `release.sh` waits for that run on the latest main, then signs the draft with the update key from the keychain (`com.velvet.app.update-signing-key`) and publishes it as latest. If nothing releasable has landed, it does nothing.
- It's safe to run from several threads at once. There's only ever one draft, and a lock in `/tmp` keeps the signing steps from overlapping. When two PRs land close together they ship as one release, which is fine.
- Every release ships both platforms from one tag: `Velvet.zip`/`.dmg` for macOS and `Velvet-Setup-{x64,arm64}.exe` for Windows, all signed with the same update key. Windows assets must never end in `.zip`, because the macOS updater installs the first `.zip` it finds.
- Never put the signing key in CI and never publish a release by hand. `sign-release.sh` checks build attestations, the version, and the embedded public key.
- The first release that ships the updater can't install itself onto older copies (they have no updater), so that one gets installed by hand. Every release after it auto-updates.
