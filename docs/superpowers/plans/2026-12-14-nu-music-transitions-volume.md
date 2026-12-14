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
- Normal macOS output is user-selectable; this Mac's initial preference is Model 12, with system-default fallback when absent. BlackHole remains selectable and is not filtered.
- Release is **0.9.20 build 20**, ad-hoc signed, sandboxed, hardened runtime **NO**.
- Never use `codesign --deep`. Never commit build output, generated Xcode projects, DMGs, PKGs or secrets.
- Stage explicit paths and inspect the staged list before every commit.

## Review Focus

- Output devices with and without a software volume control, including mute/unmute and toggling bit-perfect while playing.
- Next with Auto Mix off, with no next song, near the end of a song, on short songs, and without a usable beat grid.
- Repeated Next presses and Next during an existing transition.
- Consecutive tracks from the same album (the old same-album gapless rule must not block an explicit Next transition).
- Scheduled handoff when the incoming deck fails to render; bit-perfect enabled during tempo recovery; measured phrase preservation; and analysis updates racing ReadAhead enqueueing.

---

### Task 0: Verify and commit the Codex baseline

**Files:** All currently modified/new Codex files except `build-codex-review/` and other build output.

- [x] Remove `build-codex-review/` after its successful Debug build has been recorded.
- [x] Confirm `git diff --check` is clean.
- [x] Fix the stale `AppleMusicDatabaseTests.lovedPathsFollowSetLoved` reference to the removed `lovedTrackPaths()` API by using the current local `lovedTracks`/path API.
- [x] Harden `bitPerfectFollowsTheFileRate`: prefer 44100 Hz, wait conditionally for both item starts and asynchronous device restoration, and assert output status only after playback starts.
- [x] Run the bit-perfect hardware test against a clean BlackHole output, restoring the previous default output afterwards.
- [x] Run the full kit suite without concurrent builds, then a macOS Debug build on the Codex tree.
- [x] Stage explicit source/test/doc/script paths (including `AGENTS.md`); verify no `build*`, `dist/`, `.xcodeproj`, DMG or PKG is staged.
- [x] Commit the Codex change set as the baseline with a descriptive message.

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
- `applyBitPerfect(wasOn:)` captures the original `OutputDevice` identity and its pre-bit-perfect volume, syncs the slider only when that device has a volume control, restores through that exact device on exit/quit, and calls `applyVolumes()` so only one stage attenuates.

- [x] Write a failing hardware-aware test with an explicit `.enabled(if:)` skip: with bit-perfect on and no device volume control, setting `player.volume = 0.35` must make the active deck's `mainMixerNode.outputVolume` 0.35. Add an opt-in BlackHole test proving the original device volume is restored on exit while the deck receives the chosen app volume, including a case where the player's output changes between entry and exit.
- [x] Run the test before implementation and record the expected failure on the Model 12.
- [x] Implement the volume routing and bit-perfect configuration described above.
- [x] Update the bit-perfect test's slider expectation: device volume when present, otherwise the app's chosen volume.
- [x] Replace “the song reaches the device untouched” copy with accurate native-sample-rate wording; document the digital fallback in Playback Settings.
- [x] Run focused volume/bit-perfect tests, then the full kit suite.
- [x] Commit explicit paths.

### Task 1B: Selectable default output device (Model 12 on this Mac)

**Files:**
- Modify: `GroovelightKit/Sources/PlayerCore/OutputDevice.swift`
- Modify: `GroovelightKit/Sources/PlayerCore/PlaybackController.swift`
- Modify: `App/Sources/Model/PlaybackOptions.swift`
- Modify: `App/Sources/Model/AppModel.swift`
- Modify: `App/Sources/Views/PlaybackSettings.swift`
- Modify: `App/Sources/Views/Dashboard/DashboardToolCards.swift`
- Modify: `GroovelightKit/Tests/GroovelightKitTests/PlaybackTests.swift`
- Modify/add app preference tests if useful

