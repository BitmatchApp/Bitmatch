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


APP = "BitMatchiOS.BitMatch-iPad.CartTest"
RUNNER = APP + "UITests.xctrunner"


def verify_build(plan):
    """Refuse an ordinary app build even if it has the expected filename."""
    data = plistlib.loads(plan.read_bytes())
    configurations = data["TestConfigurations"]
    if len(configurations) != 1:
        raise ValueError("Expected one test configuration")
    targets = configurations[0]["TestTargets"]
    expected = {"BitMatch-iPadTests": APP, "BitMatch-iPadUITests": RUNNER}
    if len(targets) != 2 or {t["BlueprintName"]: t["TestHostBundleIdentifier"] for t in targets} != expected:
        raise ValueError("The physical tests require the isolated Cart Test app and UI runner")
    for target in targets:
        paths = [(target["TestHostPath"], expected[target["BlueprintName"]])]
        if target["BlueprintName"] == "BitMatch-iPadUITests":
            paths.append((target["UITargetAppPath"], APP))
        for path, identifier in paths:
            app = Path(path.replace("__TESTROOT__", str(plan.parent)))
            info = plistlib.loads((app / "Info.plist").read_bytes())
            if info["CFBundleIdentifier"] != identifier or app.parent.name != "Debug-iphoneos":
                raise ValueError("Unexpected physical test bundle. Stopping before installation.")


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


def run(args, root):
    ui = args.case in ("walkthrough", "lost-reply")
    mux = args.case == "usb-bridge"
    source = root / "invite"
    # Xcode passes TEST_RUNNER_ values only to the test processes. No
    # credentials in arguments. Each invocation creates new disposable keys.
    env = {k: v for k, v in os.environ.items() if not k.startswith("TEST_RUNNER_BITMATCH_")}
    if ui:
        source.with_suffix(".ready").touch()
        env.update(TEST_RUNNER_BITMATCH_REMOTE_UI_PARASHOOT="1",
                   TEST_RUNNER_BITMATCH_REMOTE_UI_DROP_START_REPLY=str(int(args.case == "lost-reply")))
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
        summary = json.loads(subprocess.check_output(["xcrun", "xcresulttool", "get", "test-results",
                                                     "summary", "--path", str(root / (side + ".xcresult"))]))
        if summary["result"] != "Passed" or summary["passedTests"] != 1 or summary["totalTestCount"] != 1:
            raise RuntimeError(side + " did not execute exactly one passing test")
        for line in (root / (side + ".log")).read_text(errors="replace").splitlines():
            if line.startswith(("BitMatch live route ", "BitMatch station route ")):
                print(line)
    print(args.case, "passed on Mac and device")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True, help="Physical device UDID")
    parser.add_argument("--mobile-run", type=Path, required=True, help="Isolated Debug iphoneos .xctestrun")
    parser.add_argument("--mac-run", type=Path, required=True, help="Matching Debug macOS .xctestrun")
    parser.add_argument("--case", required=True, choices=["walkthrough", "lost-reply", "routes", "usb-bridge"])
    args = parser.parse_args()
    if not re.fullmatch(r"[a-fA-F0-9-]{20,40}", args.device):
        parser.error("Use a physical iPhone or iPad UDID")
    verify_build(args.mobile_run.resolve())
    # XCTest logs and results are local diagnostics. Never commit these.
    root = Path(tempfile.mkdtemp(prefix="bitmatch-cart-device-"))
    print("Private diagnostics in", root, flush=True)
    try:
        run(args, root)
    finally:
        (root / "invite").unlink(missing_ok=True)


if __name__ == "__main__":
    main()
