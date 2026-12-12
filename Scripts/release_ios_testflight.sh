#!/usr/bin/env bash
# Archives the iPhone/iPad app and uploads it to App Store Connect for
# TestFlight. `--dry-run` signs and exports the .ipa without uploading.
#
# Credentials: an App Store Connect API key. Put these in
# ~/.bitmatch-release.env (never in the repository):
#   export BITMATCH_ASC_KEY_ID=...
#   export BITMATCH_ASC_ISSUER_ID=...
#   export BITMATCH_ASC_KEY_PATH=...   # optional; default ~/.private_keys/AuthKey_<id>.p8
#
# The app record must already exist in App Store Connect for an upload.
# BUILD_NUMBER overrides the project's build number; App Store Connect
# refuses a build number it has already seen for the same version.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != "--dry-run" ) ]]; then
    echo "Usage: Scripts/release_ios_testflight.sh [--dry-run]" >&2
    exit 64
fi
readonly DRY_RUN=$#
TEAM_ID=${DEVELOPMENT_TEAM:-AUJW7AGG26}
# The API key in use cannot cloud-sign, so the export signs with the local
# Apple Distribution certificate and this App Store profile (created in the
# developer portal for the app's bundle ID; it expires with the certificate).
STORE_PROFILE=${BITMATCH_IOS_STORE_PROFILE:-"BitMatch iOS App Store 2026-12"}
BUILD_DIR=${BUILD_DIR:-"/private/tmp/bitmatch-ios-release-$(id -u)"}
ARCHIVE_PATH="$BUILD_DIR/BitMatch-iOS.xcarchive"
EXPORT_DIR="$BUILD_DIR/export"

# shellcheck disable=SC1091
[[ -f "$HOME/.bitmatch-release.env" ]] && . "$HOME/.bitmatch-release.env"
KEY_ID=${BITMATCH_ASC_KEY_ID:-}
ISSUER_ID=${BITMATCH_ASC_ISSUER_ID:-}
KEY_PATH=${BITMATCH_ASC_KEY_PATH:-"$HOME/.private_keys/AuthKey_${KEY_ID}.p8"}
if [[ -z "$KEY_ID" || -z "$ISSUER_ID" || ! -f "$KEY_PATH" ]]; then
    echo "error: set BITMATCH_ASC_KEY_ID and BITMATCH_ASC_ISSUER_ID in ~/.bitmatch-release.env (key file: $KEY_PATH)" >&2
    exit 2
fi
AUTH=(-allowProvisioningUpdates -authenticationKeyPath "$KEY_PATH"
      -authenticationKeyID "$KEY_ID" -authenticationKeyIssuerID "$ISSUER_ID")

if ! STATUS=$(git -C "$ROOT" status --porcelain) || ! REVISION=$(git -C "$ROOT" rev-parse --short HEAD) || [[ -z "$REVISION" ]]; then
    echo "error: cannot verify the current Git checkout" >&2
    exit 3
fi
if [[ -n "$STATUS" ]]; then
    echo "error: the working tree has uncommitted changes; a release build must match a commit" >&2
    exit 3
fi

rm -rf "$ARCHIVE_PATH" "$EXPORT_DIR"
mkdir -p "$BUILD_DIR"
SETTINGS=(DEVELOPMENT_TEAM="$TEAM_ID")
[[ -n "${BUILD_NUMBER:-}" ]] && SETTINGS+=(CURRENT_PROJECT_VERSION="$BUILD_NUMBER")

echo "==> Archiving BitMatch-iPad ($REVISION)"
xcodebuild archive -project "$ROOT/BitMatch.xcodeproj" -scheme BitMatch-iPad -configuration Release \
    -destination 'generic/platform=iOS' -archivePath "$ARCHIVE_PATH" \
    -derivedDataPath "$BUILD_DIR/DerivedData" "${AUTH[@]}" "${SETTINGS[@]}" > "$BUILD_DIR/archive.log" 2>&1 \
    || { grep -E "error:" "$BUILD_DIR/archive.log" | head -20 >&2; echo "error: archive failed; log: $BUILD_DIR/archive.log" >&2; exit 4; }

APP="$ARCHIVE_PATH/Products/Applications/BitMatch-iPad.app"
/usr/bin/python3 -B "$ROOT/Scripts/check_ios_release.py" "$APP"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Info.plist")
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")

DESTINATION=upload
[[ "$DRY_RUN" -eq 1 ]] && DESTINATION=export
cat > "$BUILD_DIR/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>method</key><string>app-store-connect</string>
    <key>destination</key><string>${DESTINATION}</string>
    <key>teamID</key><string>${TEAM_ID}</string>
    <key>signingStyle</key><string>manual</string>
    <key>signingCertificate</key><string>Apple Distribution</string>
    <key>provisioningProfiles</key><dict>
        <key>${BUNDLE_ID}</key><string>${STORE_PROFILE}</string>
    </dict>
    <key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST

echo "==> $DESTINATION $BUNDLE_ID $VERSION ($BUILD)"
xcodebuild -exportArchive -archivePath "$ARCHIVE_PATH" -exportOptionsPlist "$BUILD_DIR/ExportOptions.plist" \
    -exportPath "$EXPORT_DIR" "${AUTH[@]}" > "$BUILD_DIR/export.log" 2>&1 \
    || { grep -E "error|Error" "$BUILD_DIR/export.log" | head -20 >&2; echo "error: $DESTINATION failed; log: $BUILD_DIR/export.log" >&2; exit 5; }

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "==> Dry run complete: signed .ipa in $EXPORT_DIR (not uploaded)"
else
    echo "==> Uploaded $VERSION ($BUILD). TestFlight processing usually takes 5 to 30 minutes."
fi
