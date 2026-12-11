# Notarised GitHub releases + working Sparkle updates — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox syntax for tracking.

**Goal:** Ship nu-music from GitHub so a stranger can download the DMG in Chrome, open the app with no Gatekeeper tricks, and receive future versions via Sparkle auto-update.

**Architecture:** Reuse upstream Groovelight's existing pipeline (`.github/workflows/release.yml` + `scripts/make-dmg.sh`, which already know Developer ID import, inside-out re-signing, hardened runtime, notarytool and `generate_appcast`) and fix the fork drift that stopped it ever running signed: wrong project/scheme/app names in `make-dmg.sh`, Sparkle feed + Ed public key still pointing at upstream, no signing/Sparkle secrets in this repo, and local manual releases bypassing the workflow. Add the missing step upstream skipped: notarise + staple the **app** before packaging, then sign + notarise + staple the DMG.

**Tech Stack:** Xcode-beta/xcodebuild via XcodeGen (`project.yml`), Sparkle 2.6, `codesign`/`notarytool`/`stapler`, GitHub Actions (`macos-26`), GitHub Releases.

## Global Constraints

- Bundle ID `dev.actsseven.numusic` is frozen forever. Changing it makes a new app: existing installs never update and the sandbox library container is abandoned. Display name may change before the first signed release; bundle ID may not, ever.
- One Apple team signs everything. **Decided 2026-12-12: enrolment is under a different team than `MHW58UT524`**, so the Developer ID cert is issued to the enrolled team `<TEAMID>` (fill in at Task 0) and every baked-in `MHW58UT524` prefix changes to `<TEAMID>` in the same release (file list in Task 0). The library DB lives in the bundle-ID sandbox container (`~/Library/Containers/dev.actsseven.numusic/…/Library.sqlite`), not the group container, so the group change should not strand data — Task 3 proves the existing DB loads.
- Never commit, echo, or log: the `.p12` + its password, the notary `.p8`, the Sparkle EdDSA private key. Locally they live in the login keychain / a password manager; in CI only as masked GitHub secrets.
- Never fix signing with `codesign --deep` on the app: it drops entitlements and the app silently runs unsandboxed with a fresh DB (learned Dec 9, see memory/projects/nu-music/state.md).
- Hardened runtime ON only for Developer ID builds (already the behaviour in `make-dmg.sh`); ad-hoc builds keep it OFF or wavpack.framework aborts dyld on Team ID mismatch.
- Signed release version numbers are monotonic in both parts: `MARKETING_VERSION` and `CFBundleVersion` (Sparkle compares this; CI passes `github.run_number` — keep that, never ship a signed build with build `1`).
- A real `git tag` push triggers releases. `gh release create` does not create a triggering tag (API-created tags don't fire the workflow) — that is how 0.9.11/0.9.12 shipped with no appcast.

## Why downloads and updates are broken today (verified 2026-12-12)

1. **"Damaged" screenshot:** `/Applications/nu-music.app` is ad-hoc (`Signature=adhoc`, `TeamIdentifier=not set`), the DMG is unsigned (`code object is not signed at all`), and there is no Developer ID identity on this Mac (`security find-identity` shows only two local certs + one Apple Development). A quarantined (Chrome-downloaded) ad-hoc app is exactly what modern macOS reports as "damaged and can't be opened". Fix: Developer ID + notarisation + stapling (Tasks 2–5). Stopgap for already-shared copies: `xattr -dr com.apple.quarantine /Applications/<app>` — a stopgap, not a fix.
2. **Update feed points at upstream:** `SUFeedURL` = `github.com/irwingbraga/groovelight/releases/latest/download/appcast.xml` and `SUPublicEDKey` is upstream's key (project.yml + App/Info.plist). Our own feed returns **404** (verified), and any appcast we published signed with our own key would fail EdDSA verification against upstream's public key.
3. **No Sparkle key, no appcast:** `gh secret list` on `acts-seven/groovelight` is empty, so the workflow's `generate_appcast` step is skipped (`HAS_SPARKLE_KEY` false) and v0.9.12 shipped a DMG only — no `appcast.xml` asset.
4. **Build number `1`:** installed app has `CFBundleVersion=1`; upstream feed is at build `33` (hence the local `SUSkippedVersion=33` pref hack). Sparkle would never offer our builds over that.
5. **CI path broken for the fork:** `scripts/make-dmg.sh` still builds `Groovelight.xcodeproj` / scheme `Groovelight` / `Groovelight.app`; the fork's project is `nu-music.xcodeproj` / scheme `nu-music` / `nu-music.app`. The `.mcpb` step in release.yml has the same stale path. So even with secrets, the workflow would fail.
6. **Main binary is arm64-only** (vendor frameworks and Sparkle are universal). Intel Macs can't run it. Release build must be universal.
7. **Observed 2026-12-12 08:30 — "The update is improperly signed and could not be validated" (Sparkle code-signing rejection).** Root cause verified by inspecting both apps: the installed fork is `dev.actsseven.numusic`, ad-hoc, `TeamIdentifier=not set`, but its feed still offers upstream 0.9.10 (build 33), whose app is `dev.irwingbraga.groovelight` signed by team `MHW58UT524` with hardened runtime. Sparkle refuses to replace an app with one whose bundle ID and code-signing team don't match the host — correctly. (Side-confirmation: `MHW58UT524` is upstream's team, which is why the fork must sign with the maintainer's own enrolled team, Task 0.) Interim advice for anyone already on a fork build: Cancel, never install that prompt; silence it with `defaults write dev.actsseven.numusic SUSkippedVersion 33`. The real fix is Tasks 1–2 (own feed + own key) plus the one-time manual install in Task 4.

## Approaches considered

- **A (recommended): Developer ID + notarised/stapled DMG + own Sparkle feed, reusing upstream's pipeline.** $99/yr Apple Developer Program enrolment for the signing team if not already enrolled (Task 0 checks). Only option where Chrome-downloaded builds open with one click and Sparkle updates install silently. Upstream already wrote ~90% of it; the work is fork-drift repair + secrets + verification.
- **B: Stay ad-hoc/free.** Fix only the Sparkle feed/key so updates work between ad-hoc builds, and publish an instructions page (`xattr -dr com.apple.quarantine …` / Privacy & Security → Open Anyway). $0, but every new user hits the "damaged" screenshot — this is the status quo that produced the bug report. Acceptable only as a bridge while enrolment clears.
- **C: Mac App Store / TestFlight.** Rejected: review-cycle delays for a personal music player, and sandbox/App Store rules fight the app's job (reading a 77k-track library on external drives, controlling Music.app via the bridge). Developer ID outside the Store is the right channel.
- **D: Sign with someone else's Developer ID.** Rejected: certificate misuse, and one revocation kills every install's trust. The publisher's team signs; no exceptions.

## Review Focus

- Quarantined download of the final DMG via Chrome on a clean user/volume: app must open with no `xattr`, no right-click ritual. (Task 6 gate)
- Update from the last ad-hoc build (0.9.12) to the first notarised build: will **not** happen via Sparkle (new Ed key). One-time manual install must be called out in release notes. (Task 4/6)
- Hardened-runtime launch with all vendor frameworks (wavpack first — it aborted before): app must launch and play audio, not just pass `codesign -v`. (Task 3 gate)
- App-group entitlement vs signing team mismatch: every `MHW58UT524` prefix (entitlements, project.yml, ControlKit group constant, MCP launcher anchor) must match the enrolled `<TEAMID>`, or the sandbox group/control port breaks at runtime. (Task 0/2/3)
- Appcast signed with the wrong Ed keypair: feed returns 200 on `releases/latest`, enclosure URL resolves, `sparkle:version` > installed `CFBundleVersion`, signature verifies against the `SUPublicEDKey` shipped in the app. (Task 6 gate)

---

### Task 0: Decisions and Apple prerequisites (user, one pass)

- [ ] **Step 1: Fill in the enrolled team.** Answered 2026-12-12: enrolled under a team **other than** `MHW58UT524`. Get its 10-character Team ID from the Apple Developer portal (Membership page) and use it as `<TEAMID>` everywhere below. Note the local `Apple Development` cert visible on this Mac is team `KV4HD5BZTP1` — if that is not the enrolled team, ignore it for distribution. Prefixes to change from `MHW58UT524` to `<TEAMID>` (Task 2): `project.yml` app-group (`<TEAMID>.dev.actsseven.numusic`) and iOS `DEVELOPMENT_TEAM`; `App/Groovelight.entitlements` + `App/nu-music-debug.entitlements` app-group; `GroovelightKit/Sources/ControlKit/ControlProtocol.swift` `appGroup` (currently the stale upstream string `MHW58UT524.dev.irwingbraga.groovelight` — this change also fixes that drift); `extension/server/groovelight-mcp` codesign anchor `subject.OU`.
- [ ] **Step 2: Public name — decided: keep `nu-music`.** Answered 2026-12-12. "Pure Vision 2" in the screenshot is a renamed copy (a `/Applications/Pure Vision 2.app` also exists on this Mac); no rename work. Bundle ID stays `dev.actsseven.numusic` regardless.
- [ ] **Step 3: Create the Developer ID Application certificate** at certificates.apple.com for that team (CSR from Keychain Access → download cert → double-click to install in login keychain). Verify: `security find-identity -v -p codesigning` now lists `Developer ID Application: <Name> (<TEAMID>)`.
- [ ] **Step 4: Create an App Store Connect API key** (App Store Connect → Users and Access → Integrations → App Store Connect API; role: Developer or Admin). Download the `.p8` once (Apple never shows it again) plus note Key ID + Issuer ID. Store `.p8` in a password manager, never the repo.
- [ ] **Step 5: Export backups to the password manager:** the `.p12` (Keychain Access → My Certificates → Export) with its export password. This is the recovery path if the Mac dies.

### Task 1: Generate our Sparkle EdDSA keypair

**Files:**
- Modify (Task 2): `project.yml` `SUPublicEDKey`, `App/Info.plist` `SUPublicEDKey`

**Interfaces:**
- Produces: public key string → Task 2 sets it as `SUPublicEDKey`; private key → GitHub secret `SPARKLE_PRIVATE_KEY` (Task 5) and offline backup.

- [ ] **Step 1: Generate.** Use the Sparkle tools from the SPM checkout, e.g. `build/Release/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys`. It writes the private key to the login keychain and prints the public key.
- [ ] **Step 2: Export the private key to a file and back it up** in the password manager. File content (single base64 line) is what `SPARKLE_PRIVATE_KEY` holds. Never commit it; delete the working file after Task 5.
- [ ] **Step 3: Sanity-check direction:** public key goes in the app, private key signs the feed. Swapping them means updates silently never verify.

### Task 2: Repo fixes — feed, names, universal build, app-level notarisation

**Files:**
- Modify: `project.yml` (SUFeedURL, SUPublicEDKey, display name if Task 0 renamed; app-group prefix if team changed)
- Modify: `App/Info.plist` (same SUFeedURL/SUPublicEDKey — keep both in sync as today)
- Modify: `scripts/make-dmg.sh` (fork names; notarise app before DMG; universal arch)
- Modify: `.github/workflows/release.yml` (mcpb path; fail-closed on tags; asset naming `nu-music-$VERSION.dmg`)

**Interfaces:**
- Consumes: public Ed key (Task 1), team/name decisions (Task 0)
- Produces: `scripts/make-dmg.sh` honouring `DEVELOPER_ID_IDENTITY`, `NOTARY_KEY_PATH/ID/ISSUER_ID` (unchanged env contract with release.yml) and emitting `build/nu-music-$VERSION.dmg`.

- [ ] **Step 1: Point Sparkle at our repo.** In both `project.yml` and `App/Info.plist`: `SUFeedURL` → `https://github.com/acts-seven/groovelight/releases/latest/download/appcast.xml`; `SUPublicEDKey` → Task 1 public key. Keep `SUEnableInstallerLauncherService` as-is.
- [ ] **Step 2: Apply the `<TEAMID>` prefix changes** listed in Task 0 Step 1 (4 files + iOS team), then `xcodegen generate`.
- [ ] **Step 3: Fix `make-dmg.sh` fork drift.** `Groovelight.xcodeproj`→`nu-music.xcodeproj`, scheme `Groovelight`→`nu-music`, `Groovelight.app`→`nu-music.app`, DMG name `Groovelight-$VERSION.dmg`→`nu-music-$VERSION.dmg`, CLI sign identifier `dev.irwingbraga.groovelight.cli`→`dev.actsseven.numusic.cli`. Add universal build: `ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO` to the xcodebuild invocation (vendor frameworks + Sparkle are already universal; verify main binary with `lipo -info` after build).
- [ ] **Step 4: Notarise the app, not just the DMG.** Current script notarises only the DMG — a copied-out app then has no ticket and Gatekeeper blocks it. New order: inside-out re-sign (existing loop, keep `--preserve-metadata=entitlements` on the app, no `--deep`) → zip app with `ditto -c -k --keepParent` → `xcrun notarytool submit --wait` → `xcrun stapler staple` the **app** → build DMG from the stapled app → sign DMG → notarise DMG → staple DMG. On rejection, print `xcrun notarytool log <id>` (script already does for the DMG; do the same for the app submission).
- [ ] **Step 5: Fail-closed verification gates in the script** (after existing `codesign --verify` + get-task-allow guard): `spctl -a -vv -t exec` on the app, `stapler validate` on app and DMG, and assert `lipo -info` shows both archs when universal is requested.
- [ ] **Step 6: Fix release.yml drift.** `.mcpb` step path `Groovelight.app`→`nu-music.app` (or drop the step if the fork doesn't ship the extension — maintainer call, note it in the PR). Add a guard: on tag pushes, require the Developer ID + notary + Sparkle secrets and fail loudly if absent (ad-hoc fallback stays available only for `workflow_dispatch` test builds). Keep the real-tag-trigger + non-prerelease behaviour; keep `generate_appcast` on the DMG (upstream's proven enclosure type) — Task 6 proves a DMG-enclosure update installs end-to-end.
- [ ] **Step 7: Regenerate and build ad-hoc once** to prove no breakage: `xcodegen generate`, local Release build, launch, confirm no update is offered from the old upstream feed anymore.

### Task 3: Local signed + notarised dress rehearsal

- [ ] **Step 1:** Store a notarytool keychain profile locally: `xcrun notarytool store-credentials nu-music-notary --apple-id <id> --team-id <TEAMID>` (prompts for an app-specific password; never echo it).
- [ ] **Step 2:** Run the signing script with `DEVELOPER_ID_IDENTITY="Developer ID Application: …"` and the notary profile (extend the script to accept a keychain profile as an alternative to the `.p8` API-key args — same env slot, local only).
- [ ] **Step 3: Launch gate:** mount the DMG, copy app to /Applications, launch normally. Confirm the existing library DB loads (track count intact — proves the app-group team change stranded nothing) and that the embedded CLI still reaches the app (`groovelight --version` plus one control call — proves the ControlKit group constant matches the new entitlement). Must open under hardened runtime with wavpack/SFBAudioEngine loaded and play audio (the Dec 9 ad-hoc failure mode). If dyld library-validation rejects a framework, read the rejection — the fix is signing that nested binary in the inside-out loop, not disabling library validation and not `codesign --deep`.
- [ ] **Step 4: Gatekeeper gate:** `spctl -a -vv -t exec` accepts the app; `stapler validate` passes app + DMG; `codesign -dvv` shows `TeamIdentifier=<TEAMID>`, runtime flags, a timestamp authority, and entitlements intact (sandbox + app-group, **no** `get-task-allow`).

### Task 4: First signed release cut-over

**Files:**
- Modify: `project.yml` `MARKETING_VERSION` (e.g. `0.9.13`; or `1.0.0` if the rebrand wants a clean start — maintainer call)
- Create: `docs/releases/v0.9.13.md` (release notes, incl. "one-time manual install; auto-update starts after this build")

- [ ] **Step 1:** Bump version in `project.yml`, run `xcodegen generate` (the `.xcodeproj` is generated/gitignored — forgetting this ships the old number), commit.
- [ ] **Step 2:** Push a real tag: `git tag v0.9.13 && git push origin v0.9.13`. Watch the Actions run; expected assets: `nu-music-0.9.13.dmg` and `appcast.xml` (verify with `gh release view v0.9.13 --json assets`).
- [ ] **Step 3:** Verify the published feed: `curl -sL https://github.com/acts-seven/groovelight/releases/latest/download/appcast.xml` → item with our version, `sparkle:version` = the run number, enclosure URL 200, Ed signature present.

### Task 5: GitHub secrets

Set per the workflow header (repo Settings → Secrets → Actions), values via interactive `gh secret set`, never pasted into chat/logs: `DEVELOPER_ID_P12` (base64 of Task 0 `.p12`), `DEVELOPER_ID_P12_PASSWORD`, `DEVELOPER_ID_IDENTITY`, `NOTARY_KEY_P8` (base64), `NOTARY_KEY_ID`, `NOTARY_ISSUER_ID`, `SPARKLE_PRIVATE_KEY` (Task 1 private key, one line).

- [ ] **Step 1:** Set each secret interactively. Confirm with `gh secret list` (names only).
- [ ] **Step 2:** Confirm the workflow's "Check the signing secrets" step passes on the next run (Task 4). Order note: do Task 5 before Task 4's tag push.

### Task 6: End-to-end verification (the acceptance test)

- [ ] **Step 1: Clean-download test.** From a browser, download the published DMG (Chrome, quarantine applied), open it, drag to /Applications, launch. Pass = opens on first double-click, no "damaged", no Open Anyway, no `xattr`. This is the screenshot bug, closed.
- [ ] **Step 2: Update test.** Install the Task 4 build, then publish a trivial next build (version bump only, real tag push). Launch the old build → Check for Updates → prompt appears → Install → relaunch on the new version, library/database intact. Pass = Sparkle path proven with our feed, our Ed key, DMG enclosure, hardened runtime.
- [ ] **Step 3: Regression pass.** Full test suite green (note: PlaybackTests need a working audio device — a wedged TASCAM HAL fails them unrelatedly; `sudo killall coreaudiod` first), app runs from /Applications with sandbox entitlements present.
- [ ] **Step 4:** Update local install-recipe docs/state so future releases go through `scripts/make-dmg.sh`/tag pushes only — the Dec 9 manual `CODE_SIGN_IDENTITY=-` recipe is retired for anything shared.

### Task 7: Runbook

**Files:**
- Create: `docs/RELEASING.md`
- Modify: project memory state (`~/.local/share/opencode/files/memory/projects/nu-music/state.md`)

- [ ] **Step 1:** Write `docs/RELEASING.md`: prerequisites (secrets, cert expiry — Developer ID certs last ~5 years; renew before expiry or notarisation/update trust dies), the exact release sequence (bump → `xcodegen generate` → commit → `git tag` → push → verify assets + feed), and the Task 6 checks as a pre-announce checklist.
- [ ] **Step 2:** Record in project memory: team chosen, that ad-hoc/manual releases are retired, where backups live (password-manager entry names only — never values), and the one-time-manual-install note for ≤0.9.12 users.
- [ ] **Step 3:** Optional follow-ups (separate, not this plan): universal-build size check, delta updates (`generate_appcast` handles once two signed builds exist), retiring the local `SUSkippedVersion=33` pref on the maintainer's own machine.

## Verification summary (all must be observed, not assumed)

- `security find-identity -v -p codesigning` lists the Developer ID identity.
- `codesign -dvv` on the shipped app: team set, runtime flags, timestamped; entitlements contain sandbox/app-group, no `get-task-allow`.
- `xcrun stapler validate` passes on app and DMG; `notarytool` submission status `Accepted`.
- `spctl -a -vv -t exec` accepts; clean Chrome-downloaded copy launches first try.
- `curl` of the live appcast: 200, correct version/build, enclosure resolves.
- Previous signed build auto-updates to the next signed build with library intact.