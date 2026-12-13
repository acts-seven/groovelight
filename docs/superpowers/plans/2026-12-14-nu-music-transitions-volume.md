# nu-music Volume and Next Transition Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make volume work on every output device and make Next perform a smooth, selectable 8/12/16/24-bar transition without enabling Auto Mix, then verify and release nu-music 0.9.20.

**Architecture:** Keep the existing two-deck Auto Mix engine. Add a one-shot requested-mix path for Next that borrows Auto Mix's verified-grid planning but leaves `isAutomixing` false afterwards. Route volume to the output device when it has a real volume control and to the deck mixer otherwise.

**Tech Stack:** Swift 6, SwiftUI, Observation, CoreAudio, SFBAudioEngine, Swift Testing, XcodeGen.

**Spec:** Approved conversation plan (Dec 14, 2026) plus `AGENTS.md`; this file records the implementation decisions.

## Global Constraints

- Work in `/Users/tb/Developer/nu-music`; do not create a second checkout or worktree.
- Listening-first app: no manual-DJ surfaces. The internal two-deck engine stays.
- Transition lengths are exactly **8, 12, 16, 24 bars**, default **8**.
- Next is a one-shot transition; it must not turn Auto Mix on.
- Mixing turns bit-perfect off (same rule as Auto Mix) and leaves it off afterwards.
- Volume must always change the audible level: device volume when available, app mixer when the device has none (TASCAM Model 12).
- Release is **0.9.20 build 20**, ad-hoc signed, sandboxed, hardened runtime **NO**.
- Never use `codesign --deep`. Never commit build output, generated Xcode projects, DMGs, PKGs or secrets.
- Stage explicit paths and inspect the staged list before every commit.

## Review Focus

- Output devices with and without a software volume control, including mute/unmute and toggling bit-perfect while playing.
- Next with Auto Mix off, with no next song, near the end of a song, on short songs, and without a usable beat grid.
- Repeated Next presses and Next during an existing transition.
- Consecutive tracks from the same album (the old same-album gapless rule must not block an explicit Next transition).
- Hardware-dependent bit-perfect tests on the TASCAM Model 12 versus a clean BlackHole output.

---

### Task 0: Verify and commit the Codex baseline

**Files:** All currently modified/new Codex files except `build-codex-review/` and other build output.

- [ ] Remove `build-codex-review/` after its successful Debug build has been recorded.
- [ ] Confirm `git diff --check` is clean.
- [ ] Fix the stale `AppleMusicDatabaseTests.lovedPathsFollowSetLoved` reference to the removed `lovedTrackPaths()` API by using the current local `lovedTracks`/path API.
- [ ] Harden `bitPerfectFollowsTheFileRate`: prefer 44100 Hz, wait conditionally for both item starts and asynchronous device restoration, and assert output status only after playback starts.
- [ ] Run the bit-perfect hardware test against a clean BlackHole output, restoring the previous default output afterwards.
- [ ] Run the full kit suite without concurrent builds, then a macOS Debug build on the Codex tree.
- [ ] Stage explicit source/test/doc/script paths (including `AGENTS.md`); verify no `build*`, `dist/`, `.xcodeproj`, DMG or PKG is staged.
- [ ] Commit the Codex change set as the baseline with a descriptive message.

### Task 1: Volume fallback when the output has no volume control

**Files:**
- Modify: `GroovelightKit/Sources/PlayerCore/PlaybackController.swift`
- Modify: `GroovelightKit/Sources/BeatKit/MixPlanner.swift` (comment only: allowed preferred lengths)
- Modify: `GroovelightKit/Tests/GroovelightKitTests/PlaybackTests.swift`
- Modify: `App/Sources/Views/PlaybackSettings.swift`
- Modify: `App/Sources/Views/Dashboard/DashboardToolCards.swift`

**Interfaces:**
- `PlaybackController.volume: Float` remains the single persisted master level.
- `usesDeviceVolume` is true only when bit-perfect is on and `OutputDevice.volume != nil`.
- `volume.didSet` and `applyVolumes()` route to `OutputDevice.setVolume` only when `usesDeviceVolume` is true; otherwise they set both deck mixer volumes from `volume` and the crossfade curve.
- `applyBitPerfect(wasOn:)` syncs the slider from the device only when the device has a volume control, then calls `applyVolumes()`.

- [ ] Write a failing hardware-aware test: with bit-perfect on and a default output whose `OutputDevice.volume == nil`, setting `player.volume = 0.35` must make the active deck's `mainMixerNode.outputVolume` 0.35.
- [ ] Run the test before implementation and record the expected failure on the Model 12.
- [ ] Implement the volume routing and bit-perfect configuration described above.
- [ ] Update the bit-perfect test's slider expectation: device volume when present, otherwise the app's chosen volume.
- [ ] Replace “the song reaches the device untouched” copy with accurate native-sample-rate wording; document the digital fallback in Playback Settings.
- [ ] Run focused volume/bit-perfect tests, then the full kit suite.
- [ ] Commit explicit paths.

