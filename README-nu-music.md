# nu-music

A fork of [Groovelight](https://github.com/irwingbraga/groovelight) (GPL-3.0), reshaped around one goal: a huge local
library (77k songs, 5 TB) that stays responsive, plays files untouched and keeps favourites locally.

## What this fork adds

- **Favourites** stay in nu-music. Use Settings → General → Import Favourites from XML to read an Apple Music or
  iTunes export. Existing favourites keep their dates. Newly imported favourites use the import date.
  Sort by Date Favourited in Songs or Loved Songs. These actions never open Music.
- **Scripted library setup for development**: -GLAddFolder <path> in Debug builds, and Debug builds run unsandboxed so a
  scan can open any folder. Release keeps the sandbox and the full entitlement set (App/nu-music-release.entitlements).

## What came from the base

Bit-perfect CoreAudio output (hog mode, per-song sample-rate switching, integer formats, signal-path view), gapless
playback with pre-decoded next tracks, SQLite/GRDB library with FTS search, smart playlists, skins, MCP + CLI control,
wireless sync, and the Apple Music-like layout.
