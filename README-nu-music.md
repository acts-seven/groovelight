# nu-music

A fork of [Groovelight](https://github.com/irwingbraga/groovelight) (GPL-3.0), reshaped around one goal: a huge local
library (77k songs, 5 TB) that stays instant, plays files untouched, and keeps Apple Music as the source of truth for
favourites so they still reach the iPhone.

## What this fork adds

- **Favourite recovery from Apple Music XML exports** (AppleMusicXMLImporter): matches tracks by folder + file name, so
  a volume move does not matter. Recovers the favourites Music.app no longer shows.
- **Apple Music bridge** (AppleMusicBridge): mirrors loves back to Music.app (adding the file if it is not imported yet),
  and imports the current favourites. Music.app stays authoritative; nu-music never waits on it (optimistic UI, async write).
- **Scripted library setup for development**: -GLAddFolder <path> in Debug builds, and Debug builds run unsandboxed so a
  scan can open any folder. Release keeps the sandbox and the full entitlement set (App/nu-music-release.entitlements).

## What came from the base

Bit-perfect CoreAudio output (hog mode, per-song sample-rate switching, integer formats, signal-path view), gapless
playback with pre-decoded next tracks, SQLite/GRDB library with FTS search, smart playlists, skins, MCP + CLI control,
wireless sync, and the Apple Music-like layout.