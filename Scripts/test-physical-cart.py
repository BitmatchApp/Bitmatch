#!/usr/bin/env python3
"""Run BitMatch's isolated hardware checks with Xcode and disposable Mac footage."""
import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import socket
import subprocess
import tempfile
import time
import uuid
from xml.parsers.expat import ExpatError


APP = "BitMatchiOS.BitMatch-iPad.CartTest"


def read_metadata(path):
    try:
        data = plistlib.loads(path.read_bytes())
    except (ValueError, plistlib.InvalidFileException, ExpatError) as error:
        raise ValueError(f"Unreadable cart test metadata in {path.name}") from error
    if not isinstance(data, dict):
        raise ValueError(f"Expected a dictionary in {path.name}")
    return data


def verify_build(plan, *, mac=False):
    """Validate the host, UI runner and embedded tests built by build-physical-cart.sh."""
    plan = plan.resolve(strict=True)
    data = read_metadata(plan)
    configs = data.get("TestConfigurations")
    if not isinstance(configs, list) or len(configs) != 1 or not isinstance(configs[0], dict):
        raise ValueError("Expected one cart test configuration")
    targets = configs[0].get("TestTargets")
    if not isinstance(targets, list) or len(targets) != 2 or not all(isinstance(t, dict) for t in targets):
        raise ValueError("Expected one unit and one UI test target")
    platform = "macosx" if mac else "iphoneos"
    product = "BitMatch" if mac else "BitMatch-iPad"
    app_id = "BitMatchApp.BitMatch.CartTest" if mac else APP
    prefix = "__TESTROOT__/Debug/" if mac else "__TESTROOT__/Debug-iphoneos/"
    contents = "Contents/" if mac else ""
    app = prefix + product + ".app"
    runner = prefix + product + "UITests-Runner.app"
    required = {product + "Tests": app, product + "UITests": runner}
    if (not all(isinstance(t.get("BlueprintName"), str) for t in targets)
            or {t["BlueprintName"] for t in targets} != set(required)):
        raise ValueError(f"Expected the {product} cart tests")
    bundles = {app: app_id, runner: app_id + "UITests.xctrunner"}
    for target in targets:
        name = target["BlueprintName"]
        host = required[name]
        ui = host == runner
        unit = host == app
        plugin = contents + "PlugIns/" + name + ".xctest"
        bundles[host + "/" + plugin] = app_id + ("UITests" if ui else "Tests")
        if (target.get("TestHostPath") != host or target.get("TestHostBundleIdentifier") != bundles[host]
                or target.get("TestBundlePath") != "__TESTHOST__/" + plugin
                or target.get("UITargetAppPath") != (app if ui else None)
                or target.get("UITargetAppBundleIdentifier") not in ((None, app_id) if ui else (None,))
                or target.get("UseDestinationArtifacts", False) is not False
                or target.get("IsUITestBundle", False) is not ui
                or target.get("IsXCTRunnerHostedTestBundle", False) is not ui
                or target.get("IsAppHostedTestBundle", False) is not unit):
            raise ValueError(f"{name} must run only against the isolated Cart Test build")
    for target in targets:
        dependencies = target.get("DependentProductPaths", [])
        if not isinstance(dependencies, list) or any(
                not isinstance(path, str) or path not in bundles for path in dependencies):
            raise ValueError(f"Unexpected {product} test dependency. Check both Cart Test products.")
    for path, identifier in bundles.items():
        info = plan.parent / path.removeprefix("__TESTROOT__/") / contents / "Info.plist"
        if info.resolve() != info:
            raise ValueError(f"{product} test product points outside the expected build path")
        values = read_metadata(info)
        if (values.get("CFBundleIdentifier") != identifier or values.get("DTPlatformName") != platform
                or values.get("CFBundlePackageType") != ("APPL" if path.endswith(".app") else "BNDL")):
            raise ValueError(f"Unexpected {product} test bundle. Stopping before installation.")


