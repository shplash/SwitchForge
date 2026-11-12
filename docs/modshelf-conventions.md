# ModShelf conventions

This project follows the release and distribution conventions of
[ModShelf](https://github.com/shplash/ModShelf), the existing iOS app it sits
beside. This document records what was actually found, so the conventions here
are copied from evidence rather than memory. It was written from a clone of
ModShelf at the time this repository was created.

## README

ModShelf's README is 93 lines and has a fixed shape:

- A centred app icon at `assets/appicon.png`, 187 px wide, in `<p align="center">`.
- A centred `<h1>` with the app name, then a one-line description.
- A centred badge block with `style=for-the-badge` shields: GitHub stars
  (colour `729864`), a custom "AltSource" link badge, then a `<br>`, then the
  latest-release badge (`label=release&color=0A84FF`) and a "Download IPA" badge
  whose `href` points straight at the current IPA asset URL.
- A second centred `<br>` with an open-issues badge in `6E7681`.
- A centred "if you found this useful, a star is appreciated" line.
- `## Features` as a short bullet list of user-visible capabilities.
- `## Install`: numbered steps, then a bulleted list of sideloading tools
  (SideStore, AltStore, Feather, LiveContainer, TrollStore, "etc").
- `## Requirements`: a bullet list with the minimum iOS version first.
- A section explaining where files go, with a fenced block showing the layout.
- `## Notes & Licensing`: trademark disclaimer, the licence, and every bundled
  dependency named with its author and licence, pointing at
  `THIRD_PARTY_NOTICES.md`.
- A centred ko-fi support badge as the last element.

Badge colours are consistent: green `729864` for community/stars, blue `0A84FF`
for release and download, grey `6E7681` for issues.

## Build workflow

`.github/workflows/build-ipa.yml`, 229 lines:

- Triggers: `workflow_dispatch`, and `push` to `main` with `paths-ignore` for
  `**.md`, `LICENSE`, `assets/**`, `.github/ISSUE_TEMPLATE/**` and
  `.github/dependabot.yml`.
- `permissions: contents: write` (needed to attach the build to a release).
- A `concurrency` group per app with `cancel-in-progress: true`.
- `env` disables Homebrew auto-update, cleanup, hints and analytics.
- Runs on `macos-15` with `timeout-minutes: 35`.
- Steps, in order: checkout with `fetch-depth: 0`; restore a cached
  `xcframework` keyed on the engine sources; build that framework only on a cache
  miss; patch the framework's `MinimumOSVersion` to the app's target and ad-hoc
  sign it; cache and install XcodeGen with Homebrew; **verify the source files
  exist** with `test -f`; `xcodegen generate`; set
  `BUILD_NUMBER=$(git rev-list --count HEAD)`; cache `build/SourcePackages` and
  `build/Build`; `xcodebuild` with `CODE_SIGNING_ALLOWED=NO`,
  `COMPILER_INDEX_STORE_ENABLE=NO` and `CURRENT_PROJECT_VERSION=$BUILD_NUMBER`.
- Packaging: copy the `.app` into `Payload/`, force every embedded framework's
  `MinimumOSVersion`, remove `_CodeSignature`, `codesign --force --deep --sign -`,
  verify, `zip -qry`, then a long series of assertions — the archive tests
  clean, `Info.plist` and the executable are present, a `_CodeSignature/` exists,
  the minimum OS version matches, the IPA is at least 1 MB — and finally prints
  the SHA-256 and `ls -lh`.
- The build is attached to a **draft** release tagged `builds` (title
  "ModShelf builds") that is never published, with the asset renamed
  `ModShelf-<version>-<build>.ipa` and every older asset deleted. So CI builds are
  reachable only to people with write access.

Key numbers: deployment target and framework minimum both **iOS 16.0**, Swift
`5.0`, device family iPhone only (`1`).

## Release workflow

`.github/workflows/release.yml`, 376 lines, two jobs:

**`build`** (macos-15, 45 min):
- `workflow_dispatch` with two required-ish inputs: `version` (without the `v`)
  and `notes` (Markdown, single-line so `\n` is typed as an escape).
- Validates the version against `^[0-9]+\.[0-9]+(\.[0-9]+)?$` and refuses a tag
  that already exists.
- Rewrites `MARKETING_VERSION` in `project.yml` with a small inline Python
  regex, commits as `shplash-bot <actions@github.com>` with the message
  `Release v<version>`, and pushes — but only if the file actually changed.
- Then the same build and packaging steps as `build-ipa.yml`, plus a check that
  the built app's `CFBundleShortVersionString` equals the requested version.
- Publishes with `gh release create "v$VERSION" --target main
  --title "ModShelf v$VERSION" --notes-file release-notes.md
  "ModShelf-v$VERSION.ipa"`.

**`source`** (ubuntu-latest, 10 min, `needs: build`): updates the separate
alt-store repository (`shplash/shplash-repo`) using a `SOURCE_REPO_TOKEN` secret,
rewriting `apps.json` (version, date, download URL, size, description, and a
`versions` array) and then re-points the README's Download badge at the new
asset URL.

## Releases, as published

Six releases exist: `v1.0`, `v1.1`, `v1.1.1`, `v1.1.2`, `v1.1.3`.

- Tags are `v<major>.<minor>[.<patch>]`; titles are `ModShelf v<version>`.
- Exactly one asset per release, named `ModShelf-v<version>.ipa`. No ZIP, no dSYM,
  no checksum file — the SHA-256 is only printed in the workflow log.
- The first release was uploaded by hand (`uploader: shplash`); every release
  after it was created by `github-actions[bot]`.
- No prereleases, no drafts among the published ones.
- Release notes are hand-written, not generated from commits, in a consistent
  style: an `## What's New` heading, one or two sentences, then a `### Changes`
  list of short user-facing bullets.
- IPA size is about 4.9–5.0 MB for all releases.
- No GitHub Actions *artifacts* are kept (`total_count: 0`); the draft `builds`
  release is the artifact store.

## What this project adopts

Adopted directly:

- XcodeGen with a `project.yml`, a generated project that is git-ignored, and
  `CODE_SIGNING_ALLOWED=NO` in the workflow.
- Build number = `git rev-list --count HEAD`; `MARKETING_VERSION` in
  `project.yml` as the single source of truth.
- The unsigned-IPA packaging sequence: `Payload/`, strip `_CodeSignature`,
  `codesign --force --deep --sign -`, `unzip -t`, presence assertions, a minimum
  size check, and a printed SHA-256.
- `release.yml` taking a `version` input, validating it, bumping
  `MARKETING_VERSION`, tagging `v<version>`, and attaching
  `SwitchForge-v<version>.ipa`.
- The draft `builds` release for CI output.
- README structure, badge style and colours, `## Install` wording and the
  sideloading tool list, `## Requirements`, `## Notes & Licensing`, and a
  `THIRD_PARTY_NOTICES.md`.
- Issue templates in the `.github/ISSUE_TEMPLATE` YAML form.

Deliberately different:

- **Bundle ID and prefix.** `com.shplash.switchforge`, not anything ModShelf's.
- **Licence.** MIT, the same as upstream nxnative, so code can move between the two
  projects in either direction. ModShelf's own GPL-3.0 is its business: this project
  shares its conventions, not its licence. The cost of MIT is that GPL code — the
  Linux runtime backends that were researched — cannot be linked in.
- **Deployment target.** iOS 16.0, matching ModShelf, but `TARGETED_DEVICE_FAMILY`
  is `1,2` because a build tool benefits from an iPad's screen.
- **No alt-store job.** There is no alt-store repository for this project yet, so
  `release.yml` stops after publishing the release.
- **No per-game CI.** ModShelf's CI produces the app; so does this one. It never
  converts a game — that would need a game dump and keys, which must never be in
  a repository.