### Task 2: Selectable Next transition length and one-shot mixing

**Files:**
- Modify: `App/Sources/Model/PlaybackOptions.swift`
- Modify: `App/Sources/Model/AppModel.swift`
- Modify: `App/Sources/Views/PlaybackSettings.swift`
- Modify: `GroovelightKit/Sources/PlayerCore/PlaybackController.swift`
- Modify: `GroovelightKit/Tests/GroovelightKitTests/PlaybackTests.swift`

**Interfaces:**
- `PlaybackPrefs.transitionBars = "player.transitionBars"`, default `8`, allowed `[8, 12, 16, 24]`.
- `PlaybackController.supportedTransitionBars: [Int]` is the single source of truth `[8, 12, 16, 24]`; `nextTransitionBars: Int = 8` normalizes to that set.
- `PlaybackController.mixPhraseBars` follows the same preference as the natural Auto Mix target; `MixPlanner.phraseBars(for:preferred:)` keeps phrase alignment.
- `PlaybackController.onWillStartMix: (() -> Void)?` is called before a requested mix; `AppModel` uses it to call `setBitPerfect(false)` when needed.
- `next()` requests a one-shot mix whenever a next song exists; `mixNextNow()` keeps its existing public legacy behavior for tests/manual callers.

- [ ] Write failing tests: Next with Auto Mix off starts a mix; each of 8/12/16/24 bars produces the expected overlap on a 120 BPM grid; a same-album Next still mixes; no-next keeps the existing stop behavior.
- [ ] Run the new tests before implementation and record the expected failures.
- [ ] Add the preference, normalization, load/apply and a segmented Settings picker for 8/12/16/24 bars with approximate seconds at 120 BPM.
- [ ] Add the one-shot requested-mix path, selected-length planning, same-album exception, bit-perfect callback and post-mix tempo return.
- [ ] Suppress and clear gapless pre-enqueueing while the one-shot is pending/running (`shouldCrossfade` includes the one-shot state), then resume `enqueueNextForGapless()` after it completes so two decks never play the same next song.
- [ ] Update existing Next tests that assumed a fixed four-bar overlap.
- [ ] Run focused playback tests, then the full kit suite.
- [ ] Commit explicit paths.

### Task 3: Placeholder and stub audit

**Files:** Changed/new Swift, scripts and docs from the Codex baseline plus Tasks 1–2.

- [ ] Search for TODO/FIXME/XXX/stub/“coming soon”/empty disabled implementations.
- [ ] Remove the remaining unnecessary `await` in `App/Sources/Model/AppModel.swift:237` (`sync.checkEverything(loud:)` is synchronous).
- [ ] Distinguish legitimate SQL placeholders, artwork placeholders and empty states from unfinished product code.
- [ ] Replace any real placeholder with working code; if none exist, record the audit evidence.
- [ ] Run `git diff --check` and the relevant build/tests.
- [ ] Commit any fixes with explicit paths.

### Task 4: Tree cleanup and release metadata

**Files:**
- Modify: `.gitignore`
- Modify: `AGENTS.md`
- Modify: `project.yml`
- Create: `docs/releases/v0.9.20.md`
- Modify: `docs/BEATMATCH.md`
- Modify: `README-nu-music.md` if its behavior claims changed

- [ ] Add `build-*/` to `.gitignore` and remove any remaining local review build directory.
- [ ] Bump `MARKETING_VERSION` to `0.9.20` and `CURRENT_PROJECT_VERSION` to `20`.
- [ ] Update `AGENTS.md` to record 0.9.20 as the shipped release and supersede the old “leave it as is” decision with the user's Dec 14 approval.
- [ ] Write release notes covering the Codex feature set, volume fallback, selectable Next transitions and the one-shot behavior.
- [ ] Document the transition-length setting and bit-perfect/mixing relationship.
- [ ] Regenerate the Xcode project and verify the version in the built app.
- [ ] Commit explicit paths.

### Task 5: Full pipeline and 0.9.20 deployment

**Files:** Release artifacts under ignored `build-release/` and `dist/` only.

- [ ] Run the full kit suite and record the test/suite counts with zero failures.
- [ ] Run the Release build with `ENABLE_HARDENED_RUNTIME=NO CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO`.
- [ ] Run `scripts/check-signing.sh build-release/Build/Products/Release/nu-music.app --sandboxed`, explicit nested `codesign --verify --strict` checks (never `--deep`), and verify no `get-task-allow` entitlement.
- [ ] Install locally, launch with the existing library, and verify volume on the Model 12 plus a live Next transition.
- [ ] Build PKG and DMG with `ditto --noextattr --noqtn`; generate and sign `appcast.xml` with the existing Sparkle keychain account (never export the key).
- [ ] Disable `release.yml` around the manual tag push with a re-enable trap; push the final commit and tag `v0.9.20`; publish PKG, `nu-music` DMG and signed appcast together.
- [ ] Verify the GitHub release assets and Sparkle feed build number.
- [ ] Update project memory with the release result and any remaining known issues.
