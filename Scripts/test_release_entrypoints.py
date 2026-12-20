"""Release command guards. Only fake tools, scratch products and a fake HOME."""
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from . import check_remote_pair as pair
    from . import mac_release_products as products
else:
    import check_remote_pair as pair
    import mac_release_products as products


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
        for name in (IOS, MAC, "check_ios_release.py", "mac_release_products.py"):
            shutil.copyfile(SCRIPTS / name, scripts / name)
        # The notice verifier has its own app and IPA fixtures. Exercise its
        # position in the release sequence without bundling real dependencies.
        (scripts / "check_release_notices.py").write_text("""
import os, sys
from pathlib import Path
_, kind, path = sys.argv
if kind == "--sources":
    assert path in ("mac", "ios")
    kind += " " + path
else:
    assert kind in ("--mac-app", "--ios-app", "--ipa")
    assert Path(path).is_file() if kind == "--ipa" else Path(path).is_dir()
with open(os.environ["CALLS"], "a") as calls:
    print("notices", kind, file=calls)
if os.environ.get("BAD_NOTICES") == kind:
    sys.exit(85)
""")
        # The real image test mounts a disposable HFS+ volume separately.
        # The entry-point fixture checks the boundary with that builder.
        (scripts / "dmg").mkdir()
        (scripts / "dmg" / "build.py").write_text("""
import os, subprocess, sys
from pathlib import Path
if sys.argv[1:] == ["--check"]:
    sys.exit(82 if os.environ.get("FAIL") == "dmg-tools" else 0)
_, app, _, title, _, output = sys.argv[1:]
assert Path(app).is_dir() and Path(app).name == "BitMatch.app"
assert title == "BitMatch 1.2.3"
assert Path(output).parent == Path(app).parents[3]
subprocess.run(["hdiutil", "create", output], check=True)
if os.environ.get("FAIL") == "dmg-layout":
    sys.exit(83)
""")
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
    if [ -f archived ] && [ -n "$CHANGE_DURING_ARCHIVE" ]; then echo changed; fi
    exit "${STATUS_EXIT:-0}"
fi
if [ "$5" = refs/remotes/origin/main ] && [ -n "$UNPUSHED" ]; then echo previous; exit 0; fi
if [ -f archived ] && [ -n "$MOVE_DURING_ARCHIVE" ]; then echo new-commit; exit 0; fi
echo 1234abcd
exit "${REVISION_EXIT:-0}"
""")
        self.stub("xcodebuild", """
if [ "$1" = -showBuildSettings ]; then
    echo '[{"target":"BitMatch","buildSettings":{"CONFIGURATION":"Release","MARKETING_VERSION":"1.2.3","CURRENT_PROJECT_VERSION":"44"}}]'
elif [ "$1" = archive ]; then
    has_preview=no
    for arg do
        case "$arg" in
            'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) BITMATCH_OFFLOAD_PREVIEW') has_preview=yes ;;
            *BITMATCH_EXPERIMENTAL_DIT*) exit 86 ;;
        esac
    done
    test "$has_preview" = yes || exit 86
    if [ "$3" = BitMatch.xcodeproj ]; then
        while [ "$1" != -archivePath ]; do shift; done
        out="$2/Products/Applications/BitMatch.app/Contents"
        mkdir -p "$out"
        cp mac.plist "$out/Info.plist"
        touch archived
    else
        if [ -n "$FAIL_ARCHIVE" ]; then exit 81; fi
        while [ "$1" != -archivePath ]; do shift; done
        out="$2/Products/Applications"
        mkdir -p "$out"
        cp -R BitMatch-iPad.app "$out"
        touch archived
    fi
elif [ "$1" = -exportArchive ]; then
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -archivePath) archive=$2; shift ;;
            -exportOptionsPlist) options=$2; shift ;;
            -exportPath) export_dir=$2; shift ;;
        esac
        shift
    done
    test -f "$archive/Products/Applications/BitMatch-iPad.app/Info.plist"
    printf '%s\\n' "$options" > options-path
    if [ -n "$FAIL_EXPORT" ]; then exit 82; fi
    mkdir -p "$export_dir"
    /usr/bin/python3 -B - "$archive" "$export_dir" <<'FAKE_EXPORT'
import os
import plistlib
import sys
import zipfile
from pathlib import Path
app = Path(sys.argv[1]) / "Products/Applications/BitMatch-iPad.app"
ipa = Path(sys.argv[2]) / "BitMatch.ipa"
info = plistlib.loads((app / "Info.plist").read_bytes())
if os.environ.get("NO_IPA"):
    sys.exit(0)