def build_revision(plan):
    marker = plan.parent / "BitMatchCartRevision"
    if marker.is_symlink():
        raise ValueError("Expected a regular Cart Test revision file")
    try:
        revision = marker.read_text(encoding="ascii").strip()
    except FileNotFoundError:
        return None  # Older Cart Test builds did not record their revision.
    if not re.fullmatch("[0-9a-f]{40}", revision):
        raise ValueError("Invalid Cart Test revision. Rebuild both ends together.")
    return revision


def usb_interfaces():
    # Only send the test the names of active interfaces macOS identifies
    # as USB Ethernet. Never persist addresses, peers or device identifiers.
    output = subprocess.check_output(["ifconfig", "-va"], text=True)
    names = []
    for block in re.split(r"\n(?=\S)", output):
        if "type: USB Ethernet" in block and "status: active" in block:
            names.append(block.split(":", 1)[0])
    if not names:
        raise RuntimeError("No active USB Ethernet path. Check the data cable and device trust.")
    return ",".join(names)


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=12)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


UI_CASES = ("walkthrough", "lost-reply", "changed-plan", "parashoot-timeout")


def walkthrough_environment(case):
    if case not in UI_CASES:
        raise ValueError("Expected a paired UI walkthrough")
    # The station injects its in-memory receiver for both of these values.
    return {
        "TEST_RUNNER_BITMATCH_REMOTE_UI_PARASHOOT": "timeout" if case == "parashoot-timeout" else "1",
        "TEST_RUNNER_BITMATCH_REMOTE_UI_DROP_START_REPLY": "1" if case == "lost-reply" else "0",
        "TEST_RUNNER_BITMATCH_REMOTE_UI_CHANGE_PLAN": "1" if case == "changed-plan" else "0",
    }


# Fixed selectors keep the on-device check independent of UI automation.
# In particular, do not run the phone-only portrait test on an iPad.
APP_VIEW_TESTS = (
    "HistoryMemoryAppProbeTests/testActualHistoryMemoryAppProbe",
    "WorkflowSnapshotTests/testCaptureCartAndBackupTools",
    "WorkflowSnapshotTests/testCaptureSettingsSheetAppearance",
    "WorkflowSnapshotTests/testCapturePhoneAndIPadWorkflowSnapshots",
    "WorkflowSnapshotTests/testCaptureReadableTransferProgress",
    "WorkflowSnapshotTests/testCaptureExpandedReceipt",
    "WorkflowSnapshotTests/testCaptureInterruptedReceipt",
    "WorkflowSnapshotTests/testCaptureVerifiedSelectedFilesWithoutMetadataWarnings",
    "WorkflowSnapshotTests/testForegroundWithdrawsTheVerdictWhenOneBackupChanges",
    "WorkflowSnapshotTests/testCaptureReconnectRetry",
    "WorkflowSnapshotTests/testCaptureMobileNavigation",
    "WorkflowSnapshotTests/testCaptureViewportTransferActions",
    "WorkflowSnapshotTests/testCaptureAccessibleSourceNames",
    "WorkflowSnapshotTests/testCaptureLargeTextAndKeyboardSafeArea",
    "WorkflowSnapshotTests/testCaptureStagedSetupStorageNote",
)


def require_passes(root, side, count):
    summary = json.loads(subprocess.check_output([
        "xcrun", "xcresulttool", "get", "test-results", "summary",
        "--path", str(root / (side + ".xcresult"))]))
    if (summary["result"] != "Passed" or summary["passedTests"] != count
            or summary["totalTestCount"] != count):
        raise RuntimeError(f"{side} did not execute exactly {count} passing tests")


