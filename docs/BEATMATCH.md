# Beatmatching

Detects a song's tempo, keeps a beat grid, and mixes one song into the next on the beat, in the spirit of
Serato Pyro: the incoming song is pitched to the outgoing tempo for the length of the crossfade.

## Where it lives

| Piece | Location | What it does |
| --- | --- | --- |
| `BeatGrid` | `GroovelightKit/Sources/BeatKit/BeatGrid.swift` | Tempo, first beat, confidence; beat/phrase times and offsets. |
| `TempoEstimator` | `GroovelightKit/Sources/BeatKit/TempoEstimator.swift` | BPM and beat phase: spectral-flux onsets, autocorrelation × Fourier, quarter-frame comb phase. |
| `DownbeatDetector` | `GroovelightKit/Sources/BeatKit/DownbeatDetector.swift` | Musical 1 from 12-band novelty at 1/2/4/8 bars; shifts the grid onto the downbeat. |
| `BassSwap` | `GroovelightKit/Sources/BeatKit/BassSwap.swift` | Outgoing low-pass / incoming high-pass cutoffs across a fade. |
| `KeyDetector` | `GroovelightKit/Sources/BeatKit/KeyDetector.swift` | Musical key: whitened HPCP with harmonic votes + edma profiles, minor tie-break. |
| `MixPlanner` | `GroovelightKit/Sources/BeatKit/MixPlanner.swift` | Octave-correct tempo ratio (clamped to ±8%), phrase plans incl. the final-phrase fade. |
| `MixRecommender` | `GroovelightKit/Sources/BeatKit/MixRecommender.swift` | Ranks candidates by tempo error and Camelot-key distance. |
| `TempoAnalyzer` | `GroovelightKit/Sources/LibraryKit/TempoAnalyzer.swift` | Decodes up to 60 s and returns grid + key; `setAnalysis` stores both. |
| Tempo-synced crossfade | `PlaybackController.beatmatchEnabled` | While a crossfade runs, the incoming deck's rate is set to the outgoing tempo; reset when the fade ends. |

`BeatKit` is a dependency-free target: pure math, no audio engine, no database. `PlayerCore` and
`LibraryKit` both depend on it.

## Using it

- Settings, Playback: turn on **Crossfade songs**, then **Beatmatch the crossfade** (saved as `player.beatmatch`).
- **Auto-mix every song** (`player.autoMix`) overlaps each song into the next by **Mix length** (default 30 s,
  `player.mixLength`), forcing beatmatch and bass swap on. **Controls → Mix to Next Now** (⌘⇧M) starts the
  same overlap immediately, in the middle of a song. The player bar shows a live `MIX 0:12` readout while
  a mix runs.
- Tempo matching only needs a BPM tag on both songs. **Phase alignment** (fade on the outgoing
  phrase boundary, incoming first downbeat on that boundary) needs the measured beat grid, and
  **key suggestions** need the measured key: use ⋯ → **Detect BPM & Key**, or Settings → Playback →
  **Re-measure Library for Beatmatching** to fill them for tagged songs in the background.
- Bit-perfect mode disables it, like every other processing stage.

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

It was visually verified in the running app (only the playing deck's lane animates) and does not change audio.

## What is deliberately not done yet

- **Tempo changes.** The grid is one fixed tempo per song, measured on the first 60 s. Rekordbox tracks
  tempo changes in 16 s windows and fits a line through kick attacks for ~3 ms accuracy; we defer both.
- **Downbeat confidence.** If the bar-position vote is close, the detector keeps the comb's phase instead
  of guessing. A hand-corrected grid (below) fixes the rest.
- **Octave ambiguity.** The estimator prefers 70–180 BPM; `MixPlanner` resolves half/double time between
  two songs, so a 90 BPM song can mix with a 180 BPM one at ratio 1.

## Tests

`GroovelightKit/Tests/GroovelightKitTests/BeatKitTests.swift`: beat/phrase math, tempo recovery on
synthesized click tracks at 90/128/174 BPM (up to octave), key detection on major/minor chords,
Camelot compatibility, Mix this next ranking, phase alignment, silence and short inputs,
octave resolution, ratio clamping and phrase-aligned plans.

`GroovelightKit/Tests/GroovelightKitTests/PlaybackTests.swift`: the level tap's 64-sample history
(`levelTapKeepsTheLatestHistory`) and the decks feeding the waveforms (`decksFeedTheWaveforms`).

Run them with:

    export DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer
    cd GroovelightKit && swift test --filter "BeatGrid|TempoEstimator|MixPlanner|KeyDetector|MixRecommender"

## BPM for the whole library (Dec 9 2026)

- `TempoAnalyzer.analyzeDetailed(...)` decodes up to 60 seconds of a file (or a CUE track's region)
  once and returns an `AudioAnalysis` with a `BeatGrid` and a `KeyEstimate`;
  `LibraryDatabase.setAnalysis` stores tempo, beat phase, bar/phrase length and key and stamps
  `tempoCheckedAt` (migrations v16/v17), so undecodable files are not retried forever.
- `TempoStore` mirrors the loudness job: it measures one song at a time in the background, analyzes the
  current and next song first, and only reads undecoded files from a slow drive while playback is paused.
  It is enabled by the Beatmatch toggle and saved as `player.tempoAnalysis`.
- Progress (`measured of total detected`) shows under Settings, Playback → Crossfade while Beatmatch is on.
- A song's **⋯ → Edit Beat Grid…** opens a sheet to tap tempo, nudge the first beat in 10 ms or whole
  beats, halve/double the BPM, or re-detect. The correction is stored immediately and the detected key is kept.
- A song's **⋯ → Detect BPM & Key** measures it on demand; tempo and key appear beside the quality badge
  in Now Playing. **View → Mix This Next** (⌘⌥M) lists compatible songs from the whole library with a
  Play Next button; the button in the player bar opens the same sheet.
- Query helpers: `LibraryDatabase.trackIdsNeedingTempo` (limit / among) and `tempoProgress`.
