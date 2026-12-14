# nu-music

A fast, local-first music player for macOS, built for very large libraries that live on their own drives.

nu-music is a fork of [Groovelight](https://github.com/irwingbraga/groovelight). It keeps what is good about the
Apple-Music-like layout and iTunes-era library management, and adds what a huge, hand-curated collection needs:

- **Instant at scale.** SQLite with FTS5 search (measured under 10 ms per query on a 77,000-song library) and bulk
  directory scanning through `getattrlistbulk`, so a slow USB drive is the only bottleneck.
- **Untouched playback.** Bit-perfect CoreAudio output: hog mode, per-song sample-rate switching and integer formats,
  with a signal-path view that shows the first stage that changes a sample, if any.
- **Automatic DJ-style mixing.** Beat-matched, phrase-aligned transitions with bass swap, plus drift-corrected tempo
  matching: the incoming deck's rate is solved so both ends of the overlap stay in phase, not just its start.
- **Your files stay yours.** Nothing is moved, renamed or retagged unless you ask. Library edits (loved flags,
  playlists, play counts) live in the app's own database.
- **Apple Music coexistence.** Import favourites and playlists from a Music / iTunes `Library.xml` export, and copy
  loved songs back into Music.app so they still reach your iPhone.

## Requirements

macOS 15 or later. Building needs Xcode (the current code is built against the macOS 27 SDK) and
[XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

## Build

```sh
xcodegen generate
xcodebuild -project nu-music.xcodeproj -scheme nu-music -configuration Release build
```

Or open `nu-music.xcodeproj` in Xcode after generating it. Release builds are sandboxed; Debug builds are not, which
lets a scripted scan open any folder (`-GLAddFolder <path>`).

## First run

Add the folder that holds your music (Settings, Library, Add Folder). The first scan of a big library on a slow drive
takes a while; after that only what changed is checked, using the folder's change history.

## Favourites from Apple Music

Settings, General, Favourites:

- **Import Favourites from XML…** reads an exported `Library.xml` and loves the matching local songs.
- **Copy Favourites to Apple Music** mirrors loved songs back to Music.app, so the iPhone gets them through iCloud.

## License

GPL-3.0. nu-music is a derivative work of Groovelight by Irwing Braga, and keeps its license and the notices of
the bundled third-party software (see `LICENSE` and `THIRD_PARTY_NOTICES.md`).