**Interfaces:**
- `OutputDevice.outputs: [OutputDevice]` enumerates macOS output devices; `OutputDevice.resolve(named: String?) -> OutputDevice?` returns the exact named device or the system default when absent/nil.
- `OutputDevice.identity` is the stable CoreAudio UID (numeric id fallback). `PlaybackPrefs.outputDevice = "player.outputDevice"` stores that identity; the registered initial preference is the legacy name `"Model 12"`, migrated to the device identity on first launch. An explicit empty string means System Default. If Model 12 is absent on another Mac, normal playback uses System Default until the user chooses.
- `PlaybackController.selectOutputDevice(_ device: OutputDevice?)` routes both decks; nil selects the system default. Selection is rejected while bit-perfect is active; Settings/Dashboard disable the control and explain that bit-perfect must be turned off first. The library has no mandatory device policy.
- `AppModel` owns the available-device list and persisted selection, applies it at launch and on change, and exposes it to Settings/Dashboard. Output selection is applied before bit-perfect so device volume/rate capture belongs to the chosen device.
- Settings has a Picker with “System Default” plus every available output device and a Refresh Outputs affordance; the Dashboard Output card has a compact selection Menu with an accessibility value. Labels disambiguate duplicate names and give unnamed devices a non-empty identity. BlackHole remains a normal selectable device and is not filtered.
- Do not change macOS system output settings or uninstall BlackHole.

- [x] Write failing tests: output enumeration; preferred Model 12 resolution when present; system-default fallback when absent; stable UID/id identity; legacy-name migration; duplicate/unnamed labels; selecting another device routes both decks; nil selects system default; bit-perfect rejects selection; selection persists.
- [x] Run the new tests before implementation and record the expected failures.
- [x] Implement enumeration/resolution, the persisted preference, launch/change routing, Settings Picker and Dashboard Menu.
- [x] Run focused tests, the full kit suite, the app test target and a macOS Debug build.
- [x] Commit explicit paths.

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
- `PlaybackController.oneShotNextEnabled` is enabled only by the macOS app's `PlaybackPrefs.apply`; iOS/shared-controller callers keep the existing hard-skip Next behavior.
- `PlaybackController.onWillStartMix: (() -> Void)?` is called only by the one-shot path; `AppModel` uses it to call `setBitPerfect(false)` when needed.
- `next()` keeps the Auto Mix branch and legacy `mixNextNow()` behavior; with Auto Mix off and `oneShotNextEnabled`, it calls a new private requested-mix helper.
- `plannedNextTransition(to:at:)` is internal for tests and returns the exact selected-bar plan, clipped to available outgoing/incoming music.
- `mixPhraseBars` stays at its existing Auto Mix default of 16; the new setting controls explicit Next-style transitions only.
- Private `suppressGaplessEnqueue` and `returnsToSongTempo` flags own the one-shot lifecycle; `isAutomixing` and `beatmatchEnabled` remain false after Next.

