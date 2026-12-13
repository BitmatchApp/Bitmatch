#!/usr/bin/env bash
set -euo pipefail

# The artifact label becomes part of the output paths.
# Local, non-notarized review builds may use labels such as pr19-validation.
if [[ $# -ne 1 || ! "$1" =~ ^[0-9A-Za-z][0-9A-Za-z.+_-]*$ ]]; then
  echo "Usage: Scripts/release_mac.sh <version>" >&2
  exit 64
fi
VERSION=$1
PROJECT=${PROJECT:-BitMatch.xcodeproj}
SCHEME=${SCHEME:-BitMatch}
CONFIGURATION=${CONFIGURATION:-Release}
TEAM_ID=${DEVELOPMENT_TEAM:-AUJW7AGG26}
SIGN_IDENTITY=${SIGN_IDENTITY:-Developer ID Application: Michael Cerisano (AUJW7AGG26)}
NOTARY_PROFILE=${NOTARY_PROFILE:-bitmatch-notary}
SKIP_NOTARIZE=${SKIP_NOTARIZE:-0}
if [[ "$SKIP_NOTARIZE" != 0 && "$SKIP_NOTARIZE" != 1 ]]; then
  echo "SKIP_NOTARIZE must be 0 or 1" >&2
  exit 64
fi

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DIST_DIR="$ROOT_DIR/dist"
cd "$ROOT_DIR"
mkdir -p "$DIST_DIR"
RUN_DIR=$(mktemp -d "$DIST_DIR/BitMatch-$VERSION.run.XXXXXXXX")
echo "Working folder: $RUN_DIR"
DERIVED_DATA_PATH="$DIST_DIR/DerivedData"
ARCHIVE_PATH="$RUN_DIR/BitMatch-$VERSION.xcarchive"
ZIP_PATH="$RUN_DIR/BitMatch-$VERSION.app.zip"
DMG_ROOT="$RUN_DIR/dmg-root"
DMG_PATH="$RUN_DIR/BitMatch-$VERSION.dmg"
if [[ "$SKIP_NOTARIZE" == 1 ]]; then
  DMG_PATH="$RUN_DIR/BitMatch-$VERSION-unnotarized.dmg"
fi
CHECKSUM_PATH="$DMG_PATH.sha256"
APP_PATH="$ARCHIVE_PATH/Products/Applications/BitMatch.app"

echo "Building signed archive for BitMatch $VERSION"
xcodebuild archive \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration "$CONFIGURATION" \
  -destination "generic/platform=macOS" \
  -derivedDataPath "$DERIVED_DATA_PATH" \
  -archivePath "$ARCHIVE_PATH" \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="$SIGN_IDENTITY"

if [[ "$SKIP_NOTARIZE" == 0 ]]; then
  ARCHIVED_VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_PATH/Contents/Info.plist")
  if [[ "$ARCHIVED_VERSION" != "$VERSION" ]]; then
    echo "Archive version $ARCHIVED_VERSION does not match requested version $VERSION." >&2
    exit 65
  fi
fi

SPARKLE_FRAMEWORK="$APP_PATH/Contents/Frameworks/Sparkle.framework"
if [[ -d "$SPARKLE_FRAMEWORK" ]]; then
  # Sparkle's helpers come pre-signed by their maintainers; notarization needs
  # every nested binary signed with our Developer ID, hardened runtime and a
  # secure timestamp. Sign innermost first, then the framework, then the app.
  echo "Re-signing Sparkle helpers with the Developer ID"
  resign() {
    codesign --force --sign "$SIGN_IDENTITY" --options runtime --timestamp \
      --preserve-metadata=entitlements "$1"
  }
  resign "$SPARKLE_FRAMEWORK/Versions/B/XPCServices/Installer.xpc"
  resign "$SPARKLE_FRAMEWORK/Versions/B/XPCServices/Downloader.xpc"
  resign "$SPARKLE_FRAMEWORK/Versions/B/Autoupdate"
  resign "$SPARKLE_FRAMEWORK/Versions/B/Updater.app"
  resign "$SPARKLE_FRAMEWORK"
  resign "$APP_PATH"
fi

echo "Verifying code signature"
codesign --verify --deep --strict --verbose=2 "$APP_PATH"
codesign --display --verbose=4 "$APP_PATH"

echo "Creating notarization zip"
ditto -c -k --keepParent "$APP_PATH" "$ZIP_PATH"

if [[ "$SKIP_NOTARIZE" != "1" ]]; then
  echo "Submitting app to Apple notary service with keychain profile: $NOTARY_PROFILE"
  xcrun notarytool submit "$ZIP_PATH" --keychain-profile "$NOTARY_PROFILE" --wait

  echo "Stapling app notarization ticket"
  xcrun stapler staple "$APP_PATH"
fi

echo "Creating DMG"
mkdir -p "$DMG_ROOT"
ditto "$APP_PATH" "$DMG_ROOT/BitMatch.app"
ln -s /Applications "$DMG_ROOT/Applications"
hdiutil create -volname "BitMatch $VERSION" -srcfolder "$DMG_ROOT" -ov -format UDZO "$DMG_PATH"
rm -rf "$DMG_ROOT"
codesign --force --sign "$SIGN_IDENTITY" "$DMG_PATH"

if [[ "$SKIP_NOTARIZE" != "1" ]]; then
  echo "Submitting DMG to Apple notary service"
  xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait

  echo "Stapling DMG notarization ticket"
  xcrun stapler staple "$DMG_PATH"

  echo "Assessing Gatekeeper acceptance for app and DMG"
  spctl -a -vvv -t exec "$APP_PATH"
  spctl -a -vvv -t open --context context:primary-signature "$DMG_PATH"
fi

(
  cd "$RUN_DIR"
  shasum -a 256 "$(basename "$DMG_PATH")" > "$(basename "$CHECKSUM_PATH")"
)

# A local build must never replace a previously notarized release set.
if [[ "$SKIP_NOTARIZE" == 1 ]]; then
  echo "Local unnotarized build only. Release products are unchanged."
  echo "  $DMG_PATH"
  cat "$CHECKSUM_PATH"
  exit 0
fi

/usr/bin/python3 -B "$ROOT_DIR/Scripts/mac_release_products.py" "$RUN_DIR" "$VERSION"
if [[ ! -d "$RUN_DIR/previous" ]]; then rmdir "$RUN_DIR" || true; fi
echo
echo "Release artifact:"
echo "  $DIST_DIR/BitMatch-$VERSION.dmg"
echo "Checksum:"
cat "$DIST_DIR/BitMatch-$VERSION.dmg.sha256"
