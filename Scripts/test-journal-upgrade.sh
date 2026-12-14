#!/usr/bin/env bash
# Exercise the production journal codecs in separate processes. No real cards,
# user History, signed apps or previously stored security bookmarks are used.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
released=004d50fee1136b7184c6c0fbaf19ad50554cf8f0 # v0.3.1
candidate=$(git -C "$root" rev-parse HEAD)
work=$(mktemp -d /private/tmp/bitmatch-journal-upgrade.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/fixture"

run_probe() {
    local mode=$1 revision=$2
    local dir="$work/$mode"
    echo "$mode with $revision"
    mkdir -p "$dir/Sources/JournalProbe"
    git -C "$root" archive "$revision" Packages/BitMatchEngine | tar -xf - -C "$dir"
    cp "$root/Scripts/journal-upgrade.swift" "$dir/Sources/JournalProbe/main.swift"
    cat > "$dir/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "JournalProbe", platforms: [.macOS(.v15)],
    dependencies: [.package(path: "Packages/BitMatchEngine")],
    targets: [.executableTarget(name: "JournalProbe", dependencies: ["BitMatchEngine"])]
)
SWIFT
    swift build --package-path "$dir" --jobs 1 --product JournalProbe
    local probe="$dir/.build/debug/JournalProbe"
    # Ad-hoc executables built from different sources can have distinct
    # designated requirements. Only test actual access with a stable identity.
    if [[ -n "${JOURNAL_PROBE_IDENTITY:-}" ]]; then
        codesign --force --timestamp=none --identifier BitMatchApp.BitMatch.JournalProbe \
            --sign "$JOURNAL_PROBE_IDENTITY" "$probe"
        codesign --verify --strict "$probe"
    fi
    "$probe" "$mode" "$work/fixture"
    if [[ "$mode" == read ]]; then
        # The journal holds an exclusive file lock. Let it close
        # before validating that interruption recovery persisted.
        "$probe" reopen "$work/fixture"
    fi
}

run_probe write "$released"
run_probe read "$candidate"
