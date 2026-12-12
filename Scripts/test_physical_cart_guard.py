"""Local guard checks. No Xcode processes or iOS devices are involved."""
from pathlib import Path
import plistlib
import runpy
import tempfile
import unittest
from unittest.mock import patch


cart = runpy.run_path(str(Path(__file__).with_name("test-physical-cart.py")))
APP = cart["APP"]
RUNNER = cart["RUNNER"]


class PhysicalCartGuardTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.plan = self.root / "tests.xctestrun"
        self.unit = {"BlueprintName": "BitMatch-iPadTests", "TestHostBundleIdentifier": APP,
                     "TestHostPath": "__TESTROOT__/Debug-iphoneos/app.app"}
        self.ui = {"BlueprintName": "BitMatch-iPadUITests", "TestHostBundleIdentifier": RUNNER,
                   "TestHostPath": "__TESTROOT__/Debug-iphoneos/runner.app",
                   "UITargetAppPath": self.unit["TestHostPath"]}
        for name, identifier in [("app", APP), ("runner", RUNNER), ("store", APP.removesuffix(".CartTest"))]:
            bundle = self.root / "Debug-iphoneos" / (name + ".app")
            bundle.mkdir(parents=True)
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": identifier}))

    def check(self, *targets):
        data = {"TestConfigurations": [{"TestTargets": list(targets)}]}
        self.plan.write_bytes(plistlib.dumps(data))
        cart["verify_build"](self.plan)

    def test_isolated_app_and_runner(self):
        self.check(self.unit, self.ui)

    def test_production_identifier_in_plan(self):
        self.unit["TestHostBundleIdentifier"] = APP.removesuffix(".CartTest")
        with self.assertRaises(ValueError):
            self.check(self.unit, self.ui)

    def test_ui_target_points_at_store_app_despite_isolated_runner(self):
        self.ui["UITargetAppPath"] = "__TESTROOT__/Debug-iphoneos/store.app"
        with self.assertRaises(ValueError):
            self.check(self.unit, self.ui)

    def test_extra_or_missing_targets_are_rejected(self):
        for targets in [(self.ui,), (self.unit, self.ui, self.unit)]:
            with self.assertRaises(ValueError):
                self.check(*targets)

    def test_only_active_usb_network_interfaces_are_candidates(self):
        sample = ("en1: flags\n\ttype: USB Ethernet\n\tstatus: inactive\n"
                  "en2: flags\n\ttype: Wi-Fi\n\tstatus: active\n")
        with patch("subprocess.check_output", return_value=sample):
            with self.assertRaises(RuntimeError):
                cart["usb_interfaces"]()
        sample += "en3: flags\n\tstatus: active\n\ttype: USB Ethernet\n"
        with patch("subprocess.check_output", return_value=sample):
            self.assertEqual(cart["usb_interfaces"](), "en3")


if __name__ == "__main__":
    unittest.main()