fault = os.environ.get("IPA_FAULT")
if fault == "corrupt":
    ipa.write_bytes(b"incomplete export")
    sys.exit(0)
if fault in info:
    info[fault] = "wrong"
with zipfile.ZipFile(ipa, "w") as package:
    package.writestr("Payload/BitMatch-iPad.app/Info.plist", plistlib.dumps(info))
    if fault != "missing privacy":
        manifest = plistlib.loads((app / "PrivacyInfo.xcprivacy").read_bytes())
        if fault == "different privacy":
            manifest["NSPrivacyAccessedAPITypes"][0]["NSPrivacyAccessedAPITypeReasons"] = ["C617.1"]
        # Xcode may reserialize the file during export.
        package.writestr("Payload/BitMatch-iPad.app/PrivacyInfo.xcprivacy",
                         plistlib.dumps(manifest, fmt=plistlib.FMT_BINARY))
    if fault != "missing executable":
        package.writestr("Payload/BitMatch-iPad.app/BitMatch-iPad", b"fixture")
    if fault == "two apps":
        package.writestr("Payload/Other.app/Info.plist", plistlib.dumps(info))
if fault == "two products":
    (ipa.parent / "other.ipa").write_bytes(ipa.read_bytes())
FAKE_EXPORT
fi
""")
        for tool in ("codesign", "xcrun", "ditto", "hdiutil", "spctl"):
            self.stub(tool, "exit 91")
        self.app = self.root / "BitMatch-iPad.app"
        self.app.mkdir()
        self.info = dict(CFBundleIdentifier=APP, CFBundleShortVersionString="1.2.3", CFBundleVersion="44",
                         CFBundleSupportedPlatforms=["iPhoneOS"], UIDeviceFamily=[1, 2],
                         DTPlatformName="iphoneos", CFBundlePackageType="APPL", CFBundleExecutable="BitMatch-iPad",
                         NSCameraUsageDescription="Scan a pairing code", NSLocalNetworkUsageDescription="Pair a Mac",
                         NSBonjourServices=["_bitmatch._tcp"], UIBackgroundModes=["processing"],
                         BGTaskSchedulerPermittedIdentifiers=[APP + ".transfer.*"])
        binary = self.app / "BitMatch-iPad"
        binary.write_bytes(b"fixture")
        binary.chmod(0o700)
        shutil.copyfile(SCRIPTS.parent / "App" / "BitMatch-iPad" / "PrivacyInfo.xcprivacy", self.app / "PrivacyInfo.xcprivacy")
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

    def test_git_failure_or_changes_stop_before_creating_a_release(self):
        self.build.mkdir()
        prior = self.build / "export"
        for override in ({"STATUS_EXIT": "1"}, {"REVISION_EXIT": "1"}, {"DIRTY": "1"}):
            with self.subTest(override=override):
                prior.mkdir(exist_ok=True)
                result = self.run_script(IOS, "--dry-run", **override)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("xcodebuild", self.calls.read_text())
                self.assertEqual(list(self.build.iterdir()), [prior])

    def test_only_the_documented_arguments_choose_the_export_destination(self):
        for args, expected in ((["--dry-run"], "export"), ([], "upload")):
            with self.subTest(destination=expected):
                result = self.run_script(IOS, *args)
                self.assertEqual(result.returncode, 0, result.stderr)
                options = plistlib.loads(self.options_path().read_bytes())
                self.assertEqual(options["destination"], expected)
                self.assertEqual(self.options_path().parent.stat().st_mode & 0o077, 0)
                self.assertEqual(self.calls.read_text().count("xcodebuild -exportArchive"), 1)

    def options_path(self):
        return Path((self.root / "options-path").read_text().strip())

    def test_previous_ios_products_survive_both_failure_and_success(self):
        old = [self.build / "BitMatch-iOS.xcarchive" / "dSYMs" / "previous",
               self.build / "export" / "previous.ipa", self.build / "ExportOptions.plist"]
        for path in old:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"previous build")
        for override in ({"FAIL_ARCHIVE": "1"}, {"FAIL_EXPORT": "1"}, {}):
            with self.subTest(override=override):
                result = self.run_script(IOS, "--dry-run", **override)
                expected = 4 if "FAIL_ARCHIVE" in override else 5 if "FAIL_EXPORT" in override else 0
                self.assertEqual(result.returncode, expected, result.stderr)
                self.assertTrue(all(path.is_file() and path.read_bytes() == b"previous build" for path in old))

    def test_upload_leaves_dry_run_instructions_and_ipa_intact(self):
        first = self.run_script(IOS, "--dry-run")
        self.assertEqual(first.returncode, 0, first.stderr)
        local = self.options_path()
        archive = local.parent / "BitMatch-iOS.xcarchive"
        ipa = local.parent / "export" / "BitMatch.ipa"
        ipa.write_bytes(b"local ipa")
        second = self.run_script(IOS)
        self.assertEqual(second.returncode, 0, second.stderr)
        upload = self.options_path()
        self.assertNotEqual(upload.parent, local.parent)
        self.assertEqual(local.parent.parent.resolve(), self.build.resolve())
        self.assertTrue(archive.is_dir())
        self.assertEqual(ipa.read_bytes(), b"local ipa")
        self.assertEqual(plistlib.loads(local.read_bytes())["destination"], "export")
        self.assertEqual(plistlib.loads(upload.read_bytes())["destination"], "upload")

    def test_profile_name_is_encoded_as_plist_data(self):
        name = "Review & Distribution <2>"
        result = self.run_script(IOS, "--dry-run", BITMATCH_IOS_STORE_PROFILE=name)
        self.assertEqual(result.returncode, 0, result.stderr)
        options = plistlib.loads(self.options_path().read_bytes())
        self.assertEqual(options["provisioningProfiles"], {APP: name})
        self.assertIs(options["manageAppVersionAndBuildNumber"], False)

    def test_changed_checkout_or_wrong_requested_build_stops_before_export(self):
        for override in ({"CHANGE_DURING_ARCHIVE": "1"}, {"MOVE_DURING_ARCHIVE": "1"}, {"BUILD_NUMBER": "45"}):
            with self.subTest(override=override):
                (self.root / "archived").unlink(missing_ok=True)
                result = self.run_script(IOS, **override)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("xcodebuild archive", self.calls.read_text())
                self.assertNotIn("xcodebuild -exportArchive", self.calls.read_text())
        (self.root / "archived").unlink(missing_ok=True)
        matched = self.run_script(IOS, "--dry-run", BUILD_NUMBER="44")
        self.assertEqual(matched.returncode, 0, matched.stderr)

    def test_empty_export_cannot_report_a_completed_dry_run(self):
        result = self.run_script(IOS, "--dry-run", NO_IPA="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("xcodebuild -exportArchive", self.calls.read_text())
        self.assertNotIn("Dry run complete", result.stdout)

    def test_local_export_must_match_the_archived_build(self):
        for fault in ("corrupt", "two apps", "two products", "missing executable", "CFBundleIdentifier",
                      "CFBundleVersion", "CFBundleShortVersionString", "DTPlatformName", "CFBundleExecutable"):
            with self.subTest(fault=fault):
                result = self.run_script(IOS, "--dry-run", IPA_FAULT=fault)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("xcodebuild -exportArchive", self.calls.read_text())
                self.assertIn("IPA", result.stderr)
                self.assertNotIn("Dry run complete", result.stdout)

    def test_local_export_must_keep_privacy_and_operational_declarations(self):
        for fault in ("missing privacy", "different privacy", "UIDeviceFamily",
                      "NSBonjourServices", "NSCameraUsageDescription", "NSLocalNetworkUsageDescription",
                      "UIBackgroundModes", "BGTaskSchedulerPermittedIdentifiers"):
            with self.subTest(fault=fault):
                result = self.run_script(IOS, "--dry-run", IPA_FAULT=fault)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("IPA", result.stderr)
                self.assertIn("PrivacyInfo.xcprivacy" if "privacy" in fault else fault, result.stderr)
                self.assertNotIn("Dry run complete", result.stdout)

    def test_bad_device_build_stops_before_export(self):
        for key, value in (("CFBundleIdentifier", APP + ".CartTest"),
                           ("CFBundleSupportedPlatforms", ["iPhoneSimulator"]),
                           ("UIDeviceFamily", [1]), ("UIDeviceFamily", [2]), ("UIDeviceFamily", [True, 2]),
                           ("DTPlatformName", "iphonesimulator"), ("CFBundlePackageType", "BNDL"),
                           ("CFBundleExecutable", "CartTest"),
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

    def test_missing_executable_stops_before_export(self):
        (self.app / "BitMatch-iPad").unlink()
        result = self.run_script(IOS)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CFBundleExecutable", result.stderr)
        self.assertNotIn("xcodebuild -exportArchive", self.calls.read_text())

    def test_readable_but_incomplete_privacy_declarations_stop_before_export(self):
        path = self.app / "PrivacyInfo.xcprivacy"
        original = plistlib.loads(path.read_bytes())
        categories = original["NSPrivacyAccessedAPITypes"]
        blank = dict(categories[0], NSPrivacyAccessedAPITypeReasons=[" "])
        for change in ({}, dict(original, NSPrivacyTracking=True), dict(original, NSPrivacyTracking=0),
                       dict(original, NSPrivacyAccessedAPITypes=categories[1:]),
                       dict(original, NSPrivacyAccessedAPITypes=[blank] + categories[1:])):
            with self.subTest(keys=list(change)):
                path.write_bytes(plistlib.dumps(change))
                result = self.run_script(IOS, "--dry-run")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("PrivacyInfo.xcprivacy", result.stderr)
                self.assertNotIn("xcodebuild -exportArchive", self.calls.read_text())

    def test_missing_notices_stop_before_upload_or_notarization(self):
        self.prepare_mac_release()
        for script, args, option, forbidden in (
                (MAC, ["1.2.3"], "--sources mac", "xcodebuild"),
                (IOS, [], "--sources ios", "xcodebuild"),
                (MAC, ["1.2.3"], "--mac-app", "xcrun"),
                (IOS, [], "--ios-app", "xcodebuild -exportArchive"),
                (IOS, ["--dry-run"], "--ipa", "Dry run complete")):
            with self.subTest(option=option):
                result = self.run_script(script, *args, BAD_NOTICES=option)
                self.assertEqual(result.returncode, 85, result.stderr)
                self.assertIn("notices " + option, self.calls.read_text())
                self.assertNotIn(forbidden, self.calls.read_text() + result.stdout)
        self.assertTrue(all(p.read_bytes() == data for p, data in self.old_mac.items()))

    def test_missing_privacy_manifest_stops_even_a_dry_run(self):
        (self.app / "PrivacyInfo.xcprivacy").unlink()
        result = self.run_script(IOS, "--dry-run")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("PrivacyInfo.xcprivacy", result.stderr)
        self.assertNotIn("xcodebuild -exportArchive", self.calls.read_text())

    def build_pair(self):
        (self.app / "Info.plist").write_bytes(plistlib.dumps(self.info))
        mac = self.root / "BitMatch.app"
        contents = mac / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        shutil.copy(self.app / "BitMatch-iPad", contents / "MacOS" / "BitMatch")
        info = dict(self.info, CFBundleIdentifier="BitMatchApp.BitMatch", CFBundleSupportedPlatforms=["MacOSX"],
                    CFBundleExecutable="BitMatch", DTPlatformName="macosx")
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))
        return mac

    def test_offline_pair_check_does_not_inspect_a_signature(self):
        mac = self.build_pair()
        with patch("subprocess.run") as run:
            pair.check_pair(mac, self.app, unsigned=True)
            run.assert_not_called()
        path = mac / "Contents" / "Info.plist"
        path.write_bytes(plistlib.dumps(dict(pair.read_plist(path), NSBonjourServices=["_other._tcp"])))
        with self.assertRaisesRegex(ValueError, "NSBonjourServices"):
            pair.check_pair(mac, self.app, unsigned=True)

    def test_pair_check_never_falls_back_to_source_if_signature_or_entitlements_fail(self):
        mac = self.build_pair()
        ok = subprocess.CompletedProcess([], 0, b"")
        error = subprocess.CompletedProcess([], 1, b"")
        for results in ([error], [ok, error], [ok, ok], [ok, subprocess.CompletedProcess([], 0, b"<plist>")]):
            with patch("subprocess.run", side_effect=results), self.assertRaises(ValueError):
                pair.check_pair(mac, self.app)

    def test_signed_pair_checks_both_remote_roles_and_only_the_expected_file_exception(self):
        mac = self.build_pair()
        entitlements = pair.read_plist(pair.SOURCE)
        def inspect(values):
            with patch("subprocess.run", side_effect=[subprocess.CompletedProcess([], 0, b""),
                       subprocess.CompletedProcess([], 0, plistlib.dumps(values))]) as run:
                pair.check_pair(mac, self.app)
                commands = [call.args[0] for call in run.call_args_list]
                self.assertEqual([args[1] for args in commands], ["--verify", "--display"])
                self.assertTrue(all(args[-1] == str(mac.resolve()) for args in commands))
        inspect(entitlements)
        for key in ("app-sandbox", "network.client", "network.server", "files.bookmarks.app-scope",
                    "files.user-selected.read-write"):
            with self.subTest(key=key), self.assertRaises(ValueError):
                inspect({**entitlements, "com.apple.security." + key: False})
        for change in ({pair.EXCEPTION: []}, {pair.EXCEPTION: ["/Library/Application Support/ParaShoot/"]},
                       {pair.EXCEPTION: [pair.PIPE, "/"]}, {"com.apple.security.get-task-allow": True},
                       {"com.apple.security.temporary-exception.files.absolute-path.read-write": ["/"]}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                inspect({**entitlements, **change})

    def prepare_mac_release(self):
        dist = self.root / "dist"
        dist.mkdir()
        self.old_mac = {
            dist / "BitMatch-1.2.3.dmg": b"old image",
            dist / "BitMatch-1.2.3.dmg.sha256": b"old checksum",
            dist / "BitMatch-1.2.3.app.zip": b"old zip",
            dist / "BitMatch-1.2.3.xcarchive" / "dSYMs" / "old": b"symbols",
        }
        for path, contents in self.old_mac.items():
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(contents)
        (dist / "dmg-root").mkdir()
        (dist / "dmg-root" / "other").write_bytes(b"other job")
        (self.root / "mac.plist").write_bytes(plistlib.dumps(dict(CFBundleShortVersionString="1.2.3", CFBundleVersion="44")))
        for name in ("codesign", "xcrun", "spctl"):
            self.stub(name, 'if [ "$FAIL" = "' + name + '" ]; then exit 80; fi')
        self.stub("codesign", """
