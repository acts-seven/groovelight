# Proposed beatmatch regression rule

**Rule text**

When a reported beatmatch is wrong, keep its detector version, source revision, playable region, expected timing and observed timing. Label the first transient and count the bars with the grid hidden. Distinguish a constant offset from cumulative drift, a wrong tempo multiple, a wrong downbeat, a syncopated fill and a render-clock error. Treat an ambiguous sound or a model-only disagreement as a review case. Replay the failure on the old and candidate builds and compare fresh or held-back controls before accepting a shared detector change. Keep deliberate edits authoritative for their own track.

**Rationale**

A tempo error and a phase error need different corrections. Pooling beats hid a first-kick outlier, and an accurate render clock coexisted with a sample-rate-dependent launch delay. Source revision and independent labels make each case reproducible.

**Confidence**

High for the replay and evidence workflow. Individual instrument and meter labels need source review. This proposal is local to nu-music.

## Applied finding: delayed low-band opening cue

**Rule text**

When a separately measured opening transient with a decaying kick body precedes the first strict kick cue by at most 120 ms, allow it to become the solo-playback cue only if its two-band attack/body matches at least one later strict kick in the same source. Keep the strict kick event list, tempo fit and grid phase unchanged. Keep an uncorroborated onset as a review case.

**Rationale**

The first kick in “Old Stomping Grounds” (review case 43826) was independently marked at 0.402 s and backtracked to 0.4011 s, while the strict cue landed at 0.510 s. The low-body transient extractor found the earlier onset, but it was absent from the low-band attack candidate list, so the previous recovery path never examined it. Comparing its local attack and bass body with later strict kicks recovered the cue without using the proposed grid to place it.

**Observed check**

The revised cue is 0.912 ms from the blind mark. Fourteen changed, marked development cues all improved; none worsened. The frozen 20-track holdout changed two cues: one with a reference improved by 0.023 ms and one lacked a reference; no marked holdout cue worsened. The unresolved 120 ms “Ring Ring” and 58 ms “Visibile” misses remain in the error ledger and were not used to tune this rule.

**Confidence**

High for the reviewed 43826 waveform and regression case; moderate for generalization. The rule is implemented in the solo-cue recovery path and the existing reviewed replay manifest retains 43826. It is not promoted to a global skill or agent rule.

## Open regression: kick-only half-time pulse

**Rule proposal**

When kick timing supports a tempo and its double, compare full-band transient timing, phrase/bar accents and the numbered beat count across multiple rhythmic sections. Do not treat an integer BPM or a kick-only fit as enough to settle an octave. If the independent beat count and the drum-body grid still disagree, retain the octave ambiguity, withhold automatic beatmatching and keep the measured error in the replay ledger.

**Observed case**

“Kick The Doors Down” (review case 68469) has a 87 BPM kick-only fit, while 179 independently marked beats across steady sections measure 174.061 BPM. The candidate grid has 0.157 confidence and is classified as drifting, so the app already withholds a bar-compatible automatic entrance. A separate review found that the local full-band and downbeat scores still prefer or tie the lower pulse; I did not force a double-time result from the external reference alone.

**Rationale**

This is the classic situation where kicks on alternate beats produce a strong half-time autocorrelation. The beat count and phrase length can be wrong even while every detected kick touches a grid line. A shared correction needs to work on steady 87 BPM controls as well as double-time drum-and-bass tracks.

**Confidence**

High that the current app and independent references disagree; moderate on the intended metrical level until the attack/bar evidence is resolved. Keep this case as an open development failure; it was not a holdout and was not used to tune the cue change.

## Applied finding — the repeating drum can miss beat one

In development case 12257, all 58 interior template matches landed at beat
index 1 modulo 4. The old fit sampled index 0 only. It discarded all 58,
leaving 10.161 ms of drift across the independently reviewed first and last
kicks. Selecting alternate occurrences when the fixed position lacks support
reduced the observed change to about 0.001 ms. The resulting 132.980786 BPM
remains fractional. This small measured difference is below the resolution of
one source sample and does not certify microsecond precision.

Keep the opening and ending out of the fine fit. Verify the period on separate
matches using the original numbered beats. Reject a conflicting ending. When
the repeated sound has multiple correlation delays, use it for period alone
and require distinct, tight peaks. Case 15238 exposed why this matters. A
broad spread passed as three adjacent peaks and increased raw drift from
1.120 to 2.095 ms despite a better average slope. The revised check rejects
that correction. Timing instability still requires a fade.

For a pair of decks, combine the signed rate mismatch over the actual beat
count with the source drift before comparing against 1 ms. A 0.75 ms source
error and 0.4 ms rate error in the same direction must fail together.

Confidence is high for the reproduced sampling and playback faults, moderate
for extrapolation to other music. The tests include a shifted final section,
an unresolved offbeat, a smeared transient, a locked tempo and a fractional
clock. The 20 fixed comparison tracks supplied no tuning labels.
