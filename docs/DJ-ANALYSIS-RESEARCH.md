# How DJ apps detect BPM and key

Research notes, 10 Dec 2026. The four mainstream DJ apps are closed source; this is what is
publicly documented or independently reconstructed. Rekordbox's beat grid and key stages are the
best documented (see REKORDBOX-RESEARCH.md), and the other apps' key detectors fall in the same
broad family.

## The two shared families

Every one of them solves the same two problems, and they all pick from the same toolbox:

- **Tempo / beat grid**: an onset envelope (spectral flux, usually), autocorrelation or a comb
  filter to find the beat period, then a phase search to place the first beat. Octave ambiguity is
  resolved with a prior or a preference range. Rekordbox then refines the grid on kick attacks and
  follows tempo changes in windows; the others do the same in spirit.
- **Key**: estimate how much energy sits on each of the twelve pitch classes (a chroma or HPCP
  profile), then match that against 24 major/minor key templates (Krumhansl & Kessler probe-tone
  profiles, Shaath's popular-music profiles, or Faraldo's EDM-fitted "edma" profiles). The best
  correlation wins. Differences are in the front end (whitening, harmonic weighting, gating),
  the profiles, and post-rules (prefer minor on a tie, bass-root correction).

## The apps

| App | BPM | Key | Notation |
| --- | --- | --- | --- |
| **rekordbox** | Onset envelope, autocorrelation × Fourier with a tempo prior, kick-attack line fit, dynamic tempo segments. | Whitened HPCP with harmonic votes, gated, matched to edma profiles, minor tie-break. | Camelot or classic |
| **Serato** | Beat detection on an onset envelope; auto-analyses on import, editable grid. | Chroma profile + key templates, same family. | Camelot |
| **Traktor** | "Analyze (Async)" runs tempo and key together; beat detection was updated for mixed genres and tempos. | Chroma-based estimation against 24 templates. | Open Key (1d-12m) |
| **VirtualDJ** | Batch or on-load analysis; tempo estimate plus grid. | Chroma profile matched to major/minor templates. | Camelot, Open Key or note names |

Where each result is stored differs, and it matters more than the math: rekordbox, Traktor and
Serato keep analysis in their library database (Travel to CDJs via export), while VirtualDJ
largely keeps it in its own database too. Only a key written into the file's metadata tag travels
between all of them - which is why DJs run one trusted analyzer and sync that value.

## Where all of them slip

The same hard cases show up in every app's results (and in our own editor's notes):

- Modulating tracks: one section's key is reported for the whole track.
- Ambiguous major/minor: relative keys share all seven notes, so a 8A/8B swap is common.
- Bass-heavy tracks: a strong sub can pull the estimate a fifth away.
- Heavily processed or distorted audio: the harmonic content is smeared.
- Sparse or percussive intros: too little tonal evidence early.

Accuracy comparisons (DJ TechTools, 2015 and earlier) found even the best apps around 70% on
real-world electronic tracks, with Mixed In Key consistently ahead. Key detection is an
estimation problem, not a solved one.

## Grid, cue and waveform verification in nu-music

Traktor's [grid tutorial](https://docs.native-instruments.com/ni-tech-manuals/traktor-pro-manual/en/advanced-usage-tutorials)
places a downbeat marker at the attack and checks later passages for drift. The
[rekordbox manual](https://cdn.rekordbox.com/files/20261125175011/rekordbox7.3.0_manual_EN.pdf#page=14)
treats beatgrid, cue and phrase analysis as separate choices. These are documented
behaviours. The vendor algorithm descriptions above are reconstructions.

The macOS analyzer streams the playable region in sections, including the outro. It measures attack
times against the source sample clock, evaluates recurring pulses at competing tempos and checks
signed residuals over the song. A brief high-frequency onset followed by a low-frequency body can
locate the start of a kick before its bass reaches full strength. A −60 dBFS silence floor excludes
near-silence; local contrast allows detection over an already loud mix. Solo cueing uses the measured
attack. Auto Mix also needs evidence for the musical boundary and a grid that holds through the overlap.

Full-track waveform peaks come from decoded samples. For a compressed overview, every sample
contributes to the minimum and maximum of its time bucket. The detail view and bass overlay share
the same source-frame origin as the grid. See the [BBC waveform generator](https://github.com/bbc/audiowaveform)
and [onset backtracking](https://librosa.org/doc/main/generated/librosa.onset.onset_backtrack.html).

For an accuracy check, pin track IDs and reserve a holdout before tuning. Mark attacks from audio
with both grids hidden. Compare the old and new grids against the same marks in the opening, after
breakdowns and through the last supported kick. Report coverage, signed error, octave disagreements
and fallback alongside median and 95th-percentile absolute error. The fit's own residuals are diagnostic;
the acceptance figures use independent references. Capture both decks on a shared output clock to
separate analysis errors from transport timing. Existing version-2 library rows stay eligible for
explicit re-detection without automatically entering a version-upgrade backlog.

## Hearing an attack in a mix

A short high-frequency click can identify the front of a kick, while the subsequent bass
oscillations help distinguish it from a hat. A clap can have multiple closely spaced attacks,
and a snare can have a pitched low body under the noise. A bass pluck can have both a click
and a low body. The detector therefore also examines how the low cycles change pitch and
level across the first 120 ms. A sliding bass and a long electronic kick can still be
acoustically ambiguous. Controlled comparisons use the same kick, snare, clap, hat and bass
stems alone, together and with the kick muted. Fraunhofer provides analogous annotated
acoustic, sampled and synthesized drum recordings. [IDMT-SMT-Drums](https://www.idmt.fraunhofer.de/en/publications/datasets/drums.html)

A 1 ms end-drift limit is a limit on *change* in offset. Identical drift can coexist with
an early or late first cue. Measure the entrance separately and compare repeated, independently
observed transients at the two ends. Track the uncertainty, extent of coverage and bar count
alongside the measured change. The 16-bar transport test records the two source clocks and
the musical attacks separately.

## Sources

- rekordbox 7 manual: https://cdn.rekordbox.com/files/20261125175011/rekordbox7.3.0_manual_EN.pdf
- rbxport analysis docs: https://github.com/chrisle/rbxport/blob/main/crates/rbl-analysis/docs/pipeline.md
- Traktor key guide: https://www.openkeyscan.com/traktor-key-detection-guide
- VirtualDJ key guide: https://www.openkeyscan.com/virtualdj-key-detection-guide
- Serato key guide: https://www.openkeyscan.com/serato-key-detection-guide
- DJ TechTools key comparison 2015: https://djtechtools.com/2015/11/16/key-detection-software-comparison-2015-edition
- Gomez and Herrera, ISMIR 2004: https://archives.ismir.net/ismir2004/paper/000142.pdf
