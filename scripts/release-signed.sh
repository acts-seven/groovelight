#!/bin/zsh
# Builds, signs, notarises and packages nu-music for public release.
#
# Needs, on this Mac:
#   1. A paid Apple Developer Program membership (a free Personal Team cannot issue these).
#   2. A "Developer ID Application" identity   (signs the app and the DMG)
#   3. A "Developer ID Installer" identity     (signs the .pkg)
#   4. A notarytool keychain profile:
#        xcrun notarytool store-credentials nu-music \
#          --apple-id <your Apple ID> --team-id <TEAMID> --password <app-specific password>
#
# Environment:
#   NOTARY_PROFILE   keychain profile name (default: nu-music)
#   DEVELOPER_TEAM    team id (default: taken from the signing identity)
#
# Without the identities the script stops and says what is missing; it never falls back to ad-hoc signing.
set -euo pipefail

cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode-beta.app/Contents/Developer}"

APP_NAME="nu-music"
BUNDLE_ID="dev.actsseven.numusic"
VERSION=$(grep -m1 'MARKETING_VERSION:' project.yml | sed -E 's/.*"([0-9.]+)".*/\1/')
DIST="dist"
NOTARY_PROFILE="${NOTARY_PROFILE:-nu-music}"

echo "==> nu-music $VERSION"

# 1. Identities -------------------------------------------------------------
APP_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | grep "Developer ID Application" | head -1 | sed -E 's/.*"(.+)".*/\1/' || true)
PKG_IDENTITY=$(security find-identity -v 2>/dev/null | grep "Developer ID Installer" | head -1 | sed -E 's/.*"(.+)".*/\1/' || true)
if [[ -z "$APP_IDENTITY" ]]; then
  echo "Missing a Developer ID Application identity. Create one at developer.apple.com (Certificates, + Developer ID Application), or in Xcode: Settings > Accounts > Manage Certificates." >&2
  exit 1
fi
if [[ -z "$PKG_IDENTITY" ]]; then
  echo "Missing a Developer ID Installer identity (Certificates, + Developer ID Installer)." >&2
  exit 1
fi
TEAM="${DEVELOPER_TEAM:-$(echo "$APP_IDENTITY" | sed -E 's/.*\(([A-Z0-9]+)\).*/\1/')}"
echo "    app identity:  $APP_IDENTITY"
echo "    pkg identity:  $PKG_IDENTITY"
echo "    team:          $TEAM"

# 2. Build, signed with hardened runtime and a timestamp ---------------------
/opt/homebrew/bin/xcodegen generate >/dev/null
xcodebuild -project nu-music.xcodeproj -scheme nu-music -configuration Release \
  -derivedDataPath build-signed \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="$APP_IDENTITY" \
  DEVELOPMENT_TEAM="$TEAM" \
  ENABLE_HARDENED_RUNTIME=YES \
  OTHER_CODE_SIGN_FLAGS="--timestamp" \
  build | tail -3

APP="build-signed/Build/Products/Release/$APP_NAME.app"
codesign -vvv --deep --strict "$APP"
spctl -a -vv -t exec "$APP"

# 3. Notarise and staple the app -------------------------------------------
mkdir -p "$DIST"
rm -f "$DIST/$APP_NAME.zip"
ditto -c -k --keepParent "$APP" "$DIST/$APP_NAME.zip"
xcrun notarytool submit "$DIST/$APP_NAME.zip" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
rm -f "$DIST/$APP_NAME.zip"

# 4. The package: signed, notarised, stapled --------------------------------
rm -rf "$DIST/pkgroot" "$DIST/staging"
mkdir -p "$DIST/pkgroot" "$DIST/staging"
ditto "$APP" "$DIST/pkgroot/$APP_NAME.app"
pkgbuild --root "$DIST/pkgroot" --identifier "$BUNDLE_ID" --version "$VERSION" \
  --install-location /Applications "$DIST/$APP_NAME-$VERSION-unsigned.pkg" >/dev/null
productsign --sign "$PKG_IDENTITY" --timestamp "$DIST/$APP_NAME-$VERSION-unsigned.pkg" "$DIST/$APP_NAME-$VERSION.pkg"
rm -f "$DIST/$APP_NAME-$VERSION-unsigned.pkg"
xcrun notarytool submit "$DIST/$APP_NAME-$VERSION.pkg" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$DIST/$APP_NAME-$VERSION.pkg"
xcrun stapler validate "$DIST/$APP_NAME-$VERSION.pkg"

# 5. The disk image: signed, notarised, stapled -----------------------------
ditto "$APP" "$DIST/staging/$APP_NAME.app"
ln -s /Applications "$DIST/staging/Applications"
hdiutil create -volname "$APP_NAME" -srcfolder "$DIST/staging" -ov -format UDZO "$DIST/$APP_NAME-$VERSION.dmg" >/dev/null
codesign --sign "$APP_IDENTITY" --timestamp "$DIST/$APP_NAME-$VERSION.dmg"
xcrun notarytool submit "$DIST/$APP_NAME-$VERSION.dmg" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$DIST/$APP_NAME-$VERSION.dmg"
xcrun stapler validate "$DIST/$APP_NAME-$VERSION.dmg"
rm -rf "$DIST/pkgroot" "$DIST/staging"

echo "==> Done:"
ls -lh "$DIST/$APP_NAME-$VERSION.pkg" "$DIST/$APP_NAME-$VERSION.dmg"
