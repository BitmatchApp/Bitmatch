#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
source "$ROOT/Scripts/harness_evidence.sh"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/bitmatch-apfs-fault.XXXXXX")
HARNESS_MARKER="$WORK/.bitmatch-harness-root"
IMAGE="$WORK/fault-volume.dmg"
MOUNT="$WORK/mount"
ATTACHED=0
touch "$HARNESS_MARKER"
mkdir "$MOUNT"
MOUNT_CANONICAL=$(cd "$MOUNT" && pwd -P)

is_fault_volume_mounted() {
  # Refuse cleanup on a failed listing. Avoid SIGPIPE from grep -q
  # terminating mount early under pipefail on machines with many volumes.
  local mounted
  mounted=$(mount) || return 0
  [[ "$mounted" == *" on $MOUNT_CANONICAL ("* ]]
}

cleanup() {
  local status=$?
  trap - EXIT INT TERM
  if [[ "$ATTACHED" == 1 ]]; then
    hdiutil detach "$MOUNT_CANONICAL" >/dev/null 2>&1 \
      || hdiutil detach -force "$MOUNT_CANONICAL" >/dev/null 2>&1 \
      || true
  fi
  if is_fault_volume_mounted; then
    echo "Fault image is still mounted; preserving harness directory: $WORK" >&2
    status=1
  elif [[ -f "$HARNESS_MARKER" ]]; then
    rm -rf "$WORK" || {
      echo "Unable to remove harness directory: $WORK" >&2
      status=1
    }
  else
    echo "Refusing to remove unmarked APFS harness directory: $WORK" >&2
    status=1
  fi
  finish_evidence "$status" || {
    echo "Unable to finalize evidence metadata: ${EVIDENCE:-unknown}; run failed" >&2
    status=1
  }
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

initialize_evidence apfs-fault

# SafetyValidator requires a 1 GB free-space buffer before copying. A 2 GB
# image keeps this focused fault test above that production preflight threshold.
hdiutil create -size 2g -fs APFS -volname BitMatchFault "$IMAGE" \
  2>&1 | tee "$EVIDENCE/setup.log"
# Mark attachment as requiring cleanup before the attach command begins. This
# closes the signal window between a successful attach and state assignment.
ATTACHED=1
hdiutil attach -nobrowse -mountpoint "$MOUNT" "$IMAGE" \
  2>&1 | tee -a "$EVIDENCE/setup.log"
touch "$MOUNT_CANONICAL/.bitmatch-disposable-fixture"

# This test lives in the engine XCTest target. A filter matching zero
# tests can exit successfully, so require the named test's pass line too.
TEST=testInaccessibleDestinationReportsFailuresWhileOtherDestinationSucceeds
RUNNER=(swift test)
if [[ "$(uname -m)" == arm64 ]]; then RUNNER=(arch -arm64 swift test); fi
BITMATCH_FAULT_VOLUME="$MOUNT_CANONICAL" "${RUNNER[@]}" \
  --package-path "$ROOT/Packages/BitMatchEngine" --build-system native --jobs 4 \
  --no-parallel --disable-swift-testing --filter "TransferFaultIntegrationTests/$TEST" \
  2>&1 | tee "$EVIDENCE/test.log"
if ! grep -Fq "TransferFaultIntegrationTests $TEST]' passed" "$EVIDENCE/test.log"; then
  echo "The APFS fault test did not run to completion." >&2
  exit 1
fi
