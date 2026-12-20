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

# Keep local signing checks available on an in-progress branch. Only a
# release build of the checked-in Mac scheme may use the public filenames.
release_revision() {
  local status revision
  status=$(git -C "$ROOT_DIR" status --porcelain --untracked-files=all) || return 1
  revision=$(git -C "$ROOT_DIR" rev-parse --verify HEAD) || return 1
  if [[ -z "$revision" || -n "$status" ]]; then
    echo "Commit all changes before making a Mac release." >&2
    return 1
  fi
  local upstream
  upstream=$(git -C "$ROOT_DIR" rev-parse --verify refs/remotes/origin/main) || return 1
  if [[ "$revision" != "$upstream" ]]; then
    echo "Mac releases require a checkout matching origin/main. Check your fetch and push status." >&2
    return 1
  fi
  printf '%s\n' "$revision"
}

check_release_source() {
  local current
  current=$(release_revision) || exit 65
  if [[ "$current" != "$SOURCE_REVISION" ]]; then
    echo "Source revision changed during the build." >&2
    exit 65
  fi
}

if [[ "$SKIP_NOTARIZE" == 0 ]]; then
  if [[ "$CONFIGURATION" != Release || "$PROJECT" != BitMatch.xcodeproj || "$SCHEME" != BitMatch ]]; then
    echo "Use the BitMatch Release configuration for distribution." >&2
    exit 65
  fi
  SOURCE_REVISION=$(release_revision) || exit 65
  /usr/bin/python3 -B "$ROOT_DIR/Scripts/check_release_notices.py" --sources mac
fi
# Check local packaging tools before spending time on an archive or notarization.
DMG_PYTHON="$ROOT_DIR/.derived-data/dmg/bin/python3"
if [[ ! -x "$DMG_PYTHON" ]]; then DMG_PYTHON=python3; fi
DMG_BUILDER="$ROOT_DIR/Scripts/dmg/build.py"
"$DMG_PYTHON" -B "$DMG_BUILDER" --check

mkdir -p "$DIST_DIR"
RUN_DIR=$(mktemp -d "$DIST_DIR/BitMatch-$VERSION.run.XXXXXXXX")
echo "Working folder: $RUN_DIR"
DERIVED_DATA_PATH="$DIST_DIR/DerivedData"
ARCHIVE_PATH="$RUN_DIR/BitMatch-$VERSION.xcarchive"
ZIP_PATH="$RUN_DIR/BitMatch-$VERSION.app.zip"
DMG_PATH="$RUN_DIR/BitMatch-$VERSION.dmg"
if [[ "$SKIP_NOTARIZE" == 1 ]]; then
  DMG_PATH="$RUN_DIR/BitMatch-$VERSION-unnotarized.dmg"
fi
CHECKSUM_PATH="$DMG_PATH.sha256"
APP_PATH="$ARCHIVE_PATH/Products/Applications/BitMatch.app"

if [[ "$SKIP_NOTARIZE" == 0 ]]; then
  xcodebuild -showBuildSettings -json -project "$PROJECT" -scheme "$SCHEME" \
    -configuration "$CONFIGURATION" -destination "generic/platform=macOS" \
    -derivedDataPath "$DERIVED_DATA_PATH" > "$RUN_DIR/settings.json"
  EXPECTED_BUILD=$(/usr/bin/python3 -B - "$RUN_DIR/settings.json" "$VERSION" <<'PY'
import json, sys
with open(sys.argv[1]) as stream:
    settings, = [item["buildSettings"] for item in json.load(stream) if item["target"] == "BitMatch"]
build = settings["CURRENT_PROJECT_VERSION"]
if settings["CONFIGURATION"] != "Release" or settings["MARKETING_VERSION"] != sys.argv[2]:
    sys.exit("The Mac Release version must match the requested version.")
if not build.isdecimal() or int(build) < 1:
    sys.exit("Invalid Mac build number.")
print(build)
PY
  )
  rm "$RUN_DIR/settings.json"
fi

echo "Building signed archive for BitMatch $VERSION"
xcodebuild archive \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration "$CONFIGURATION" \
  -destination "generic/platform=macOS" \
  -derivedDataPath "$DERIVED_DATA_PATH" \
  -archivePath "$ARCHIVE_PATH" \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) BITMATCH_OFFLOAD_PREVIEW' \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="$SIGN_IDENTITY"

if [[ "$SKIP_NOTARIZE" == 0 ]]; then
  ARCHIVED_VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_PATH/Contents/Info.plist")
  if [[ "$ARCHIVED_VERSION" != "$VERSION" ]]; then
    echo "Archive version $ARCHIVED_VERSION does not match requested version $VERSION." >&2
    exit 65
  fi
  ARCHIVED_BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP_PATH/Contents/Info.plist")
  if [[ "$ARCHIVED_BUILD" != "$EXPECTED_BUILD" ]]; then
    echo "Archive build $ARCHIVED_BUILD does not match Release build $EXPECTED_BUILD." >&2
    exit 65
  fi
  /usr/bin/python3 -B "$ROOT_DIR/Scripts/check_release_notices.py" --mac-app "$APP_PATH"
  check_release_source
  printf '%s\n' "$SOURCE_REVISION" > "$ARCHIVE_PATH/BitMatch-source-revision.txt"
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

if [[ "$SKIP_NOTARIZE" == 0 ]]; then
  codesign --display --entitlements - --xml "$APP_PATH" | /usr/bin/python3 -B -c '
import plistlib, sys
entitlements = plistlib.loads(sys.stdin.buffer.read())
if any(entitlements.get(key) for key in ("com.apple.security.get-task-allow", "get-task-allow")):
    sys.exit("Debug entitlements are forbidden in a Mac release.")
'
fi

echo "Creating notarization zip"
ditto -c -k --keepParent "$APP_PATH" "$ZIP_PATH"

if [[ "$SKIP_NOTARIZE" != "1" ]]; then
  echo "Submitting app to Apple notary service with keychain profile: $NOTARY_PROFILE"
  xcrun notarytool submit "$ZIP_PATH" --keychain-profile "$NOTARY_PROFILE" --wait

  echo "Stapling app notarization ticket"
  xcrun stapler staple "$APP_PATH"
fi

echo "Building and checking the Finder installer"
"$DMG_PYTHON" -B "$DMG_BUILDER" --app "$APP_PATH" --title "BitMatch $VERSION" --output "$DMG_PATH"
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

check_release_source
/usr/bin/python3 -B "$ROOT_DIR/Scripts/mac_release_products.py" "$RUN_DIR" "$VERSION"
if [[ ! -d "$RUN_DIR/previous" ]]; then rmdir "$RUN_DIR" || true; fi
echo
echo "Release artifact:"
echo "  $DIST_DIR/BitMatch-$VERSION.dmg"
echo "Checksum:"
cat "$DIST_DIR/BitMatch-$VERSION.dmg.sha256"
