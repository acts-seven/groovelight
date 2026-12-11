# Features other players don't have

A grounded idea list for Groovelight / nu-music: what no mainstream player does, what this codebase is
already close to, and what it would take. Status: **shipped** (in the app), **started** (code exists),
**idea**.

## Mixing and DJ (the Serato Pyro lane)

| Feature | Why almost nobody has it | Status | Effort |
| --- | --- | --- | --- |
| Beat-aware Auto-Mix: tempo-synced, phrase-aligned crossfades in a library player | DJ software mixes; players don't. Serato Pyro was iPhone-only and abandoned. | **shipped** (30 s auto-mix, Mix to Next Now, phrase/downbeat alignment, bass swap) | M |
| Harmonic mix assistant: detect key, suggest compatible Camelot neighbours | Players show key at most; none suggest the next song by key + BPM | **shipped** ("Mix This Next" sheet, Camelot + BPM ranking) | M |
| Beatgrid editor: tap tempo, nudge, half/double, stored per track | Rekordbox/Serato only; no general player has one | **shipped** (sheet in the song menu) | M |
| Hot cues and memory points, exported to DAPs with the playlists | DJ software only; DAP players rarely take cues | idea | M |
| Set recorder: capture a live mix with the tracklist and timestamps | DJ apps record audio, not a structured set log | idea | S |
| Tempo-aware smart playlists ("120-126 BPM, not played in 30 days") | Smart playlists usually ignore tempo | idea | S |
| Pitch fader with key lock, 8/16/50% ranges | DJ decks only | idea | S |

## Library management

| Feature | Why almost nobody has it | Status | Effort |
| --- | --- | --- | --- |
| Relink / repair for moved files: match by name + size + fingerprint, rewrite paths | Every app shows "missing file" and asks you to point at one folder at a time. This session fixed 80k paths by hand. | **started** (`TrackMatcher`, `AppleMusicXML`) | M |
| Cross-drive duplicate consolidation that keeps the best copy (bit depth, rate, format) and deletes only after checksum verification | Dedupe tools compare names; none rank audio quality and verify before deleting | idea | M |
| Per-file provenance: where a file came from, which drive it lived on, when it moved | Nobody keeps a history of a music file | idea | M |
| Merge another app's library into yours (Music XML import with matching) | Migration tools are one-way and lossy | **started** (`AppleMusicXMLImporter`) | S |

## Playback honesty and quality

| Feature | Why almost nobody has it | Status | Effort |
| --- | --- | --- | --- |
| Quality badge that says exactly what a crossfade, EQ or time-stretch costs the signal | Audiophile players hide processing or ban it; DJ apps never mention it | **shipped** | - |
| A/B compare two masters of the same song, sample-aligned | Mastering engineers use DAWs for this | idea | S |
| Bit-perfect-aware mixing: bypass the mix chain the moment the beat doesn't need it | No app ties processing to musical intent | **shipped** (bit-perfect bypasses crossfade, EQ and speed) | - |
| Per-band bass swap on the beat-matched fade | DJ mixers do it with separate channel EQs; library players never do | **shipped** (outgoing low-pass, incoming high-pass) | S |

## Its own character (already unique)

Vintage Now Playing skins (turntable, cassette, CD, PC Player, Corona), a Home that knows your listening,
MCP/CLI control for AI assistants, DAP-aware sync layouts, a 15-band parametric EQ with AutoEq import,
full-screen Metal visualizers, Cover Flow. These are shipped and are the app's identity.

## Recommended next three

1. **Kick-attack refinement**: fit a line through 900–9000 Hz attacks for ~3 ms grids (rekordbox does this).
2. **Multi-tempo tracks**: 16 s window re-measurement and grid cuts at tempo changes.
3. **Phrase labels and vocal positions**: intro/up/chorus sections and AI vocal detection, like rekordbox 7.