if [ "$FAIL" = codesign ]; then exit 80; fi
if [ "$2" = --entitlements ]; then
    if [ -n "$DEBUG_ENTITLEMENT" ]; then
        echo '<plist version="1.0"><dict><key>com.apple.security.get-task-allow</key><true/></dict></plist>'
    else
        echo '<plist version="1.0"><dict/></plist>'
    fi
fi
""")
        self.stub("ditto", """
if [ "$1" = "-c" ]; then
    printf 'new zip' > "$5"
else
    cp -R "$1" "$2"
fi
""")
        self.stub("hdiutil", """
if [ "$FAIL" = "hdiutil" ]; then exit 81; fi
for path do :; done
printf 'new image' > "$path"
""")
        return dist

    def test_mac_release_requires_clean_pushed_release_source_and_signed_build(self):
        self.prepare_mac_release()
        for override in ({"STATUS_EXIT": "1"}, {"REVISION_EXIT": "1"}, {"DIRTY": "1"},
                         {"UNPUSHED": "1"}, {"CONFIGURATION": "Debug"}, {"SCHEME": "Other"},
                         {"CHANGE_DURING_ARCHIVE": "1"}, {"MOVE_DURING_ARCHIVE": "1"},
                         {"DEBUG_ENTITLEMENT": "1"}):
            with self.subTest(override=override):
                (self.root / "archived").unlink(missing_ok=True)
                result = self.run_script(MAC, "1.2.3", **override)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("xcrun", self.calls.read_text())
                self.assertTrue(all(p.read_bytes() == data for p, data in self.old_mac.items()))
        (self.root / "mac.plist").write_bytes(plistlib.dumps(dict(CFBundleShortVersionString="1.2.3", CFBundleVersion="45")))
        result = self.run_script(MAC, "1.2.3")
        self.assertIn("Archive build 45", result.stderr)
        self.assertNotIn("xcrun", self.calls.read_text())

    def test_mac_failures_preserve_the_previous_release(self):
        dist = self.prepare_mac_release()
        for failure in ("codesign", "xcrun", "hdiutil", "spctl"):
            with self.subTest(failure=failure):
                result = self.run_script(MAC, "1.2.3", FAIL=failure)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(failure, self.calls.read_text())
                self.assertTrue(all(p.is_file() and p.read_bytes() == data for p, data in self.old_mac.items()))
                self.assertEqual((dist / "dmg-root" / "other").read_bytes(), b"other job")

    def test_complete_mac_products_keep_the_documented_paths_and_previous_symbols(self):
        dist = self.prepare_mac_release()
        result = self.run_script(MAC, "1.2.3")
        self.assertEqual(result.returncode, 0, result.stderr)
        image = dist / "BitMatch-1.2.3.dmg"
        self.assertEqual(image.read_bytes(), b"new image")
        digest = hashlib.sha256(image.read_bytes()).hexdigest()
        self.assertEqual((dist / (image.name + ".sha256")).read_text(), f"{digest}  {image.name}\n")
        self.assertEqual((dist / "BitMatch-1.2.3.app.zip").read_bytes(), b"new zip")
        self.assertTrue((dist / "BitMatch-1.2.3.xcarchive/Products/Applications/BitMatch.app").is_dir())
        revision = dist / "BitMatch-1.2.3.xcarchive/BitMatch-source-revision.txt"
        self.assertEqual(revision.read_text().strip(), "1234abcd")
        backups = list(dist.glob("*/previous"))
        self.assertEqual(len(backups), 1)
        for path, data in self.old_mac.items():
            self.assertEqual((backups[0] / path.relative_to(dist)).read_bytes(), data)
        self.assertEqual((dist / "dmg-root" / "other").read_bytes(), b"other job")

    def test_mac_file_move_failure_restores_the_complete_previous_set(self):
        dist = self.prepare_mac_release()
        run = dist / "BitMatch-1.2.3.run.replacement"
        (run / "BitMatch-1.2.3.xcarchive/Products/Applications/BitMatch.app").mkdir(parents=True)
        (run / "BitMatch-1.2.3.app.zip").write_bytes(b"new zip")
        image = run / "BitMatch-1.2.3.dmg"
        image.write_bytes(b"new image")
        checksum = run / (image.name + ".sha256")
        checksum.write_text(f"{hashlib.sha256(image.read_bytes()).hexdigest()}  {image.name}\n")
        rename = Path.rename
        for failure_at in range(1, 9):
            calls = []
            def fail_one_move(source, destination):
                if len(calls) < failure_at:
                    calls.append(source.name)
                    if len(calls) == failure_at:
                        raise OSError("Simulated interruption")
                return rename(source, destination)
            with self.subTest(step=failure_at), patch.object(Path, "rename", fail_one_move):
                with self.assertRaisesRegex(OSError, "Simulated interruption"):
                    products.install(run, "1.2.3")
                self.assertTrue(all(p.is_file() and p.read_bytes() == data for p, data in self.old_mac.items()))
                self.assertEqual(image.read_bytes(), b"new image")
                self.assertTrue(checksum.is_file())
                if (run / "previous").exists():
                    (run / "previous").rmdir()
        image.write_bytes(b"changed image")
        with self.assertRaisesRegex(ValueError, "Checksum"):
            products.install(run, "1.2.3")
        self.assertTrue(all(p.read_bytes() == data for p, data in self.old_mac.items()))

    def test_missing_installer_tools_stop_before_archiving(self):
        self.prepare_mac_release()
        result = self.run_script(MAC, "1.2.3", FAIL="dmg-tools")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("xcodebuild", self.calls.read_text())
        self.assertNotIn("notarytool", self.calls.read_text())

    def test_failed_layout_check_never_publishes_or_submits_the_image(self):
        self.prepare_mac_release()
        result = self.run_script(MAC, "1.2.3", FAIL="dmg-layout")
        self.assertEqual(result.returncode, 83, result.stderr)
        calls = self.calls.read_text()
        self.assertIn("hdiutil create", calls)
        self.assertFalse(any("notarytool submit" in line and ".dmg" in line for line in calls.splitlines()))
        self.assertTrue(all(p.read_bytes() == data for p, data in self.old_mac.items()))

    def test_skip_notarize_only_creates_a_local_image(self):
        dist = self.prepare_mac_release()
        result = self.run_script(MAC, "1.2.3", SKIP_NOTARIZE="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(all(p.read_bytes() == data for p, data in self.old_mac.items()))
        images = list(dist.glob("BitMatch-1.2.3.run.*/BitMatch-1.2.3-unnotarized.dmg"))
        self.assertEqual(len(images), 1)
        self.assertEqual(images[0].read_bytes(), b"new image")
        self.assertIn(images[0].name, Path(str(images[0]) + ".sha256").read_text())

    def test_notarization_setting_is_explicit(self):
        result = self.run_script(MAC, "1.2.3", SKIP_NOTARIZE="yes")
        self.assertEqual(result.returncode, 64)
        self.assertEqual(self.calls.read_text(), "")

    def test_mac_release_and_scratch_review_both_reach_the_fake_verifier(self):
        (self.root / "mac.plist").write_bytes(plistlib.dumps(dict(CFBundleShortVersionString="1.2.3", CFBundleVersion="44")))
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
