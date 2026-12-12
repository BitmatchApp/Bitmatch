#!/usr/bin/env bash
# Build one committed revision for the two ends of test-physical-cart.py.
set -euo pipefail
: "${DEVELOPMENT_TEAM:?Set DEVELOPMENT_TEAM to a team with a local development profile}"
root=$(cd "$(dirname "$0")/.." && pwd)
revision=$(git -C "$root" rev-parse HEAD)
work=$(mktemp -d /private/tmp/bitmatch-physical.XXXXXXXX)
echo "Preparing $revision in $work"
mkdir "$work/project"
git -C "$root" archive "$revision" | tar -x -C "$work/project"
cd "$work/project"
# Change only the disposable copy. Never sign or install the TestFlight ID.
sed -i '' -e 's/BitMatchApp\.BitMatch/BitMatchApp.BitMatch.CartTest/g' \
    -e 's/BitMatchiOS\.BitMatch-iPad/BitMatchiOS.BitMatch-iPad.CartTest/g' \
    -e 's/INFOPLIST_KEY_CFBundleDisplayName = BitMatch;/INFOPLIST_KEY_CFBundleDisplayName = "BitMatch Cart Test";/g' \
    BitMatch.xcodeproj/project.pbxproj
options=(-project BitMatch.xcodeproj -configuration Debug -jobs 2 -disableAutomaticPackageResolution
    -parallel-testing-enabled NO -clonedSourcePackagesDirPath "$work/packages")
xcodebuild "${options[@]}" -scheme BitMatch -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$work/mac" CODE_SIGNING_ALLOWED=NO build-for-testing
xcodebuild "${options[@]}" -scheme BitMatch-iPad -destination 'generic/platform=iOS' \
    -derivedDataPath "$work/mobile" DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" build-for-testing
echo "Cart build directory: $work"
