"""Local guard checks. No Xcode processes or iOS devices are involved."""
import io
import json
import os
from pathlib import Path
import plistlib
import runpy
import tempfile
import unittest
from unittest.mock import patch


cart = runpy.run_path(str(Path(__file__).with_name("test-physical-cart.py")))
APP = cart["APP"]


class PhysicalCartGuardTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.plan = self.root / "tests.xctestrun"
        self.unit, self.ui = self.fixture()
        self.mac = self.root / "station.xctestrun"
        self.mac_targets = self.fixture(mac=True)
        self.write_plan(self.mac, self.mac_targets)

    def fixture(self, mac=False):
        base = "BitMatch" if mac else "BitMatch-iPad"
        identifier = "BitMatchApp.BitMatch.CartTest" if mac else APP
        platform = "macosx" if mac else "iphoneos"
        directory = "Debug" if mac else "Debug-iphoneos"
        prefix = "__TESTROOT__/" + directory + "/"
        contents = "Contents/" if mac else ""
        app = prefix + base + ".app"
        runner = prefix + base + "UITests-Runner.app"
        unit_test = contents + "PlugIns/" + base + "Tests.xctest"
        ui_test = contents + "PlugIns/" + base + "UITests.xctest"
        bundles = {app: identifier, runner: identifier + "UITests.xctrunner",
                   app + "/" + unit_test: identifier + "Tests",
                   runner + "/" + ui_test: identifier + "UITests"}
        for path, bundle_id in {**bundles, prefix + "store.app": identifier.removesuffix(".CartTest")}.items():
            bundle = self.root / path.split("/", 1)[1] / contents
            bundle.mkdir(parents=True)
            (bundle / "Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": bundle_id, "DTPlatformName": platform,
                "CFBundlePackageType": "APPL" if path.endswith(".app") else "BNDL"}))
        return (
            dict(BlueprintName=base + "Tests", TestHostBundleIdentifier=identifier,
                 TestHostPath=app, IsAppHostedTestBundle=True, DependentProductPaths=list(bundles),
                 TestBundlePath="__TESTHOST__/" + unit_test),
            dict(BlueprintName=base + "UITests", TestHostBundleIdentifier=bundles[runner],
                 TestHostPath=runner, UITargetAppPath=app, IsUITestBundle=True, IsXCTRunnerHostedTestBundle=True,
                 DependentProductPaths=list(bundles), TestBundlePath="__TESTHOST__/" + ui_test),
        )

    @staticmethod
    def write_plan(plan, targets):
        plan.write_bytes(plistlib.dumps({"TestConfigurations": [{"TestTargets": list(targets)}]}))

    def check(self, *targets):
        self.write_plan(self.plan, targets)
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

    def test_indirect_production_reference_or_foreign_test_bundle(self):
        for change in ({"DependentProductPaths": self.unit["DependentProductPaths"] + ["__TESTROOT__/Debug-iphoneos/store.app"]},
                       {"UseDestinationArtifacts": True}, {"TestBundlePath": "__TESTHOST__/PlugIns/Other.xctest"},
                       {"UITargetAppPath": "__TESTROOT__/Debug-iphoneos/store.app"}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.check(dict(self.unit, **change), self.ui)

    def test_device_folder_name_alone_does_not_prove_the_platform(self):
        info = self.root / "Debug-iphoneos/BitMatch-iPad.app/Info.plist"
        data = plistlib.loads(info.read_bytes())
        info.write_bytes(plistlib.dumps(dict(data, DTPlatformName="iphonesimulator")))
        with self.assertRaises(ValueError):
            self.check(self.unit, self.ui)

    def test_test_plugin_must_be_the_isolated_build(self):
        info = self.root / "Debug-iphoneos/BitMatch-iPad.app/PlugIns/BitMatch-iPadTests.xctest/Info.plist"
        data = plistlib.loads(info.read_bytes())
        info.write_bytes(plistlib.dumps(dict(data, CFBundleIdentifier=APP.removesuffix(".CartTest") + "Tests")))
        with self.assertRaises(ValueError):
            self.check(self.unit, self.ui)

    def test_normal_mac_host_cannot_launch_either_side(self):
        self.write_plan(self.plan, [self.unit, self.ui])
        info = self.root / "Debug/BitMatch.app/Contents/Info.plist"
        data = plistlib.loads(info.read_bytes())
        info.write_bytes(plistlib.dumps(dict(data, CFBundleIdentifier="BitMatchApp.BitMatch")))
        args = ["cart", "--mobile-run", str(self.plan), "--mac-run", str(self.mac),
                "--device", "12345678-123456789abcdef0", "--case", "walkthrough"]
        with patch("sys.argv", args), patch("sys.stderr", new=io.StringIO()), \
                patch("tempfile.mkdtemp", side_effect=AssertionError("Started a run")):
            with self.assertRaises(SystemExit):
                cart["main"]()

    def test_offline_check_cannot_launch_even_with_a_device(self):
        self.write_plan(self.plan, [self.unit, self.ui])
        for extra in ([], ["--case", "routes", "--device", "12345678-123456789abcdef0"]):
            argv = ["cart", "--check-only", "--mobile-run", str(self.plan), "--mac-run", str(self.mac)] + extra
            with self.subTest(extra=extra), patch("sys.argv", argv), patch("sys.stdout", new=io.StringIO()) as output, \
                    patch("subprocess.Popen", side_effect=AssertionError("Started a subprocess")), \
                    patch("tempfile.mkdtemp", side_effect=AssertionError("Created diagnostics")):
                cart["main"]()
                self.assertIn("No device contacted", output.getvalue())

    def test_check_requires_valid_mac_and_mobile_plans(self):
        self.write_plan(self.plan, [self.unit, self.ui])
        for replacement in (b"<plist><data>", plistlib.dumps([])):
            for plan in (self.mac, self.plan):
                saved = plan.read_bytes()
                plan.write_bytes(replacement)
                argv = ["cart", "--check-only", "--mobile-run", str(self.plan), "--mac-run", str(self.mac)]
                with self.subTest(plan=plan, replacement=replacement), patch("sys.argv", argv), \
                        patch("sys.stderr", new=io.StringIO()), self.assertRaises(SystemExit) as stopped:
                    cart["main"]()
                self.assertEqual(stopped.exception.code, 2)
                plan.write_bytes(saved)

    def test_wrong_ui_target_identifier_or_host_kind(self):
        for changes in ({"UITargetAppBundleIdentifier": APP.removesuffix(".CartTest")},
                        {"IsXCTRunnerHostedTestBundle": False}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                self.check(self.unit, dict(self.ui, **changes))

    def test_mixed_cart_revisions_cannot_start_a_test(self):
        self.write_plan(self.plan, [self.unit, self.ui])
        other = self.root / "mobile"
        other.mkdir()
        mobile = self.plan.rename(other / self.plan.name)
        (self.root / "Debug-iphoneos").rename(other / "Debug-iphoneos")
        marker = "BitMatchCartRevision"
        (self.root / marker).write_text("a" * 40 + "\n")
        argv = ["cart", "--mobile-run", str(mobile), "--mac-run", str(self.mac),
                "--device", "12345678-123456789abcdef0", "--case", "walkthrough"]
        for revision in (None, "b" * 40, "bad"):
            if revision:
                (other / marker).write_text(revision)
            with self.subTest(revision=revision), patch("sys.argv", argv), patch("sys.stderr", new=io.StringIO()), \
                    patch("tempfile.mkdtemp", side_effect=AssertionError("Created diagnostics")):
                with self.assertRaises(SystemExit) as stopped:
                    cart["main"]()
                self.assertEqual(stopped.exception.code, 2)
        (other / marker).write_text("a" * 40)
        with patch("sys.argv", argv + ["--check-only"]), patch("sys.stdout", new=io.StringIO()) as output:
            cart["main"]()
            self.assertIn("a" * 40, output.getvalue())

    def test_app_symlink_cannot_redirect_the_tests(self):
        app = self.root / "Debug-iphoneos/BitMatch-iPad.app"
        other = self.root / "Elsewhere.app"
        app.rename(other)
        app.symlink_to(other)
        with self.assertRaises(ValueError):
            self.check(self.unit, self.ui)

    def test_app_views_runs_only_the_isolated_device_tests_and_requires_real_evidence(self):
        self.write_plan(self.plan, [self.unit, self.ui])
        argv = ["cart", "--mobile-run", str(self.plan), "--mac-run", str(self.mac),
                "--device", "12345678-123456789abcdef0", "--case", "app-views"]
        receipt = dict(executionEnvironment="device", complete=True, coveredRows=10_000,
                       recoveredRunningAttempts=1, queueSummaryRowsBuilt=8)
        count = len(cart["APP_VIEW_TESTS"])
        self.assertEqual(count, len(set(cart["APP_VIEW_TESTS"])))
        with patch("sys.argv", argv), patch("sys.stdout", new=io.StringIO()), \
                patch.dict(os.environ, TEST_RUNNER_BITMATCH_REMOTE_UI_INVITATION="unrelated"), \
                patch("tempfile.mkdtemp", return_value=str(self.root)), \
                patch("subprocess.Popen") as launch, patch("subprocess.check_output") as result:
            launch.return_value.wait.return_value = 0
            launch.return_value.poll.return_value = 0
            result.return_value = json.dumps(dict(result="Passed", passedTests=count, totalTestCount=count))

            def run(receipts):
                def start(*args, **kwargs):
                    for report in receipts:
                        print("HISTORY_IOS_APP_PROBE", json.dumps(report), file=kwargs["stdout"])
                    return launch.return_value
                launch.side_effect = start
                cart["main"]()

            run([receipt])
            launch.assert_called_once()
            command = launch.call_args.args[0]
            self.assertIn(str(self.plan.resolve()), command)
            self.assertNotIn(str(self.mac.resolve()), command)
            selected = [item for item in command if item.startswith("-only-testing:")]
            self.assertEqual(len(selected), count)
            for test in ("testCaptureExpandedReceipt", "testCaptureInterruptedReceipt",
                         "testCaptureVerifiedSelectedFilesWithoutMetadataWarnings",
                         "testForegroundWithdrawsTheVerdictWhenOneBackupChanges"):
                self.assertIn("-only-testing:BitMatch-iPadTests/WorkflowSnapshotTests/" + test, selected)
            self.assertTrue(all(item.startswith("-only-testing:BitMatch-iPadTests/") for item in selected))
            env = launch.call_args.kwargs["env"]
            self.assertNotIn("TEST_RUNNER_BITMATCH_REMOTE_UI_INVITATION", env)
            self.assertEqual(env["TEST_RUNNER_BITMATCH_HISTORY_ATTEMPTS"], "100")
            for reports in ([], [receipt, receipt], [dict(receipt, coveredRows=0)],
                            [dict(receipt, executionEnvironment="simulator")],
                            [dict(receipt, recoveredRunningAttempts=0)], [dict(receipt, complete=False)]):
                with self.subTest(reports=reports), self.assertRaises(RuntimeError):
                    run(reports)
            result.return_value = json.dumps(dict(result="Passed", passedTests=count - 1, totalTestCount=count))
            with self.assertRaises(RuntimeError):
                run([receipt])

    def test_only_active_usb_network_interfaces_are_candidates(self):
        sample = ("en1: flags\n\ttype: USB Ethernet\n\tstatus: inactive\n"
                  "en2: flags\n\ttype: Wi-Fi\n\tstatus: active\n")
        with patch("subprocess.check_output", return_value=sample):
            with self.assertRaises(RuntimeError):
                cart["usb_interfaces"]()
        sample += "en3: flags\n\tstatus: active\n\ttype: USB Ethernet\n"
        with patch("subprocess.check_output", return_value=sample):
            self.assertEqual(cart["usb_interfaces"](), "en3")

    def test_walkthrough_faults_are_isolated_and_use_the_simulated_receiver(self):
        for case, values in (("walkthrough", ("1", "0", "0")), ("lost-reply", ("1", "1", "0")),
                             ("changed-plan", ("1", "0", "1")), ("parashoot-timeout", ("timeout", "0", "0"))):
            with self.subTest(case=case):
                flags = ("PARASHOOT", "DROP_START_REPLY", "CHANGE_PLAN")
                self.assertEqual(cart["walkthrough_environment"](case),
                                 {"TEST_RUNNER_BITMATCH_REMOTE_UI_" + k: v for k, v in zip(flags, values)})
        with self.assertRaises(ValueError):
            cart["walkthrough_environment"]("routes")


if __name__ == "__main__":
    unittest.main()
