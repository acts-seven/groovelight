#!/bin/bash
# Checks a built app's signature before it is packaged or shipped.
#
# Ad-hoc signing must never carry the hardened runtime: the hardened runtime turns on library validation, and ad-hoc
# code has no team, so macOS refuses to load frameworks signed by another team (Sparkle, the Swift runtime) and kills
# the app at launch. The hardened runtime is only for notarized Developer ID builds.
#
#   scripts/check-signing.sh path/to/nu-music.app [--sandboxed]
set -euo pipefail

APP="${1:?usage: scripts/check-signing.sh path/to/nu-music.app [--sandboxed]}"
WANT_SANDBOX="${2:-}"

INFO=$(codesign -dvv "$APP" 2>&1)
FLAGS=$(sed -n 's/^CodeDirectory .* flags=\([^ ]*\).*/\1/p' <<< "$INFO" | head -1)

if [[ "$FLAGS" == *runtime* && "$INFO" == *"Signature=adhoc"* ]]; then
    echo "error: $APP is ad-hoc signed with the hardened runtime: macOS will reject its frameworks at launch." >&2
    echo "       Ad-hoc builds must set ENABLE_HARDENED_RUNTIME=NO (scripts/make-dmg.sh does)." >&2
    exit 1
fi

if [[ "$WANT_SANDBOX" == "--sandboxed" ]]; then
    if ! codesign -d --entitlements - "$APP" 2>/dev/null | grep -q "com.apple.security.app-sandbox"; then
        echo "error: $APP is not sandboxed, but this build should be (Release uses App/nu-music-release.entitlements)." >&2
        exit 1
    fi
fi

echo "Signature OK: $(sed -n 's/^Signature=//p' <<< "$INFO" | head -1), flags ${FLAGS:-none}"
