# Identifiers

Groovelight grew out of **nu-music**, so three naming schemes coexist. Use the first one for anything new.

## The scheme

| Identifier | Used for | Status |
| --- | --- | --- |
| `dev.actsseven.numusic` | The macOS app bundle, the iOS one with `.ios`, the command line tool's parent (`.cli`), the MCP server, new keychain services and UTIs | **Canonical** |
| `MHW58UT524.dev.actsseven.numusic` | The App Group (a group always carries the team prefix), in the entitlements and `ControlPort.appGroup` | Canonical |
| `dev.irwingbraga.groovelight…` | Keychain services, exported UTIs, the backup launch agent, a few caches and queue labels | **Legacy**: kept only where renaming would lose data or break a record macOS keeps |

The product name is `nu-music` on macOS (no `PRODUCT_NAME` override: the built app is `nu-music.app`) and
`Groovelight` on iOS. The app displays itself as Groovelight; scripts must use the real product path.

## Legacy identifiers, and why they stay

- **Keychain services** `dev.irwingbraga.groovelight.lastfm`, `.wireless`, `.nas`, `.wireless-tls`
  (`App/Sources/Support/Keychain.swift`): renaming them orphans the Last.fm session, the paired devices' keys and the
  NAS logins already saved in the user's keychain. They would have to be migrated item by item first.
- **Exported UTIs** `dev.irwingbraga.groovelight.cassette` and `.backup` (`project.yml`, `Skins`, `BackupManager`):
  cassette designs and backups made with the old identifier must keep opening.
- **Backup launch agent** `dev.irwingbraga.groovelight.backup` (`BackupManager.agentName`,
  `App/LaunchAgents/`) and its `NSBackgroundActivityScheduler` id: the system knows the login item by that name and the
  user has approved it. Renaming it means registering a new agent and asking for approval again.
- **iOS background task** `dev.irwingbraga.groovelight.sync.check`: registered with the system in `project.yml`; it
  can only change together with the `BGTaskScheduler` registration.
- **Dispatch queue labels and Logger subsystems** (e.g. `dev.irwingbraga.groovelight.http`): cosmetic, nothing is
  stored under them, but they are scattered through files and safe to leave.

## Already unified

- The command line tool's cache of the next backup time: `dev.irwingbraga.groovelight.cli` → `dev.actsseven.numusic.cli`
  (only a cached date is lost).
- The helper's code signing identifier in `scripts/make-dmg.sh`: `dev.irwingbraga.groovelight.cli` →
  `dev.actsseven.numusic.cli`.

## Rules

1. New bundle ids, App Group members, UTIs, keychain services and helper identifiers use `dev.actsseven.numusic` (or a
   suffix of it).
2. Never rename a legacy identifier unless the data behind it is migrated (keychain items copied, files re-typed, the
   login item re-registered) and the old name still works for what is already out there.
3. The GitHub repository is `acts-seven/groovelight` (the git remote and the Sparkle feed). Use the fork for support and release links.
   `irwingbraga/groovelight` is the separate upstream project.