def run_app_views(args, root, env):
    env.update(TEST_RUNNER_BITMATCH_HISTORY_IOS_PROBE="1",
               TEST_RUNNER_BITMATCH_HISTORY_ATTEMPTS="100",
               TEST_RUNNER_BITMATCH_CAPTURE_WORKFLOW_SNAPSHOTS="1")
    command = ["xcodebuild", "test-without-building", "-xctestrun", str(args.mobile_run),
               "-destination", "platform=iOS,id=" + args.device, "-parallel-testing-enabled", "NO",
               "-resultBundlePath", str(root / "Device.xcresult")]
    command.extend("-only-testing:BitMatch-iPadTests/" + name for name in APP_VIEW_TESTS)
    log = root / "Device.log"
    with log.open("w") as stream:
        process = subprocess.Popen(command, env=env, stdout=stream, stderr=subprocess.STDOUT)
        try:
            if process.wait(timeout=240):
                raise RuntimeError("Device view check failed. See the private Device.log.")
        except subprocess.TimeoutExpired:
            raise RuntimeError("Device view check timed out") from None
        finally:
            stop(process)
    require_passes(root, "Device", len(APP_VIEW_TESTS))
    prefix = "HISTORY_IOS_APP_PROBE "
    receipts = [json.loads(line[len(prefix):]) for line in log.read_text(errors="replace").splitlines()
                if line.startswith(prefix)]
    if len(receipts) != 1 or not isinstance(receipts[0], dict):
        raise RuntimeError("Expected one History receipt in Device.log.")
    receipt = receipts[0]
    if (receipt.get("executionEnvironment") != "device" or receipt.get("complete") is not True
            or receipt.get("coveredRows") != 10_000 or receipt.get("queueSummaryRowsBuilt") != 8
            or receipt.get("recoveredRunningAttempts") != 1):
        raise RuntimeError("Incomplete physical History receipt. Check the build and Device.log.")
    print(f"app-views passed on device ({len(APP_VIEW_TESTS)} tests, 10,000 History rows)")


