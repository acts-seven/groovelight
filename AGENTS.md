# AGENTS.md — nu-music

## Project

**nu-music** is a SwiftUI/CoreAudio macOS music player for a large local library (about 77k songs). It is a fork of [Groovelight](https://github.com/irwingbraga/groovelight), installed as `/Applications/nu-music.app`.

- Repository: `https://github.com/acts-seven/groovelight`
- Bundle identifier: `dev.actsseven.numusic`
- Current release: **0.9.20 (build 20)**, tag `v0.9.20`; previous shipped release **0.9.19 (build 19)**, commit `fc7f69d`
- Minimum macOS: **15.0**
- Primary language/tooling: **Swift 6**, SwiftUI, CoreAudio, GRDB/SQLite, XcodeGen

## Product scope — read first

nu-music is a **lightweight, listening-first music app**, not a manual-mixing or live-DJ tool.

Keep these core experiences:

- Autonomous **Auto Mix** with gradual tempo/key/genre/energy changes, no recent repeats, and no consecutive same-artist picks.
- Phrase-aligned transitions, kick-anchored beat grids, first-kick cueing, and one master tempo for an Auto Mix set.
- Fast library browsing, search, playlists, favourites, queueing, context menus, volume, playback controls, and reliable background analysis.
- A unified, intelligent dashboard with clear status and progressive disclosure of advanced controls.
- Volume that always works on the selected output, and a one-shot **Next** transition (8, 12, 16 or 24 bars) even when Auto Mix is off.

Do **not** add manual-DJ surfaces such as a draggable crossfader, deck pitch controls, jog wheels, cue/loop controls, or per-deck mixer controls. The internal two-deck engine stays because autonomous crossfades need it.

**Current decision:** the user rejected the proposed dashboard rebuild/cleanup and said **“leave it as is.”** That cleanup remains out of scope. The separate 0.9.20 release for volume, output selection and Next transitions is explicitly approved.

## Working style

- Act autonomously on clear requests; ask only when a missing decision materially blocks progress.
- Inspect the existing code and conventions before changing anything.
- Keep changes scoped and reversible. Do not rewrite git history or create a second checkout.
- Prefer plain-English UI labels, sensible defaults, live feedback, and progressive disclosure over exposing engineering controls.
- Verify with real build/test output before claiming completion.
- Never commit secrets, private keys, build output, installers, or generated Xcode projects.
- Use `git add` with explicit paths and inspect the staged file list before committing. Build folders have contained embedded git repositories before and can otherwise be swept into a commit.

## Repository layout

- `App/Sources/` — SwiftUI app, app model, views, settings, themes, updates.
- `App/Tests/` — app support-code tests.
- `GroovelightKit/Sources/PlayerCore/` — playback engine, decks, automatic crossfades, volume, output.
- `GroovelightKit/Sources/BeatKit/` — tempo, key, phrase, beat-grid, and mix planning.
- `GroovelightKit/Sources/LibraryKit/` — database, scanner, metadata, analysis persistence, queries.
- `GroovelightKit/Sources/ControlKit/` — control protocol/server used by the CLI and integrations.
- `CLI/Sources/` — `groovelight` command-line tool.
- `project.yml` — XcodeGen source of truth for targets, versions, entitlements, and signing.
- `scripts/` — signing checks, packaging, and release scripts.
- `docs/releases/` — release notes.

The Xcode project is generated and gitignored. After adding or removing source files, regenerate it.

## Build and test

Use Xcode-beta; the default Command Line Tools fail on SwiftUI macro targets.

```bash
cd /Users/tb/Developer/nu-music
/opt/homebrew/bin/xcodegen generate

DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer \
xcodebuild -project nu-music.xcodeproj -scheme nu-music \
  -configuration Release -derivedDataPath build-release \
  ENABLE_HARDENED_RUNTIME=NO CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- build
```

Full kit test suite:

```bash
cd /Users/tb/Developer/nu-music/GroovelightKit
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer swift test
```

Release signing/sandbox check:

```bash
cd /Users/tb/Developer/nu-music
zsh scripts/check-signing.sh \
  build-release/Build/Products/Release/nu-music.app --sandboxed
```

The 0.9.19 baseline passed **414 tests in 82 suites** and a sandboxed Release build.

## Signing and installation safeguards

- Release builds are **ad-hoc signed and sandboxed** today. A paid Developer ID certificate/notarization setup does not exist yet.
- Ad-hoc signing must use `ENABLE_HARDENED_RUNTIME=NO`. Hardened runtime plus ad-hoc signing makes macOS reject vendored frameworks and kill the app at launch.
- **Never use `codesign --deep`.** It strips sandbox entitlements and can make the app open a second, empty library.
- Debug is intentionally unsandboxed; Release must use `App/nu-music-release.entitlements`.
- Do not add a target-level `entitlements:` block to `project.yml`; it overrides the per-configuration entitlement files.
- Library database: `/Users/tb/Library/Containers/dev.actsseven.numusic/Data/Library/Application Support/Groovelight/Library.sqlite`
- App log: `~/Library/Logs/Groovelight/launch.log`
- LaunchAgent: `~/Library/LaunchAgents/dev.actsseven.numusic.agent.plist`

## Release process

Only release when the user asks. A release is the last step after tests, build, sandbox/signature checks, and local verification.

1. Bump both `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `project.yml`. Sparkle compares build numbers, so every release needs a higher build.
2. Regenerate, run the full test suite, build Release, and run `scripts/check-signing.sh ... --sandboxed`.
3. Install locally and verify the app launches with the existing library.
4. Build both `nu-music-<version>.pkg` and `nu-music-<version>.dmg`.
5. Generate and sign `appcast.xml` with the Sparkle key in the login keychain account `acts-seven-nu-music`. Never commit or print the private key.
6. Push the commit and tag before creating the release. `gh release create` can create a tag through the API without triggering the tag-push workflow; if that happens, move the remote tag to the final pushed commit.
7. Publish the PKG, DMG, and signed `appcast.xml` together.

Do not commit `build*/`, `dist/`, `*.dmg`, `*.pkg`, or `*.xcodeproj/`.

## Known issues

- Ad-hoc signatures can trigger the wireless-sync keychain prompt after updates. A stable Developer ID signature is the durable fix.
- The TASCAM Model 12 can wedge CoreAudio; `sudo killall coreaudiod` has recovered it before. Do not run this casually while the user is listening.
- Developer ID signing/notarization remains blocked on a paid Apple Developer membership.

## Optional durable memory on this machine

Detailed history and prior decisions live outside the repo at:

`/Users/tb/.local/share/opencode/files/memory/projects/nu-music/state.md`

Read it when resuming work, but keep this file self-contained enough for another agent or machine to build and test the project.
