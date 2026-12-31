#!/usr/bin/env bash
# Inspect an unstripped single-architecture QA build. This neither builds nor signs an app.
# Run with a clean, isolated DerivedData directory per configuration to avoid stale objects.
set -euo pipefail
if [[ $# != 3 ]]; then
    echo "Usage: $0 DERIVED_DATA mac|ios preview|ordinary|lab" >&2
    exit 2
fi
case "$3" in
    lab) config=Debug ;;
    preview|ordinary) config=Release ;;
    *) echo "Unknown build variant" >&2; exit 2 ;;
esac
case "$2" in
    mac) app=BitMatch ;;
    ios) app=BitMatch-iPad; config="$config-iphoneos" ;;
    *) echo "Unknown platform" >&2; exit 2 ;;
esac
products="$1/Build/Products/$config"
objects="$1/Build/Intermediates.noindex/BitMatch.build/$config/$app.build/Objects-normal/arm64"
[[ -d "$products/$app.app" && -f "$products/BitMatchEngine.o" && -d "$objects" ]] || {
    echo "Expected an arm64 Xcode app build with unstripped object files." >&2
    exit 1
}
scratch=$(mktemp -d "${TMPDIR:-/tmp}/bitmatch-symbols.XXXXXXXX")
trap 'rm -f "$scratch/engine" "$scratch/app"; rmdir "$scratch"' EXIT
xcrun nm -j -U "$products/BitMatchEngine.o" > "$scratch/engine"
# With multiple inputs, Apple nm prints "path/File.o:" even for a file
# whose entire contents were compiled out. Match defined names only.
xcrun nm -j -U "$objects"/*.o | sed '/\.o:$/d' > "$scratch/app"
verify() {
    local target=$1 expected=$2 symbol
    shift 2
    for symbol in "$@"; do
        if grep -Fq "$symbol" "$scratch/$target"; then
            [[ $expected == present ]] || { echo "Unexpected $target symbol $symbol" >&2; exit 1; }
        else
            [[ $expected == absent ]] || { echo "Missing $target symbol $symbol" >&2; exit 1; }
        fi
    done
}
features=present
lab=absent
if [[ $3 == ordinary ]]; then features=absent; fi
if [[ $3 == lab ]]; then lab=present; fi
verify engine present DestinationWriter ClassicMHLReader
verify engine absent discoverExperimentalClassicMHL
verify app present SharedAppCoordinator
verify engine "$features" CardCoverage OffloadBuffering AdaptiveWriteWindow SourceMediaInspection reviewingSource ProductionFolderPreview
verify app "$features" ExperimentPreferences ExperimentSheet ReturningCardPanel
if [[ $2 == mac ]]; then
    verify app "$features" ProjectRetryReview
else
    verify app absent ProjectRetryReview
fi
verify engine "$features" RelayTicket IndependentWriters PartialCheckpoint
verify engine "$lab" readAheadLab experimentalWindow InterruptedCopyTrial inspectHandoff
echo "Checked $2 $3 app and engine symbols ($config)."
