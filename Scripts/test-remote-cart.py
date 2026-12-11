#!/usr/bin/env python3
"""Run the opt-in Mac station and mobile UI walkthrough against disposable footage."""
import argparse
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import time


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=15)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def run_controller(command, env, station):
    """A failed station cannot finish a walkthrough. Do not leave the UI runner waiting."""
    client = subprocess.Popen(command, env=env)
    try:
        deadline = time.monotonic() + 300
        while client.poll() is None:
            if station.poll() not in (None, 0):
                raise RuntimeError("Mac station stopped before the controller finished. Check the station test log.")
            if time.monotonic() >= deadline:
                raise RuntimeError("Controller walkthrough timed out.")
            time.sleep(0.25)
        if client.returncode:
            raise subprocess.CalledProcessError(client.returncode, command)
    finally:
        stop(client)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--destination", required=True, help="An iOS Simulator destination with no paired Mac in BitMatch")
    parser.add_argument("--drop-start-reply", action="store_true",
                        help="Lose the Mac's first Start reply and check the controller's review step")
    parser.add_argument("--parashoot", action="store_true",
                        help="Check a single simulated ParaShoot request after the Mac verifies the card")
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
    # The two test processes exchange a readiness marker and an invitation
    # only in this private directory. No code is passed on the command line.
    with tempfile.TemporaryDirectory(prefix="bitmatch-cart-") as directory:
        invitation = Path(directory) / "invitation"
        env = dict(os.environ, TEST_RUNNER_BITMATCH_REMOTE_UI_INVITATION_FILE=str(invitation),
                   TEST_RUNNER_BITMATCH_REMOTE_UI_PARASHOOT="1" if args.parashoot else "0",
                   TEST_RUNNER_BITMATCH_REMOTE_UI_DROP_START_REPLY="1" if args.drop_start_reply else "0")
        station = subprocess.Popen(command(*host, "test-without-building", host_test), env=env)
        try:
            run_controller(command(*mobile, "test-without-building", mobile_test), env, station)
            if station.wait(timeout=60) != 0:
                raise RuntimeError("Mac transfer verification failed.")
        finally:
            stop(station)


if __name__ == "__main__":
    main()
