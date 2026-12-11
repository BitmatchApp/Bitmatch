#!/usr/bin/env python3
"""Run the opt-in Mac station and mobile UI walkthrough against disposable footage."""
import argparse
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--destination", required=True, help="An iOS Simulator destination with no paired Mac in BitMatch")
    parser.add_argument("--drop-start-reply", action="store_true",
                        help="Lose the Mac's first Start reply and check the controller's review step")
    args = parser.parse_args()
    if not args.destination.startswith("platform=iOS Simulator,"):
        parser.error("Select an iOS simulator.")
    root = Path(__file__).resolve().parents[1]
    cache_key = hashlib.sha256(str(root).encode()).hexdigest()[:16]
    derived = Path(os.environ.get("DERIVED_DATA_ROOT", f"/private/tmp/bitmatch-local-tests-{os.getuid()}/{cache_key}"))

    def command(scheme, cache, destination, action, test):
        return ["xcodebuild", "-project", str(root / "BitMatch.xcodeproj"), "-scheme", scheme,
                "-derivedDataPath", str(derived / cache), "-destination", destination,
                "-parallel-testing-enabled", "NO", "CODE_SIGNING_ALLOWED=" + ("YES" if scheme == "BitMatch-iPad" else "NO"), action, "-only-testing:" + test]

    host = ("BitMatch", "mac-test", "platform=macOS,arch=arm64")
    mobile = ("BitMatch-iPad", "ipad-test", args.destination)
    host_test = "BitMatchTests/RemoteNetworkTests/testStationForMobileWalkthrough"
    mobile_test = "BitMatch-iPadUITests/BitMatch_iPadUITests/testPairedMacCopy"
    for target, test in [(host, host_test), (mobile, mobile_test)]:
        subprocess.run(command(*target, "build-for-testing", test), check=True)
    with tempfile.TemporaryDirectory(prefix="bitmatch-cart-") as directory:
        invitation = Path(directory) / "invitation"
        env = dict(os.environ, TEST_RUNNER_BITMATCH_REMOTE_UI_INVITATION_FILE=str(invitation),
                   TEST_RUNNER_BITMATCH_REMOTE_UI_DROP_START_REPLY="1" if args.drop_start_reply else "0")
        station = subprocess.Popen(command(*host, "test-without-building", host_test), env=env)
        try:
            deadline = time.monotonic() + 60
            while not invitation.exists():
                if station.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError("The fixture station did not open pairing.")
                time.sleep(0.1)
            client_env = dict(os.environ, TEST_RUNNER_BITMATCH_REMOTE_UI_INVITATION=invitation.read_text(),
                              TEST_RUNNER_BITMATCH_REMOTE_UI_DROP_START_REPLY=env["TEST_RUNNER_BITMATCH_REMOTE_UI_DROP_START_REPLY"])
            subprocess.run(command(*mobile, "test-without-building", mobile_test), env=client_env, check=True)
            if station.wait(timeout=60) != 0:
                raise RuntimeError("Mac transfer verification failed.")
        finally:
            if station.poll() is None:
                station.terminate()
                station.wait(timeout=30)


if __name__ == "__main__":
    main()
