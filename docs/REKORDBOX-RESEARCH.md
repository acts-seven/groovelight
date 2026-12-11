# How rekordbox detects tempo, beat grid and key

Research notes, 9 Dec 2026. Rekordbox's algorithms are proprietary; the most detailed public
account is the rbxport reverse-engineering project, checked against rekordbox 7's manual and
marketing. Links at the bottom.

## What rekordbox actually does

### Analysis settings (official)
- Track Analysis Modes: Normal (fixed BPM range), Dynamic (tempo changes), Auto (only with
  Use high precision BeatGrid analysis). High precision is slower but more accurate. Analyses
  can cover BPM/Grid, KEY, Phrase and Vocal; auto-analysis runs on import, and results can be
  fetched from AlphaTheta's cloud (about 26% faster, per their research).
- Results are stored in the library (and exported to CDJs), not written to the audio tags;
  the user can manually adjust BPM, grid and cue points afterwards.
- rekordbox 7 also detects vocal positions with an AI model and labels phrase sections
  (intro, up, chorus, etc.). Its Intelligent Playlist matches on BPM, key, genre and artist.

### Beat grid (rbxport reconstruction)
1. Onset envelope over the whole track: spectral flux, a 1024-sample FFT every 256 samples,
   summing only rises in each frequency bin. Local average subtracted, clipped at zero,
   peak-normalised. Unlike a plain amplitude difference, held notes and decays add nothing.
2. Tempo: autocorrelation peaks at the beat period and its multiples, combined with the
   Fourier magnitude at each exact candidate rate (autocorr times sqrt(fourier) times a prior).
   The Fourier term kills the common one-and-a-half-beats error. Candidates include simple
   multiples/fractions; a broad prior centred on 132 BPM only breaks octave ties. Default
   70-180 BPM. Using the whole track reveals tempo changes anywhere in it.
3. Phase: a comb over the envelope at 32 phases refines the period and picks the phase;
   the first grid is only accurate to about 3 ms.
4. Kick attacks: the strong rise in the 900-9000 Hz RMS nearest each predicted beat (within
   about 15 ms) gives sample-accurate timestamps. A weighted straight line is fitted through
   up to 600 attacks, refitted without outliers, fixing the period to well under 0.01 BPM, and
   extended over the whole track. The line is fitted twice (on the beat and half a beat later)
   and the variant collecting more kick strength wins.
5. Tempo changes: the tempo is re-measured in 16-second windows; grid changes are cut at
   settled sections, with a transient-walker for transitions without clear kicks.
6. No rounding: a search refines the tempo in 0.002 BPM steps; in one rekordbox library,
   13,894 of 35,262 grids were non-integer (drum and bass around 173.97-174.01). Rounding
   173.97 to 174 puts a grid 52 ms early after five minutes.

### Musical key (rbxport reconstruction)
1. 4096-sample Hann frames, no overlap (about 93 ms at 44.1 kHz); spectral peaks between
   25 Hz and 3.5 kHz, with parabolic interpolation between bins.
2. Whitening: flatten the peaks' spectral envelope so a loud bass region cannot drown quiet
   high notes.
3. HPCP (harmonic pitch-class profile): each peak votes for its own pitch class and for
   f/2, f/3 and f/4 with weights 1, 0.6, 0.36, 0.22; cosine weighting one semitone wide.
4. Gate: in each frame, bins below 0.2 of that frame's strongest bin are zeroed, so only
   sounding notes count. Frames are averaged and a detuning correction rolls the profile
   onto the nearest semitone.
5. Pearson correlation against 24 rotated profiles. The best profiles for EDM are Faraldo's
   edma ones (fitted on dance music):
   edma major = 1.00 0.29 0.50 0.40 0.60 0.56 0.32 0.80 0.31 0.45 0.42 0.39
   edma minor = 1.00 0.31 0.44 0.58 0.33 0.49 0.29 0.78 0.43 0.29 0.53 0.32
6. PreferMinor rule: a close call between a major and its parallel minor goes to the minor
   (bias 0.1). Optional bass-root/bass-vote rules did not help on the reference playlist.
7. Accuracy: 141/155 (91%) exact with edma + PreferMinor (Krumhansl + PreferMinor 0.2 got 140).
   Key profile alone was right on 103; the rule fixed 44 and broke 6. Residual errors are
   mostly the same tonic with the other mode (8), a fifth away (4), or elsewhere (2).
   Independent DJ TechTools tests (2015) found rekordbox 4 around 70% on 66 real tracks and
   46% on simple triads - key detection is genuinely ambiguous, not a solved problem.

### Downbeat and phrases (rbxport reconstruction)
- A detected first beat and the musical downbeat are different decisions. Rekordbox builds a
  half-beat grid (8 positions per bar), takes 12 log-spaced band energies (40 Hz-10 kHz) at
  each, and measures novelty: the distance between the spectra before and after, at 1, 2, 4
  and 8 bars. Only local peaks count; each scale is normalised so a long phrase weighs as
  much as a bar. The eight bar positions are scored by the peaks landing on them; if the
  winner is a midpoint, the whole grid moves half a beat. Phrase starts are the four-bar
  novelty peaks on downbeats (about six per track). This is what makes quantized loops and
  phrase-aware mixing land musically.

## What we adopted in nu-music
- Spectral-flux onsets (512-point FFT, hop 64 at about 11 kHz); autocorrelation times
  sqrt(Fourier) times a gentle 132 BPM prior; quarter-frame comb phase with window-centre
  timestamp correction.
- edma key profiles, peak whitening, HPCP harmonic votes, 0.2 frame gate, and the
  PreferMinor tie-break.
- Phrase-aligned final-phrase fades and Mix this next (BPM + Camelot) were already in place.

## Deliberately deferred
- Kick-attack line fitting (3 ms accuracy), 0.002 BPM refinement, and multi-tempo segments:
  large complexity for a library of 77k tracks analysed on an external drive; our measured
  beat phase is good enough for a fade that starts within a 250 ms tick.
- Half-beat downbeat novelty and phrase starts are now implemented (DownbeatDetector): 12 log bands,
  novelty at 1/2/4/8 bars, peaks only, 8 bar positions scored, half-beat grid shift. A close vote keeps
  the comb phase. The remaining gap is the confidence gate: we require a 1.25x margin over the runner-up.
- Whole-track analysis (we decode at most 60 s per song), vocal detection and cloud analysis.

## Sources
- rekordbox 7.3 manual: https://cdn.rekordbox.com/files/20261125175011/rekordbox7.3.0_manual_EN.pdf
- rekordbox 7 overview: https://rekordbox.com/en/feature/overview/
- rbxport beat grid: https://github.com/chrisle/rbxport/blob/main/crates/rbl-analysis/docs/algorithms/beat.md
- rbxport key detection: https://github.com/chrisle/rbxport/blob/main/crates/rbl-analysis/docs/algorithms/key.md
- rbxport downbeat: https://github.com/chrisle/rbxport/blob/main/crates/rbl-analysis/docs/algorithms/downbeat.md
- rbxport phrase: https://github.com/chrisle/rbxport/blob/main/crates/rbl-analysis/docs/algorithms/phrase.md
- rbxport pipeline: https://github.com/chrisle/rbxport/blob/main/crates/rbl-analysis/docs/pipeline.md
- DJ TechTools key comparison: https://djtechtools.com/2015/11/16/key-detection-software-comparison-2015-edition
- Gomez & Herrera, ISMIR 2004 (chroma + Krumhansl): https://archives.ismir.net/ismir2004/paper/000142.pdf
