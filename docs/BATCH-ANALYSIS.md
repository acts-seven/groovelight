# Preparing a large nu-music library

The Release build of nu-grid-pilot can prepare full-song waveforms, tempo, cue points and beat timing in a separate local cache. It reads the track list without running library migrations. It never writes to the audio files or the track table.

## Plan first

Build from the repository root. The standalone Mac bundle already includes the executable and its frameworks. When using that bundle, set `pilot=./nu-grid-pilot` in the extracted folder and skip the build.

```zsh
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer xcrun swift build --package-path GroovelightKit -c release --product nu-grid-pilot
pilot="$PWD/GroovelightKit/.build/release/nu-grid-pilot"
library="$HOME/Library/Containers/dev.actsseven.numusic/Data/Library/Application Support/Groovelight/Library.sqlite"
"$pilot" batch "$library" --plan
```

Planning only reads library metadata. It reports eligible tracks, estimated source bytes, audio hours and tracks over the buffering limit. Shared CUE files can count more than once. Explicitly locked grids are excluded. Older databases without the lock column never acquire a new column.

## Run and resume

Use a small selection first. The limit includes previously completed entries in the first N tracks ordered by source path and cue start. Only the final command selects the entire eligible library.

```zsh
"$pilot" batch "$library" --limit 100 --workers 2
caffeinate -i "$pilot" batch "$library" --all --workers 3
```

Stop with Control-C. Repeating the same command verifies existing results, skips unchanged files and retries missing, changed or broken entries. Each song commits to Library.analysis-v1.sqlite beside Library.sqlite in one SQLite transaction. Keep its WAL and shared-memory companions together. Leave at least 3 GB free locally for 70,000 typical songs. Output reports saved, cached and failed counts, source bytes processed and elapsed seconds. Failures include the track ID on standard error and yield a nonzero exit status. Reconnect any missing volume before retrying.

## Throughput and playback

- Two slots are the default. For the tested M2 Pro with Music Storage, use `--workers 3` for a dedicated run. The best three-slot pilot took 59.77 seconds for 100 songs. Four slots took 59.58 seconds but raised peak memory from 1.36 to 1.97 GB in those runs. Drive load matters more than this small difference. One sequential reader requests read-ahead for each file and overlaps disk access with analysis. For regular full tracks, decoded blocks feed both the waveform and the beat detector. Cue regions keep separate seeks and consecutive regions of an unchanged buffered file can share its bytes. Files above 192 MiB stream alone and may require additional reads.
- Choose one slot to reduce resource use. For a fast SSD try four to six slots. The runner uses utility priority, reduces concurrency in low power mode or with elevated temperature, and pauses new work under serious or critical thermal pressure.
- The separate command does not monitor the player's transport. A busy shared drive can affect playback. For long runs, use idle hours and keep the source volume mounted.
- The matching macOS build uses the cache for whole-song seek bars, dashboard previews and unlocked version 2 grids in Auto Mix. Detailed waveform zoom still decodes from the source. Explicit reanalysis in the app is independent. Existing manual edits, displayed library values and locks remain in the library.
- Cache validity includes the detector format version, standardized source path, cue region, byte count, modification time and file number. A change to audio that preserves all file attributes requires a fresh cache. The original single-file command continues to return full diagnostic JSON.
