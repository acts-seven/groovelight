# Performance and UI Upgrade Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A themed interface with large, beat-marked dual waveforms and a crossfader, an Automix that starts on demand, and a Next button that mixes smoothly into the next song - all measurably faster than today.

**Architecture:** Four layers, built bottom-up. (1) A pure waveform-envelope type in PlayerCore turns each deck's level history into a drawable peak envelope, so the view only draws. (2) A theme value type replaces the two-color AppTheme enum and is injected through the SwiftUI environment, with tokens for waveform colors. (3) The player bar grows a Mix Bar: two large waveform lanes, beat ticks, and a crossfader that is either manual (it sets deck volumes) or driven by a running mix. (4) Automix becomes a playback mode: `startAutomix()` and a Next that, while automixing, delegates to the existing beatmatched `mixNextNow` path instead of hard-cutting.

**Tech Stack:** Swift 6, SwiftUI (macOS 15 target), AVFAudio/SFBAudioEngine via PlayerCore, GRDB library, Swift Testing in GroovelightKit.

**Spec:** This plan (the user's brief: "major performance and UI upgrade including themes and GUI updates to accommodate for bigger waveforms with a crossfader and a start automix that smoothly mixes into the next song on push of the next button").

## Global Constraints

- macOS deployment target 15.0; Swift 6 language mode; no new SPM dependencies.
- Every audio change stays behind the existing layers: no DSP on the render thread beyond what already runs there.
- The library analysis job's battery pacing (PowerMonitor in TempoStore) must keep working; do not raise its priority.
- Vendored code (GroovelightKit/Vendor/SFBAudioEngine) changes only as documented local patches.
- Tests: `export DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer && cd GroovelightKit && swift test`.
- Install: Release build with `ENABLE_HARDENED_RUNTIME=NO CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-`, then `ditto` to /Applications/nu-music.app (never `codesign --deep`).
- The app currently runs under LaunchAgent `dev.actsseven.numusic.agent` (auto-restart); quit it with `launchctl kickstart -k` or `osascript -e 'tell application "nu-music" to quit'` before reinstalling.

## Review Focus

- Moving the crossfader while a mix is already running (two writers of deck volume: the fade task and the slider).
- Next at the end of the queue, or while the next song has no beat grid.
- A theme with light waveform colors over a dark bar (contrast), and theme switching while a waveform animates.
- Large-library scrolling while the waveform redraws (the Table and the 60 fps Canvas share the main thread).
- A song with no BPM/phase: beat ticks and the mix must degrade to the plain fade, never crash or show phantom beats.

---

### Task 1: Performance baseline

**Files:**
- Create: `App/Sources/Support/PerformanceSignposts.swift`
- Modify: `App/Sources/Views/BrowseViews.swift` (SongsView), `App/Sources/Views/DeckWaveforms.swift`

**Interfaces:**
- Produces: `enum Signpost { static func interval<T>(_ name: StaticString, _ body: () throws -> T) rethrows -> T }`, an `OSSignposter` wrapper on subsystem `dev.actsseven.numusic`, category `performance`.

- [ ] **Step 1: Add the signpost helper** around `OSSignposter` (`import os`), one interval helper that begins/ends a signpost and returns the body's value.
- [ ] **Step 2: Wrap the two known hot paths** - the Songs table's `show(_:)` and `laneView`'s Canvas draw - in `Signpost.interval`.
- [ ] **Step 3: Record a baseline** with `xcrun xctrace record --template 'Time Profiler' --attach <pid> --time-limit 20s` while scrolling Songs, and while a song plays with the bar visible. Save both traces' top-10 leaf functions into `docs/PERFORMANCE.md` (create it), with the date and build.
- [ ] **Step 4: Commit** the helper, the docs baseline and the wrappers.

### Task 2: Waveform envelope (pure, testable)

**Files:**
- Create: `GroovelightKit/Sources/PlayerCore/WaveformEnvelope.swift`
- Test: `GroovelightKit/Tests/GroovelightKitTests/WaveformEnvelopeTests.swift`

**Interfaces:**
- Consumes: `LevelTap.Sample` (`level: Float`, `seconds: Float`) exposed by `PlaybackController.waveformHistory(deck:)`.
- Produces: `public struct WaveformEnvelope { public init(samples: [(level: Float, seconds: Float)], columns: Int); public var peaks: [Float]; public var totalSeconds: Double }` - one peak per column (max of the samples that fall in it, oldest left), and the span in seconds.

- [ ] **Step 1: Write the failing tests**

```swift
@Test func envelopeKeepsThePeakOfEachColumn() {
    let samples = (0..<100).map { (level: Float($0), seconds: Float(0.01)) }
    let envelope = WaveformEnvelope(samples: samples, columns: 50)
    #expect(envelope.peaks.count == 50)
    #expect(envelope.peaks.last == 99)          // newest sample is the rightmost column
    #expect(abs(envelope.totalSeconds - 1.0) < 1e-5)
}
@Test func envelopeHandlesShortAndEmptyHistory() {
    #expect(WaveformEnvelope(samples: [], columns: 10).peaks == [Float](repeating: 0, count: 10))
    let short = WaveformEnvelope(samples: [(0.5, 0.01)], columns: 10)
    #expect(short.peaks[9] == 0.5)
}
```

- [ ] **Step 2: Run the tests to verify they fail** (`swift test --filter WaveformEnvelopeTests`).
- [ ] **Step 3: Implement** `WaveformEnvelope` by walking the samples once, mapping each to a column by cumulative time, keeping the max. No allocation beyond the output array.
- [ ] **Step 4: Run the tests to verify they pass.**
- [ ] **Step 5: Commit.**

### Task 3: Theme tokens

**Files:**
- Create: `App/Sources/Support/Theme.swift` (tokens + built-in catalog + persistence)
- Modify: `App/Sources/Support/AppTheme.swift`, `App/Sources/Views/ContentView.swift:425` (brand color), `App/Sources/Views/PlaybackSettings.swift` (picker)
- Test: the App target has no test target, so Theme is verified by building and switching it in the running app (Step 5); keep its pure logic (the stored-id migration) in small, side-effect-free functions so it can move to GroovelightKit later.

**Interfaces:**
- Produces: `struct Theme: Codable, Equatable, Sendable, Identifiable { var id: String; var name: String; var brand: Color; var waveformIncoming: Color; var waveformOutgoing: Color; var barTint: Color }`; `Theme.builtIns: [Theme]` (the existing AppTheme cases become entries, same names); `@Observable final class ThemeStore { var current: Theme; func select(_ theme: Theme) }` persisted in UserDefaults under `app.theme`.

- [ ] **Step 1:** Move the AppTheme cases into `Theme.builtIns` (keep `AppTheme` as a thin raw-value bridge for stored values, migrating `app.theme` old values).
- [ ] **Step 2:** Inject `ThemeStore` into the environment in `GroovelightApp`; replace `Color.brand` with `theme.brand` at the call sites that use it (keep the static as a default for contexts without the environment).
- [ ] **Step 3:** Use `theme.waveformIncoming/.waveformOutgoing` in the waveform view instead of `.brand/.secondary`.
- [ ] **Step 4:** Add the theme picker to Settings (Appearance section) showing a swatch per theme.
- [ ] **Step 5: Verify** by building and switching themes in the running app (screenshot each), then commit.

### Task 4: Crossfader in the playback engine

**Files:**
- Modify: `GroovelightKit/Sources/PlayerCore/PlaybackController.swift`
- Test: `GroovelightKit/Tests/GroovelightKitTests/PlaybackTests.swift`

**Interfaces:**
- Produces: `public var crossfader: Double` (0 = deck A only, 1 = deck B only, 0.5 = both). Setting it, when no fade is running, sets the two decks' mixer volumes by an equal-power curve and leaves the playing deck audible. `public var isCrossfaderManual: Bool { fade == nil }`.

- [ ] **Step 1: Write the failing test** - play a tone on the queue, set `crossfader = 0`, assert deck 0's mixer volume > 0.9 and deck 1's < 0.1 (expose a test-only read of the mixer volumes through `@testable`), then `crossfader = 1` and assert the reverse. Also assert that starting a mix sets `isCrossfaderManual == false`.
- [ ] **Step 2: Run it to verify it fails.**
- [ ] **Step 3: Implement** the property: equal-power gains `sin(position * pi/2)`, `cos(position * pi/2)`; ignore it while `fade != nil`; store it in UserDefaults via the app layer (no, keep the controller pure - the app persists it).
- [ ] **Step 4: Run the test to verify it passes** and the existing PlaybackTests still pass.
- [ ] **Step 5: Commit.**

### Task 5: Larger dual waveform with beat ticks and the crossfader

**Files:**
- Modify: `App/Sources/Views/DeckWaveforms.swift` (becomes `MixBar`), `App/Sources/Views/FloatingPlayerBar.swift`
- Create: `App/Sources/Views/CrossfaderView.swift`

**Interfaces:**
- Consumes: `WaveformEnvelope` (Task 2), `Theme` (Task 3), `PlaybackController.crossfader` (Task 4), `MixDisplay` (existing).
- Produces: `struct MixBar: View { var isExpanded: Bool }` - two lanes 120x28 pt when expanded, beat ticks from each lane's BeatGrid (existing mapping in DeckWaveforms.laneView), and `CrossfaderView(width:) ` below them bound to `Binding(get: { player.crossfader }, set: { player.crossfader = $0 })`.

- [ ] **Step 1:** Extract the tick-mapping into `private func tickPositions(grid:span:time:rate:width:) -> [(x: CGFloat, isBar: Bool)]` and keep the existing behavior (this is a refactor with no visual change; verify with a screenshot diff).
- [ ] **Step 2:** Draw the lanes from `WaveformEnvelope` at the lane's pixel width in one Canvas pass (one Path for all bars, filled once) instead of one fill per bar.
- [ ] **Step 3:** Add `CrossfaderView`: a 2:1 horizontal slider styled as a DJ crossfader (a rounded track, a center notch, a wide thumb), with keyboard support (left/right arrows) and a double-click to center.
- [ ] **Step 4:** Put the expanded `MixBar` behind a chevron in the player bar (collapsed by default, persisted in `player.mixBarExpanded`); keep the two mini lanes when collapsed.
- [ ] **Step 5: Verify** in the running app: expanded bar shows both lanes, ticks align during a mix, the crossfader moves deck volumes (listen: one deck fades out), and the collapsed bar is unchanged in size. Screenshot both. Then commit.

### Task 6: Start Automix and Next that mixes

**Files:**
- Modify: `GroovelightKit/Sources/PlayerCore/PlaybackController.swift` (`next()`, `startAutomix()`), `App/Sources/Model/AppModel.swift`, `App/Sources/Views/FloatingPlayerBar.swift`, `App/Sources/GroovelightApp.swift` (Controls menu)
- Test: `GroovelightKit/Tests/GroovelightKitTests/PlaybackTests.swift`

**Interfaces:**
- Produces: `public var isAutomixing: Bool` (observable); `public func startAutomix()` (turns on the beatmatched crossfade for the session and starts it if a song plays); `public func stopAutomix()`; Next calls `mixNextNow()` when `isAutomixing` and a next song exists, else the current hard cut.

- [ ] **Step 1: Write the failing tests** - (a) with automix on and a two-song queue, `next()` starts a fade (`isMixing` true, queue advanced to song 2) instead of a cut; (b) with automix off, `next()` cuts (no fade); (c) at the end of the queue, `next()` still stops cleanly.
- [ ] **Step 2: Run them to verify they fail.**
- [ ] **Step 3: Implement** `startAutomix`/`stopAutomix` and the `next()` branch; reuse `mixNextNow()` unchanged (it already handles grids, the seek, the bass swap and the fallback).
- [ ] **Step 4: Run the tests to verify they pass**, then run the full suite.
- [ ] **Step 5: Add the UI** - a "Start Automix" button next to the transport (turns into "Stop Automix" with a brand tint while on) and a Controls menu item with a shortcut; both call AppModel methods that also persist `player.autoMix`.
- [ ] **Step 6: Verify** in the app: press Start Automix, then Next - the songs overlap for the mix length with beatmatched tempo; press Next again mid-mix does not start a second fade. Commit.

### Task 7: Performance pass

**Files:**
- Modify: wherever Task 1's baseline points (expected: `App/Sources/Views/BrowseViews.swift`, `App/Sources/Support/ArtworkImage.swift`, `App/Sources/Views/MixBar.swift`)

**Interfaces:**
- Produces: a before/after table in `docs/PERFORMANCE.md`.

- [ ] **Step 1:** Re-record the Task 1 traces with the new MixBar.
- [ ] **Step 2:** Fix the top three leaf functions the trace shows (likely: per-frame Canvas path building - now solved by the single-path draw; the Songs table's per-row work; artwork decode). Each fix: measure, change, re-measure, keep only if the trace improves.
- [ ] **Step 3:** Cap the waveform TimelineView at 20 Hz when no mix runs (it already pauses when not playing) and 60 Hz during a mix only if the trace shows headroom.
- [ ] **Step 4:** Write the before/after numbers into `docs/PERFORMANCE.md` and commit.

### Task 8: Full verification and install

- [ ] **Step 1:** `swift test` in GroovelightKit - all suites pass.
- [ ] **Step 2:** Release build with the documented flags; `ditto` to /Applications; `codesign --verify --strict`.
- [ ] **Step 3:** Relaunch under the LaunchAgent (`launchctl kickstart -k gui/$(id -u)/dev.actsseven.numusic.agent`), confirm the window opens and no crash report appears.
- [ ] **Step 4:** Capture light and dark screenshots of Home, Songs, the collapsed and expanded MixBar, and Settings Appearance; check text fits, nothing is clipped, and the waveform colors contrast in both.
- [ ] **Step 5:** Play a song, press Start Automix then Next, and confirm the two waveforms' beat ticks stay aligned through a 30 s mix.
- [ ] **Step 6:** Confirm the analysis job still runs after the install (`tempoCheckedAt` count rises) and commit everything.
