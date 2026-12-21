#!/usr/bin/env bash
# Opt-in macOS gate. Uses new disposable images only. No caller-supplied
# device or mount path. Preserve logs and let SwiftPM reuse its build cache.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
source "$ROOT/Scripts/harness_evidence.sh"
initialize_evidence experimental-offload
trap 'finish_evidence "$?"' EXIT
package="$ROOT/Packages/BitMatchEngine"
cache="${BITMATCH_TRIAL_BUILD:-$package/.build/offload-lab}"
args=(--package-path "$package" --scratch-path "$cache" --build-system native --jobs 1
      --disable-automatic-resolution -Xswiftc -j1 -Xswiftc -gnone -Xswiftc -DBITMATCH_EXPERIMENTAL_DIT)
filter='SchedulerTests|FanOutTests|ReconnectPublicationTests|DirectFinalPublicationTests|InterruptedCopyTrialTests|TransferSimulationTests|PreparedJournalResourceTests|CardCoverageTests|ReconnectIdentityTests|ASCMHLGeneratorTests|MixedVolumeCopyTests|TransferPipelineTests|SourceFaultLineageTests'
BITMATCH_RECONNECT_IMAGES=1 xcrun swift test "${args[@]}" --no-parallel --filter "$filter" 2>&1 | tee "$EVIDENCE/debug.log"
python3 - "$EVIDENCE/debug.log" <<'PY'
from pathlib import Path
import re
import sys
log = Path(sys.argv[1]).read_text()
for test in ('testThreeFilesystemsAndOneLostBackup',
             'testDisconnectThenRelaunchKeepsOldBytesAndRequiresAFreshFolder',
             'testCancelAfterPrefixThenRecoverIntoAFreshAttempt',
             'testRestartAndBothRecoveryPlansMatchOriginalAcrossUnalignedBoundary'):
    if not re.search(rf"Test Case .*{test}\]' passed", log):
        raise SystemExit('Missing passing XCTest ' + test)
for test in ('applicationRoutingVerifiesBothBackups',
             'cascadeWaitsForPrimaryProof',
             'journalRecoveryUsesOnlyReviewedFreshFolders',
             'cascadeFallsBackWhenPipeliningIsDisabled',
             'relayRequiresKnownLocalPublication',
             'missingPrimaryProofStopsEveryLaneForOnlyThatFile',
             'relayKeepsCompanionsOnCardAndVerifiesEveryCopy',
             'verifiedPrimaryFeedsEveryOtherBackup',
             'fastLaneAdvancesToBoundWhileOneWriterIsStalled',
             'cancellationDrainsInflightWriterAndRetainsDriveFailure',
             'everyQueuedWriterFailsWithoutPublication',
             'independentQueuesRejectCompetingPolicies',
             'fullWriterIsRetiredAndSiblingsFinish',
             'resumeAfterTwoInterruptionsPreservesBothPrefixes',
             'invalidRecoveryConfigurationNeverWrites',
             'interruptedPrefixRequiresLiveProof',
             'invalidDonorCannotFillDirectFinalFiles',
             'corruptOrReplacedDonorNeverPublishesDownstream',
             'cardMakesProgressWhenEveryDonorStalls',
             'cancelWithEveryCopyPermitOccupied',
             'cancellationInPrefetch',
             'lateCollisionOnLastLaneCannotRewriteSiblingResult',
             'cancellingTheTaskDuringAWindowStopsBothLanesAfterOneWrite',
             'cancellationInsideWindowDrainsWritersAndPreservesIncompleteMarkers',
             'adaptiveDrivesPreserveOrderAndDrainFailedLanes',
             'devicePolicyRequiresStandardFanOutAndBoundsPayload',
             'bufferedRunReadsOnceAndNeverPromotesFailures',
             'cancellationDoesNotDiscardAConcurrentDriveErrorOrLeaveTemps',
             'windowTracksMeasuredSkewButNeverExceedsItsMemoryLimit'):
    if not re.search(rf'Test {test}\(.*\).*passed', log):
        raise SystemExit('Missing passing Swift test ' + test)
for run in ('ordinary', 'window', 'drop', 'cascade', 'cascadeExFAT', 'cascadeFAT32', 'queuedDrop', 'resume'):
    if f'MIXED_VOLUME {run} source payload ' not in log:
        raise SystemExit('Missing filesystem scenario ' + run)
PY

# Positive control. Prove the local nm and pattern can see each definition
# in the corresponding flagged build before trusting a negative result.
scan() {
    xcrun nm -U "$1"/BitMatchEngine.build/*.o | awk '/ [A-Za-z] _/ && /DestinationWriter|AdaptiveWriteWindow|OffloadBuffering|InterruptedCopyTrial|inspectHandoff|experimentalWindow|RelayTicket|readAheadLab|useVerifiedRelay|IndependentWriters|PartialCheckpoint/ {print $NF}'
}
debug_bin=$(xcrun swift build "${args[@]}" --show-bin-path)
scan "$debug_bin" > "$EVIDENCE/debug-symbols.txt"
for name in DestinationWriter AdaptiveWriteWindow OffloadBuffering InterruptedCopyTrial inspectHandoff experimentalWindow RelayTicket readAheadLab useVerifiedRelay IndependentWriters PartialCheckpoint; do
    grep -q "$name" "$EVIDENCE/debug-symbols.txt" || { echo "Missing Debug control $name" >&2; exit 1; }
done

# Deliberately define the experiment flag without DEBUG. Keep optimizations
# off for a fast symbol-level guard. This is not a signed release build.
xcrun swift build "${args[@]}" -c release -Xswiftc -Onone --target BitMatchEngine 2>&1 | tee "$EVIDENCE/guard.log"
bin=$(xcrun swift build "${args[@]}" -c release -Xswiftc -Onone --show-bin-path)
scan "$bin" > "$EVIDENCE/symbols.txt"
grep -q DestinationWriter "$EVIDENCE/symbols.txt" || { echo 'No writer symbols found' >&2; exit 1; }
if grep -E 'AdaptiveWriteWindow|OffloadBuffering|InterruptedCopyTrial|inspectHandoff|experimentalWindow|RelayTicket|readAheadLab|useVerifiedRelay|IndependentWriters|PartialCheckpoint' "$EVIDENCE/symbols.txt"; then
    echo 'Experimental code visible without DEBUG' >&2
    exit 1
fi
echo 'Experimental cases passed. Non-Debug engine symbol check passed.'
