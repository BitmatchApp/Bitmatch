#!/usr/bin/env python3
"""Run the opt-in Mac station and mobile UI walkthrough against disposable footage."""
import argparse
import hashlib
import json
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


def simulator_destination(value):
    # This runner uses the ordinary app identifier. A physical device must
    # go through the isolated CartTest targets and the signed-plan checks.
    fields = [part.partition("=") for part in value.split(",")]
    platforms = [item.strip() for key, _, item in fields if key.strip().lower() == "platform"]
    devices = [item.strip() for key, _, item in fields if key.strip().lower() in ("name", "id")]
    if platforms != ["iOS Simulator"] or len(devices) != 1 or not devices[0]:
        raise argparse.ArgumentTypeError(
            "Specify platform=iOS Simulator and a simulator name or ID. For a physical device use test-physical-cart.py.")
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--destination", required=True, type=simulator_destination,
                        help="An iOS Simulator destination with no paired Mac in BitMatch")
    parser.add_argument("--jobs", type=int, help="Limit concurrent Xcode build tasks on a shared Mac")
    start = parser.add_mutually_exclusive_group()
    start.add_argument("--drop-start-reply", action="store_true",
                       help="Lose the Mac's first Start reply and check the controller's review step")
    start.add_argument("--change-start-plan", action="store_true",
                       help="Change the Mac setup while Start is in flight and require a fresh tap")
    receiver = parser.add_mutually_exclusive_group()
    receiver.add_argument("--parashoot", action="store_true",
                          help="Check a single simulated ParaShoot request after the Mac verifies the card")
    receiver.add_argument("--parashoot-timeout", action="store_true",
                          help="Stall the simulated receiver and check the no-delivery message after reconnect")
    args = parser.parse_args()
    if args.jobs is not None and args.jobs < 1:
        parser.error("--jobs must be positive")
    root = Path(__file__).resolve().parents[1]
    cache_key = hashlib.sha256(str(root).encode()).hexdigest()[:16]
    derived = Path(os.environ.get("DERIVED_DATA_ROOT", f"/private/tmp/bitmatch-local-tests-{os.getuid()}/{cache_key}"))

    def command(scheme, cache, destination, action, test):
        sdk = ["-sdk", "iphonesimulator"] if scheme == "BitMatch-iPad" else []
        jobs = ["-jobs", str(args.jobs)] if args.jobs else []
        return ["xcodebuild", *jobs, *sdk, "-project", str(root / "BitMatch.xcodeproj"), "-scheme", scheme,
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
        clean = {key: value for key, value in os.environ.items() if not key.startswith("TEST_RUNNER_BITMATCH_")}
        handoff = "timeout" if args.parashoot_timeout else ("1" if args.parashoot else "0")
        env = dict(clean, TEST_RUNNER_BITMATCH_REMOTE_UI_INVITATION_FILE=str(invitation),
                   TEST_RUNNER_BITMATCH_REMOTE_UI_CHANGE_PLAN="1" if args.change_start_plan else "0",
                   TEST_RUNNER_BITMATCH_REMOTE_UI_PARASHOOT=handoff,
                   TEST_RUNNER_BITMATCH_REMOTE_UI_DROP_START_REPLY="1" if args.drop_start_reply else "0")
        results = {side: Path(directory) / (side + ".xcresult") for side in ("Mac", "Simulator")}
        host_run = command(*host, "test-without-building", host_test)
        mobile_run = command(*mobile, "test-without-building", mobile_test)
        station = subprocess.Popen(host_run + ["-resultBundlePath", str(results["Mac"])], env=env)
        try:
            run_controller(mobile_run + ["-resultBundlePath", str(results["Simulator"])], env, station)
            if station.wait(timeout=60) != 0:
                raise RuntimeError("Mac transfer verification failed.")
        finally:
            stop(station)

        # Both opt-in tests can skip without a nonzero xcodebuild exit.
        # Check the actual results before discarding these private bundles.
        for side, bundle in results.items():
            summary = json.loads(subprocess.check_output([
                "xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(bundle)]))
            if summary["result"] != "Passed" or summary["passedTests"] != 1 or summary["totalTestCount"] != 1:
                raise RuntimeError(side + " did not execute exactly one passing test")
        print("One walkthrough passed on each of Mac and Simulator.")


if __name__ == "__main__":
    main()
