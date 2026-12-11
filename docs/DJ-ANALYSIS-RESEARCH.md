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

## What nu-music does

- Tempo: spectral-flux onset envelope, autocorrelation × Fourier magnitude with a gentle
  132 BPM prior, quarter-frame comb phase, then downbeat novelty at 1/2/4/8 bars.
- Key: peak whitening, HPCP with harmonic votes, 0.2 frame gate, edma profiles, minor tie-break.
- Both come from one decode of at most 30 seconds per song, stored in the library
  (bpm, beatPhase, bars/phrase, keyTonic, keyMinor) and stamped with tempoCheckedAt so a
  stopped run resumes where it left off.

## Processing a whole library without draining the battery

Analysis of ~77k tracks is a long job, so it is built to be a good citizen:

- One song at a time, decoded once for both tempo and key, at most 30 seconds.
- On AC power: utility priority. On battery: background priority, two seconds between songs,
  and it stops entirely below 20% charge or in Low Power Mode.
- It yields to playback (disk reads pause while music plays unless the file is already in memory).
- Results are committed per song, so quitting the app loses nothing; tempoCheckedAt makes the
  backlog resumable and the Settings row shows "N of M detected".

## Sources

- rekordbox 7 manual: https://cdn.rekordbox.com/files/20261125175011/rekordbox7.3.0_manual_EN.pdf
- rbxport analysis docs: https://github.com/chrisle/rbxport/blob/main/crates/rbl-analysis/docs/pipeline.md
- Traktor key guide: https://www.openkeyscan.com/traktor-key-detection-guide
- VirtualDJ key guide: https://www.openkeyscan.com/virtualdj-key-detection-guide
- Serato key guide: https://www.openkeyscan.com/serato-key-detection-guide
- DJ TechTools key comparison 2015: https://djtechtools.com/2015/11/16/key-detection-software-comparison-2015-edition
- Gomez and Herrera, ISMIR 2004: https://archives.ismir.net/ismir2004/paper/000142.pdf
