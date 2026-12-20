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

clean_revision() {
    local status revision
    if ! status=$(git -C "$ROOT" status --porcelain) || ! revision=$(git -C "$ROOT" rev-parse --verify HEAD) || [[ -z "$revision" ]]; then
        echo "error: cannot verify the current Git checkout" >&2
        return 3
    fi
    if [[ -n "$status" ]]; then
        echo "error: the working tree has uncommitted changes. A release build must match a commit." >&2
        return 3
    fi
    printf '%s\n' "$revision"
}

REVISION=$(clean_revision)
/usr/bin/python3 -B "$ROOT/Scripts/check_release_notices.py" --sources ios
# A dry run and an upload must never share instructions or products.
# Keep the last archive, its symbols and any previous export intact.
mkdir -p "$BUILD_DIR"
RUN_DIR=$(mktemp -d "$BUILD_DIR/BitMatch-iOS.XXXXXXXX")
ARCHIVE_PATH="$RUN_DIR/BitMatch-iOS.xcarchive"
EXPORT_DIR="$RUN_DIR/export"
echo "==> Release folder: $RUN_DIR"
SETTINGS=(DEVELOPMENT_TEAM="$TEAM_ID" 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) BITMATCH_OFFLOAD_PREVIEW')
[[ -n "${BUILD_NUMBER:-}" ]] && SETTINGS+=(CURRENT_PROJECT_VERSION="$BUILD_NUMBER")

echo "==> Archiving BitMatch-iPad ($REVISION)"
xcodebuild archive -project "$ROOT/BitMatch.xcodeproj" -scheme BitMatch-iPad -configuration Release \
    -destination 'generic/platform=iOS' -archivePath "$ARCHIVE_PATH" \
    -derivedDataPath "$RUN_DIR/DerivedData" "${AUTH[@]}" "${SETTINGS[@]}" > "$RUN_DIR/archive.log" 2>&1 \
    || { grep -E "error:" "$RUN_DIR/archive.log" | head -20 >&2 || true; echo "error: archive failed; log: $RUN_DIR/archive.log" >&2; exit 4; }

APP="$ARCHIVE_PATH/Products/Applications/BitMatch-iPad.app"
/usr/bin/python3 -B "$ROOT/Scripts/check_ios_release.py" "$APP"
/usr/bin/python3 -B "$ROOT/Scripts/check_release_notices.py" --ios-app "$APP"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Info.plist")
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")

if [[ -n "${BUILD_NUMBER:-}" && "$BUILD" != "$BUILD_NUMBER" ]]; then
    echo "error: requested build $BUILD_NUMBER but the archive contains build $BUILD" >&2
    exit 4
fi

DESTINATION=upload
[[ "$DRY_RUN" -eq 1 ]] && DESTINATION=export
/usr/bin/python3 -B - "$RUN_DIR/ExportOptions.plist" "$DESTINATION" "$TEAM_ID" "$BUNDLE_ID" "$STORE_PROFILE" <<'OPTIONS'
import plistlib
import sys

path, destination, team, bundle, profile = sys.argv[1:]
with open(path, "xb") as output:
    plistlib.dump({
        "method": "app-store-connect",
        "destination": destination,
        "teamID": team,
        "signingStyle": "manual",
        "signingCertificate": "Apple Distribution",
        "provisioningProfiles": {bundle: profile},
        "manageAppVersionAndBuildNumber": False,
    }, output)
OPTIONS

CURRENT_REVISION=$(clean_revision)
if [[ "$CURRENT_REVISION" != "$REVISION" ]]; then
    echo "error: the checkout changed during archiving. Review $RUN_DIR before retrying." >&2
    exit 3
fi

echo "==> $DESTINATION $BUNDLE_ID $VERSION ($BUILD)"
xcodebuild -exportArchive -archivePath "$ARCHIVE_PATH" -exportOptionsPlist "$RUN_DIR/ExportOptions.plist" \
    -exportPath "$EXPORT_DIR" "${AUTH[@]}" > "$RUN_DIR/export.log" 2>&1 \
    || { grep -E "error|Error" "$RUN_DIR/export.log" | head -20 >&2 || true; echo "error: $DESTINATION failed; log: $RUN_DIR/export.log" >&2; exit 5; }

if [[ "$DRY_RUN" -eq 1 ]]; then
    /usr/bin/python3 -B "$ROOT/Scripts/check_ios_release.py" "$APP" --export-dir "$EXPORT_DIR"
    /usr/bin/python3 -B "$ROOT/Scripts/check_release_notices.py" --ipa "$EXPORT_DIR"/*.ipa
    echo "==> Dry run complete. Local IPA in $EXPORT_DIR (not uploaded)"
else
    echo "==> Uploaded $VERSION ($BUILD). TestFlight processing usually takes 5 to 30 minutes."
fi
