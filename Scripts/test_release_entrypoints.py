"""Release command guards. Only fake tools, scratch products and a fake HOME."""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parent
IOS = "release_ios_testflight.sh"
MAC = "release_mac.sh"
APP = "BitMatchiOS.BitMatch-iPad"


class ReleaseEntryTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="bitmatch-release-check-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name) / "scratch project"
        scripts = self.root / "Scripts"
        scripts.mkdir(parents=True)
        for name in (IOS, MAC, "check_ios_release.py"):
            shutil.copyfile(SCRIPTS / name, scripts / name)
        self.calls = self.root / "calls"
        self.build = self.root / "output"
        self.key = self.root / "fake-key"
        self.key.touch()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.env = dict(HOME=str(self.root), PATH=f"{self.bin}:/usr/bin:/bin",
                        BUILD_DIR=str(self.build), CALLS=str(self.calls),
                        BITMATCH_ASC_KEY_ID="fake", BITMATCH_ASC_ISSUER_ID="fake",
                        BITMATCH_ASC_KEY_PATH=str(self.key))
        self.stub("git", """
if [ "$3" = status ]; then
    if [ -n "$DIRTY" ]; then echo changed; fi
    exit "${STATUS_EXIT:-0}"
fi
echo 1234abcd
exit "${REVISION_EXIT:-0}"
""")
        self.stub("xcodebuild", """
if [ "$1" = archive ]; then
    if [ "$3" = BitMatch.xcodeproj ]; then
        while [ "$1" != -archivePath ]; do shift; done
        out="$2/Products/Applications/BitMatch.app/Contents"
        mkdir -p "$out"
        cp mac.plist "$out/Info.plist"
    else
        out="$BUILD_DIR/BitMatch-iOS.xcarchive/Products/Applications"
        mkdir -p "$out"
        cp -R BitMatch-iPad.app "$out"
    fi
fi
""")
        for tool in ("codesign", "xcrun", "ditto", "hdiutil", "spctl"):
            self.stub(tool, "exit 91")
        self.app = self.root / "BitMatch-iPad.app"
        self.app.mkdir()
        self.info = dict(CFBundleIdentifier=APP, CFBundleShortVersionString="1.2.3", CFBundleVersion="44",
                         CFBundleSupportedPlatforms=["iPhoneOS"], UIDeviceFamily=[1, 2],
                         NSCameraUsageDescription="Scan a pairing code", NSLocalNetworkUsageDescription="Pair a Mac",
                         NSBonjourServices=["_bitmatch._tcp"], UIBackgroundModes=["processing"],
                         BGTaskSchedulerPermittedIdentifiers=[APP + ".transfer.*"])
        (self.app / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(dict(NSPrivacyTracking=False)))
        (self.root / "mac.plist").write_bytes(plistlib.dumps(dict(CFBundleShortVersionString="1.2.2")))

    def stub(self, name, body):
        path = self.bin / name
        path.write_text('#!/bin/sh\nset -e\necho "' + name + ' $1" >> "$CALLS"\n' + body + '\n')
        path.chmod(0o700)

    def run_script(self, name, *args, **overrides):
        self.calls.write_text("")
        (self.app / "Info.plist").write_bytes(plistlib.dumps(self.info))
        return subprocess.run(["/bin/bash", str(self.root / "Scripts" / name), *args],
                              cwd=self.root, env=dict(self.env, **overrides), text=True,
                              capture_output=True, timeout=10)

    def test_typo_or_extra_argument_never_selects_a_release(self):
        for name, args in ((IOS, ["--dryrun"]), (IOS, ["--dry-run", "extra"]), (IOS, ["--help"]),
                           (MAC, []), (MAC, ["--dry-run"]), (MAC, ["1.2.3", "extra"]), (MAC, ["bad/label"])):
            with self.subTest(name=name, args=args):
                result = self.run_script(name, *args)
                self.assertEqual(result.returncode, 64, result.stderr)
                self.assertEqual(self.calls.read_text(), "")

    def test_git_failure_or_changes_stop_before_cleaning_the_previous_export(self):
        self.build.mkdir()
        prior = self.build / "export"
        for override in ({"STATUS_EXIT": "1"}, {"REVISION_EXIT": "1"}, {"DIRTY": "1"}):
            with self.subTest(override=override):
                prior.mkdir(exist_ok=True)
                result = self.run_script(IOS, "--dry-run", **override)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("xcodebuild", self.calls.read_text())
                self.assertTrue(prior.is_dir())

    def test_only_the_documented_arguments_choose_the_export_destination(self):
        for args, expected in ((["--dry-run"], "export"), ([], "upload")):
            with self.subTest(destination=expected):
                result = self.run_script(IOS, *args)
                self.assertEqual(result.returncode, 0, result.stderr)
                options = plistlib.loads((self.build / "ExportOptions.plist").read_bytes())
                self.assertEqual(options["destination"], expected)
                self.assertEqual(self.calls.read_text().count("xcodebuild -exportArchive"), 1)

    def test_bad_device_build_stops_before_export(self):
        for key, value in (("CFBundleIdentifier", APP + ".CartTest"),
                           ("CFBundleSupportedPlatforms", ["iPhoneSimulator"]),
                           ("UIDeviceFamily", [1]), ("UIDeviceFamily", [2]),
                           ("NSCameraUsageDescription", " "), ("NSLocalNetworkUsageDescription", ""),
                           ("NSBonjourServices", "_bitmatch._tcp"), ("NSBonjourServices", ["_wrong._tcp"]),
                           ("UIBackgroundModes", []), ("BGTaskSchedulerPermittedIdentifiers", ["other.transfer.*"])):
            with self.subTest(key=key, value=value):
                previous = self.info[key]
                self.info[key] = value
                result = self.run_script(IOS)
                self.info[key] = previous
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(key, result.stderr)
                self.assertNotIn("xcodebuild -exportArchive", self.calls.read_text())

    def test_missing_privacy_manifest_stops_even_a_dry_run(self):
        (self.app / "PrivacyInfo.xcprivacy").unlink()
        result = self.run_script(IOS, "--dry-run")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("PrivacyInfo.xcprivacy", result.stderr)
        self.assertNotIn("xcodebuild -exportArchive", self.calls.read_text())

    def test_notarization_setting_is_explicit(self):
        result = self.run_script(MAC, "1.2.3", SKIP_NOTARIZE="yes")
        self.assertEqual(result.returncode, 64)
        self.assertEqual(self.calls.read_text(), "")

    def test_mac_release_and_scratch_review_both_reach_the_fake_verifier(self):
        (self.root / "mac.plist").write_bytes(plistlib.dumps(dict(CFBundleShortVersionString="1.2.3")))
        for label, skip in (("1.2.3", "0"), ("pr19-validation", "1")):
            with self.subTest(label=label):
                result = self.run_script(MAC, label, SKIP_NOTARIZE=skip)
                self.assertEqual(result.returncode, 91, result.stderr)
                self.assertIn("codesign --verify", self.calls.read_text())
                self.assertNotIn("xcrun", self.calls.read_text())

    def test_wrong_mac_version_stops_before_notarization(self):
        result = self.run_script(MAC, "1.2.3")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("1.2.2", result.stderr)
        self.assertNotIn("codesign", self.calls.read_text())
        self.assertNotIn("xcrun", self.calls.read_text())


if __name__ == "__main__":
    unittest.main()