def run(args, root):
    ui = args.case in UI_CASES
    mux = args.case == "usb-bridge"
    source = root / "invite"
    # Xcode passes TEST_RUNNER_ values only to the test processes. No
    # credentials in arguments. Each invocation creates new disposable keys.
    env = {k: v for k, v in os.environ.items() if not k.startswith("TEST_RUNNER_BITMATCH_")}
    if args.case == "app-views":
        return run_app_views(args, root, env)
    if ui:
        source.with_suffix(".ready").touch()
        env.update(walkthrough_environment(args.case))
        mac_test = "BitMatchTests/RemoteNetworkTests/testStationForMobileWalkthrough"
        device_test = "BitMatch-iPadUITests/BitMatch_iPadUITests/testPairedMacCopy"
    else:
        env.update(TEST_RUNNER_BITMATCH_USB_CART_KEY=secrets.token_hex(16),
                   TEST_RUNNER_BITMATCH_USB_CART_CLIENT=str(uuid.uuid4()))
        if not mux:
            env["TEST_RUNNER_BITMATCH_USB_CART_NCM"] = usb_interfaces()
        mac_test = "BitMatchTests/RemoteCableTests/" + ("testUSBStation" if mux else "testBonjourStation")
        device_test = "BitMatch-iPadTests/RemoteCableTests/" + ("testUSBController" if mux else "testBonjourRouteChanges")

    with ExitStack() as stack:
        def launch(command, log, environment):
            stream = stack.enter_context(log.open("w"))
            process = subprocess.Popen(command, env=environment, stdout=stream, stderr=subprocess.STDOUT)
            stack.callback(stop, process)
            return process

        def start(side):
            mac = side == "Mac"
            plan = args.mac_run if mac else args.mobile_run
            destination = "platform=macOS,arch=arm64" if mac else "platform=iOS,id=" + args.device
            variables = dict(env)
            if ui:
                if mac:
                    variables["TEST_RUNNER_BITMATCH_REMOTE_UI_INVITATION_FILE"] = str(source)
                else:
                    invitation = source.read_text()
                    if not re.fullmatch("[A-F0-9]{32}", invitation):
                        raise RuntimeError("Missing or invalid Mac invitation")
                    variables["TEST_RUNNER_BITMATCH_REMOTE_UI_INVITATION"] = invitation
            if mux:
                variables["TEST_RUNNER_BITMATCH_USB_CART_PORT"] = str(local if mac else remote)
            command = ["xcodebuild", "test-without-building", "-xctestrun", str(plan),
                       "-destination", destination, "-parallel-testing-enabled", "NO",
                       "-only-testing:" + (mac_test if mac else device_test),
                       "-resultBundlePath", str(root / (side + ".xcresult"))]
            return launch(command, root / (side + ".log"), variables)

        if mux:
            # Optional experiment only. Never enable iproxy network mode.
            with socket.socket() as temporary:
                temporary.bind(("127.0.0.1", 0))
                local = temporary.getsockname()[1]
            remote = 49152 + secrets.randbelow(16384)
            proxy = launch(["iproxy", "--local", "--source", "127.0.0.1", "--udid",
                            args.device, str(local) + ":" + str(remote)], root / "bridge.log", os.environ)
        first, second = ("Device", "Mac") if mux else ("Mac", "Device")
        marker = "BitMatch USB listener ready" if mux else "BitMatch Bonjour station ready"
        host = start(first)
        deadline = time.monotonic() + 60
        while not (source.exists() if ui else marker in (root / (first + ".log")).read_text(errors="replace")):
            if host.poll() is not None or time.monotonic() > deadline:
                raise RuntimeError(first + " did not become ready")
            time.sleep(0.25)
        client = start(second)
        deadline = time.monotonic() + 240
        while True:
            statuses = [host.poll(), client.poll()]
            if mux and proxy.poll() is not None:
                raise RuntimeError("USB-only bridge stopped")
            if any(code not in (None, 0) for code in statuses) or time.monotonic() > deadline:
                raise RuntimeError("Cart test failed or timed out")
            if statuses == [0, 0]:
                break
            time.sleep(0.25)

    for side in ("Mac", "Device"):
        require_passes(root, side, 1)
        for line in (root / (side + ".log")).read_text(errors="replace").splitlines():
            if line.startswith(("BitMatch live route ", "BitMatch station route ")):
                print(line)
    print(args.case, "passed on Mac and device")


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--check-only", action="store_true", help="Inspect both builds without contacting a device")
    parser.add_argument("--device", help="Physical device UDID")
    parser.add_argument("--mobile-run", type=Path, required=True, help="Isolated Debug iphoneos .xctestrun")
    parser.add_argument("--mac-run", type=Path, required=True, help="Matching Debug macOS .xctestrun")
    parser.add_argument("--case", choices=(*UI_CASES, "routes", "usb-bridge", "app-views"))
    args = parser.parse_args()
    if not args.check_only:
        if not args.case or not re.fullmatch(r"(?=.{20,40}$)[a-fA-F0-9]+(?:-[a-fA-F0-9]+)?", args.device or ""):
            parser.error("Provide --case and a physical iPhone or iPad --device UDID, or use --check-only")
    try:
        args.mobile_run = args.mobile_run.resolve(strict=True)
        args.mac_run = args.mac_run.resolve(strict=True)
        verify_build(args.mobile_run)
        verify_build(args.mac_run, mac=True)
        revision = build_revision(args.mac_run)
        if revision != build_revision(args.mobile_run):
            raise ValueError("Mac and mobile Cart Test revisions differ. Rebuild both ends together.")
    except (ValueError, OSError, RuntimeError) as error:
        parser.error(str(error))
    print(f"Cart Test revision {revision}" if revision else "Older builds have no revision markers. Source match unconfirmed.")
    if args.check_only:
        print("Isolated Cart Test hosts, runners and test bundles checked. No device contacted.")
        return
    # XCTest logs and results are local diagnostics. Never commit these.
    root = Path(tempfile.mkdtemp(prefix="bitmatch-cart-device-"))
    print("Private diagnostics in", root, flush=True)
    try:
        run(args, root)
    finally:
        (root / "invite").unlink(missing_ok=True)


if __name__ == "__main__":
    main()