- [x] Write tests for normalization; one-shot Next with Auto Mix off; exact 8/12/16/24-bar overlaps at 120 BPM (locked grids for 24); phrase preference with one-bar wait cap and bar fallback; missing/unstable/incompatible grids; same-album explicit Next versus natural gapless; bit-perfect callback; gapless suppression/resume including the ReadAhead callback; repeated Next; no-next; Repeat One escape; near-end/short clipping; tempo recovery while Auto Mix stays off; pending-one-shot replan; and `oneShotNextEnabled == false` preserving hard skip.
- [x] Run the focused tests (the base commit cannot compile tests that use the new APIs, so a separate RED run was not captured).
- [x] Add the preference, normalization, load/apply and a segmented “Next transition length” picker for 8/12/16/24 bars with approximate seconds at 120 BPM. The footer explains that it controls one-shot Next with Auto Mix off; Auto Mix keeps its own timing, and mixing disables bit-perfect.
- [x] Add `requested` parameters to `matchRate`, `canMix`, `verifiedEntry` and `timedTransition` rather than toggling `isAutomixing`/`beatmatchEnabled`. Requested matching requires both bar grids and disables octave adjustment; requested same-album mixing is allowed without changing natural crossfade behavior.
- [x] Implement `plannedNextTransition(to:at:)`: prefer a phrase boundary only when it is within one bar, otherwise take the next bar; use verified entry/departure evidence; overlap exactly `nextTransitionBars * secondsPerBar` clipped to the remaining/incoming limits; fall back to a plain no-stretch/no-echo blend timed from the grid, then BPM × beatsPerBar, then ~2 seconds per bar.
- [x] The output picker's bit-perfect guard must not block Next: `onWillStartMix` turns bit-perfect off before the requested mix. If that schedules a device-rate restore, defer the mix until it settles; never start two decks against a moving device clock.
- [x] Clear the active deck's queued decoder and suppress every gapless-enqueue path while a requested mix is pending/running, including ReadAhead callbacks; resume exactly once on normal completion, and clear safely on cancellation/stop/replacement/device change.
- [x] Pass the one-shot context into `commitMix`, use a stored `returnsToSongTempo` flag in `completeFade`, and allow `returnToSongTempo` to run while Auto Mix is off. Replan a pending one-shot through the requested helper in `updateAnalysis`.
- [x] Run focused playback tests, then the full kit suite without concurrent builds.
- [x] Commit explicit paths.

### Task 2B: Fix Codex audio-safety regressions

**Files:**
- Modify: `GroovelightKit/Vendor/SFBAudioEngine/Sources/CSFBAudioEngine/Player/AudioPlayer.h`
- Modify: `GroovelightKit/Vendor/SFBAudioEngine/Sources/CSFBAudioEngine/Player/AudioPlayer.mm`
- Modify: `GroovelightKit/Vendor/SFBAudioEngine/Sources/CSFBAudioEngine/include/SFBAudioEngine/SFBAudioPlayer.h`
- Modify: `GroovelightKit/Vendor/SFBAudioEngine/Sources/CSFBAudioEngine/Player/SFBAudioPlayer.mm`
- Modify: `GroovelightKit/Sources/PlayerCore/PlayQueue.swift`
- Modify: `GroovelightKit/Sources/PlayerCore/PlaybackController.swift`
- Modify: `App/Sources/Model/LegacyMixGrids.swift`
- Modify/add focused tests in `GroovelightKit/Tests/GroovelightKitTests/` and app support tests as appropriate

**Interfaces:**
- SFBAudioEngine exposes a lock-free atomic, host-time-independent `renderedFrameCount` that increments only when `framesRead > 0` and resets on play/stop.
- A scheduled or unscheduled handoff commits the queue/fade only after `renderedFrameCount > 0` and the incoming player is still `.playing`; no-frame aborts clear pending state, stop incoming, set `lastError`/`failedHandoff`, and leave the outgoing song/queue untouched.
- `armedMix != nil` counts as pending in `canMixNow`, `next()` and `mixNextNow()`; incoming-deck error/end events abort a pending handoff.
- Bit-perfect transitions call `cancelTempoReturn()`, force base rate 1, clear both match rates, and prevent any later tempo-return task from running while bit-perfect. Sample-rate restoration, like volume restoration, targets the original output device identity rather than whichever device is current later.
- `PlayableItem.hasSameIdentity(as:)` compares id/url/start/end; ReadAhead completion uses it, and `updateAnalysis` retries `enqueueNextForGapless()` once when the same next entry is still unenqueued.
- A small internal merge helper updates tempo/phase/cues/evidence without replacing a measured `barsPerPhrase`; `phraseStartBar` changes only when the phrase length matches.

