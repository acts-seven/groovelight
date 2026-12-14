# Auto Mix on macOS

Turn on **Controls → Auto Mix** (⇧⌘M by default) or use the same switch in **Settings → Playback**. Pick songs in the order you want to hear them. **Next** mixes sooner. **Play Now** on a later queue entry brings just that song forward. When the queue runs low, Auto Mix can append library suggestions after your choices.

Turn Auto Mix off for gapless playback. **Next still performs a one-shot transition** of the length chosen in Settings → Playback → Up Next (8, 12, 16 or 24 bars, default 8) without turning Auto Mix on. Legacy fade lengths and beatmatching preferences are ignored. Switching on bit-perfect output turns Auto Mix off, and enabling Auto Mix releases bit-perfect output.

## How transitions work

[Engadget’s 2016 hands-on](https://www.engadget.com/2016-02-11-seratos-dj-tech-is-ready-to-mix-playlists-on-your-iphone.html) describes how Serato Pyro handled skipping, tempo matching and returning to the incoming song’s tempo. [Serato’s launch description](https://9to5mac.com/2016/02/11/dj-software-veteran-serato-launches-ios-app-to-intelligently-mix-your-music/) describes echoing out when tempos differ substantially. The bar counts and limits below are nu-music choices.

| Situation | Playback |
| --- | --- |
| Verified or user-locked grids within 6% | Match the incoming downbeat to the device clock. Prefer a 16-bar overlap on a phrase boundary and allow shorter departures when necessary. The last kick helps exclude trailing silence. |
| Next on compatible grids | Aim for the next playable bar and a four-bar handoff. Check enough surrounding beats for drift before committing. |
| Next with Auto Mix off | One-shot only. Require both bar grids, match tempo without guessing an octave, prefer a phrase within one bar, then overlap exactly the selected 8/12/16/24 bars clipped to the music available. Without a shared grid, use a dry blend of the same length and leave both songs at their own tempo. Auto Mix stays off. |
| Matched transition ends | Ease back to the song’s own tempo over roughly eight bars, preserving the playback speed setting. Pause suspends the return. A one-shot Next uses the same recovery while Auto Mix remains off. |
| Reliable grids too far apart | Echo the outgoing song briefly at a delay derived from its beat and play the incoming song at its own speed. |
| Unverified rhythm or missed launch | Use a short timed blend without stretching the incoming song. A BPM tag alone cannot establish where a bar starts. |

Auto Mix uses the two decks’ playback rates to match tempo. Pitch follows the temporary rate change and returns with it. The automatic overlap uses an equal-power blend without sweeping filters across the kick. These choices preserve transient timing.

Direct playback can start at the first detected kick. An explicit seek wins. Auto Mix chooses its own downbeat or phrase entry. A drifting grid needs a verified correction before it can drive a synced transition. An octave-related BPM alone does not establish a shared bar clock.

## Where it lives

| Piece | Location | What it does |
| --- | --- | --- |
| `BeatGrid` | `GroovelightKit/Sources/BeatKit/BeatGrid.swift` | Tempo, first beat, confidence; beat/phrase times and offsets. |
| `TempoEstimator` | `GroovelightKit/Sources/BeatKit/TempoEstimator.swift` | BPM and beat phase: spectral-flux onsets, autocorrelation × Fourier, quarter-frame comb phase. |
| `DownbeatDetector` | `GroovelightKit/Sources/BeatKit/DownbeatDetector.swift` | Musical 1 from 12-band novelty at 1/2/4/8 bars; shifts the grid onto the downbeat. |
| `BassSwap` | `GroovelightKit/Sources/BeatKit/BassSwap.swift` | Outgoing low-pass / incoming high-pass cutoffs across a fade. |
| `KeyDetector` | `GroovelightKit/Sources/BeatKit/KeyDetector.swift` | Musical key: whitened HPCP with harmonic votes + edma profiles, minor tie-break. |
| `MixPlanner` | `GroovelightKit/Sources/BeatKit/MixPlanner.swift` | Phrase and bar timing, with a 6% tempo limit for automatic matching. |
| `MixRecommender` | `GroovelightKit/Sources/BeatKit/MixRecommender.swift` | Ranks candidates by tempo error and Camelot-key distance. |
| `TempoAnalyzer` | `GroovelightKit/Sources/LibraryKit/TempoAnalyzer.swift` | Measures timing, grid evidence and key for the library. |
| Auto Mix | `PlaybackController.isAutomixing` | Plans the handoff, schedules both decks and restores tempo. |
| One-shot Next | `PlaybackController.oneShotNextEnabled`, `nextTransitionBars` | Plans an explicit Next mix without enabling Auto Mix; macOS enables it, iOS keeps hard-skip Next. |

## Dual waveform in the player bar

The player bar shows two tiny scrolling waveforms, one lane per deck, fed by a per-deck RMS level tap on
each deck's mixer (`LevelTap` in `PlayerCore`: 64 samples of history, each with its buffer's duration).

- Outside a mix, the lane for the deck playing the current song is tinted with the brand color; the idle
  deck is dimmed.
- During a mix, both lanes are drawn from a `MixDisplay` captured when the fade starts: each song's
  `BeatGrid`, each deck's position in its song at that moment, and the incoming deck's tempo ratio. The
  incoming lane brightens while the outgoing one dims, following the fade.
- Beat ticks are drawn on each lane from that song's beat grid, brighter on the first beat of each bar.
  Because a beat-matched mix starts the incoming song on its first downbeat and pitches it to the outgoing
  tempo, the two lanes' ticks line up while the mix is in sync, like a DJ player's stacked waveforms.
- It is shown in the full and medium player bar layouts, not the compact one, and is hidden from accessibility.

## Tests

`GroovelightKit/Tests/GroovelightKitTests/BeatKitTests.swift`: beat/phrase math, tempo recovery on
synthesized click tracks at 90/128/174 BPM (up to octave), key detection on major/minor chords,
Camelot compatibility, Mix this next ranking, phase alignment, silence and short inputs,
octave resolution, ratio clamping and phrase-aligned plans.

`GroovelightKit/Tests/GroovelightKitTests/PlaybackTests.swift`: the level tap's 64-sample history
(`levelTapKeepsTheLatestHistory`) and the decks feeding the waveforms (`decksFeedTheWaveforms`).

The pyro-prefixed tests cover transition planning and mode changes. To run the opt-in playback check, set NU_PYRO_OUTPUT to the numeric device ID of BlackHole 2ch. The check validates the device name and routes only its two engines to that loopback.

    export DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer
    swift test --package-path GroovelightKit --filter "pyro|PlayQueueTests|MixPlannerPhraseTests|OpeningVerificationTests"

## Library analysis

Use **Settings → Playback → Detect BPM in the background** to control the library job. Auto Mix can request a grid check for the current and next tracks. **Edit Beat Grid…** lets you correct tempo and downbeats manually.