- [ ] Write failing regressions: `scheduledMixDoesNotCommitAnIncomingDeckThatNeverRenders` (the incoming decoder must reach `play()` and yield no frames; a missing file that fails before `beginCrossfade` is not sufficient); `bitPerfectCancelsTempoReturnAndClearsMatchRates`; `legacyGridValidationPreservesMeasuredPhraseMetadata` (16/32, existing 8, nil); `readAheadCompletionSurvivesMetadataOnlyQueueUpdate` plus a different-id/url negative case; and a cross-device bit-perfect sample-rate restore case.
- [ ] Run the new tests before implementation and record the expected failures.
- [ ] Implement the render counter/readiness gate and pending/error/end handling; keep valid timed fallback fades only after a real frame rendered.
- [ ] Implement bit-perfect tempo cancellation, phrase-metadata merge, and stable ReadAhead identity/retry.
- [ ] Run focused tests, then the full kit suite without concurrent builds; run the macOS Debug build to verify the vendor Objective-C++ changes.
- [ ] Commit explicit paths.

### Task 3: Placeholder and stub audit

**Files:** Changed/new Swift, scripts and docs from the Codex baseline plus Tasks 1–2.

- [ ] Search for TODO/FIXME/XXX/stub/“coming soon”/empty disabled implementations.
- [ ] Remove the remaining unnecessary `await` in `App/Sources/Model/AppModel.swift:237` (`sync.checkEverything(loud:)` is synchronous).
- [ ] Resolve the two deferred Task 1B minors: make the case-sensitive resolution test choose a candidate distinct from the system default, and special-case an empty legacy output name as System Default during migration with a test.
- [ ] Add a `-GLDebugTourAppearance light|dark` argument and a taller `playback` window, plus `dashboard` and `playback-bitperfect` hold modes, so Settings → Playback, the Dashboard Output card and the bit-perfect-disabled state can be captured and inspected.
- [ ] Placeholder audit evidence (2026-12-14): no first-party TODO/FIXME/XXX/stub/coming-soon text; the only empty bodies are legitimate `NSViewRepresentable.updateNSView` no-ops and the iOS `OutputDevice.setVolume` platform no-op; disabled controls are Dock-menu separators and DebugTour test toggles. The only fatalError is the fail-fast unreadable-library guard.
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
- [ ] Update `AGENTS.md` to record 0.9.20 (build 20, tag `v0.9.20`) as the shipped release and supersede the old “leave it as is” decision with the user's Dec 14 approval; do not invent a commit SHA.
- [ ] Commit the final plan-file updates with the release docs and mark the implementation tasks complete.
- [ ] Write release notes covering the Codex feature set, volume fallback, selectable output with a Model 12 default on this Mac, selectable Next transitions and the one-shot behavior, using the final verified kit/app test counts from Task 2B.
- [ ] Document the transition-length setting, bit-perfect/mixing relationship, and selectable output device with Model 12 as this Mac's initial default.
- [ ] Regenerate the Xcode project and verify the version in the built app.
- [ ] Commit explicit paths.

### Task 5: Full pipeline and 0.9.20 deployment

**Files:** Release artifacts under ignored `build-release/` and `dist/` only.

- [ ] Run the full kit suite and the `nu-musicTests` app test target without concurrent builds; record both counts with zero failures.
- [ ] Run the Release build with `ENABLE_HARDENED_RUNTIME=NO CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO`.
- [ ] Run `scripts/check-signing.sh build-release/Build/Products/Release/nu-music.app --sandboxed`, explicit nested `codesign --verify --strict` checks (never `--deep`), and verify no `get-task-allow` entitlement.
- [ ] Fix the DebugTour ThemeStore harness crash if needed, then capture and inspect light/dark snapshots of Settings → Playback and the Dashboard Output card before calling the UI done.
- [ ] Install locally, launch with the existing library, verify the output picker defaults to Model 12 and can select System Default/BlackHole/other outputs, restore Model 12, then verify volume plus a live Next transition.
- [ ] Build PKG and DMG with `ditto --noextattr --noqtn`; generate and sign `appcast.xml` with the existing Sparkle keychain account (never export the key).
- [ ] Disable `release.yml` around the manual tag push with a re-enable trap; push the final commit and tag `v0.9.20`; publish PKG, `nu-music` DMG and signed appcast together.
- [ ] Verify the GitHub release assets and Sparkle feed build number.
- [ ] Update project memory with the release result and any remaining known issues.
