"""Offline fixtures for the app and exported IPA notice checker."""
from io import BytesIO
import json
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch
import warnings
import zipfile

if __package__:
    from . import check_release_notices as notices
else:
    import check_release_notices as notices


class NoticeTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.app = Path(scratch.name) / "Test.app"
        self.mobile = {
            "BitMatchEngine_BitMatchEngine.bundle/BitMatch-LICENSE.txt": (notices.PACKAGE / "LICENSE").read_bytes(),
            "BitMatchEngine_BitMatchEngine.bundle/xxHash-LICENSE.txt": notices.XXHASH.read_bytes(),
        }

    def write(self, name, data):
        path = self.app / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return path

    def test_checked_in_copies_and_standalone_engine_keep_the_reviewed_texts(self):
        for mac in (False, True):
            notices.check_files(notices.ROOT, notices.expected_notices(mac, sources=True))
        self.assertEqual((notices.PACKAGE / "LICENSE").read_bytes(), (notices.ROOT / "LICENSE").read_bytes())

    def test_edited_source_cannot_validate_its_own_copy(self):
        expected = notices.expected_notices(False, sources=True)
        for name in expected:
            self.write(name, (notices.ROOT / name).read_bytes())
        notices.check_files(self.app, expected)
        for name in expected:
            self.write(name, b"replacement")
        with self.assertRaisesRegex(ValueError, "incorrect contents"):
            notices.check_files(self.app, expected)

    def test_mobile_uses_the_engine_bundle_and_needs_no_sparkle(self):
        for name, data in self.mobile.items():
            self.write(name, data)
        notices.check_bundle(self.app, mac=False)
        self.write("xxHash-LICENSE.txt", notices.XXHASH.read_bytes())
        self.write("BitMatchEngine_BitMatchEngine.bundle/xxHash-LICENSE.txt", b"stale")
        with self.assertRaisesRegex(ValueError, "incorrect contents.*xxHash"):
            notices.check_bundle(self.app, mac=False)

    def test_mac_checks_both_the_resolved_and_embedded_version(self):
        for name, data in self.mobile.items():
            self.write("Contents/Resources/BitMatchEngine_BitMatchEngine.bundle/Contents/Resources/" +
                       Path(name).name, data)
        framework = "Contents/Frameworks/Sparkle.framework/Resources/Info.plist"
        self.write(framework, plistlib.dumps(dict(CFBundleShortVersionString=notices.SPARKLE_VERSION)))
        with self.assertRaisesRegex(ValueError, "Sparkle-LICENSE"):
            notices.check_bundle(self.app, mac=True)
        data = b"sample framework text"
        self.write("Contents/Resources/Sparkle-LICENSE.txt", data)
        with patch.object(notices, "SPARKLE_LICENSE", notices.digest(data)):
            notices.check_bundle(self.app, mac=True)
            self.write(framework, plistlib.dumps(dict(CFBundleShortVersionString="1.0")))
            with self.assertRaisesRegex(ValueError, "Bundled Sparkle version"):
                notices.check_bundle(self.app, mac=True)

    def test_changed_pin_requires_review_even_at_the_same_version(self):
        pin = dict(identity="sparkle", location="https://github.com/sparkle-project/Sparkle",
                   state=dict(version=notices.SPARKLE_VERSION, revision="other"))
        with patch.object(notices, "PINS", self.write("Package.resolved", json.dumps(dict(pins=[pin])).encode())):
            with self.assertRaisesRegex(ValueError, "pin changed"):
                notices.expected_notices(True)
            # No updater in the mobile targets.
            notices.check_files(notices.ROOT, notices.expected_notices(False, sources=True))

    def test_link_to_notice_outside_the_app_is_not_a_bundled_copy(self):
        for name, data in self.mobile.items():
            self.write(name, data)
        path = self.app / next(iter(self.mobile))
        path.unlink()
        path.symlink_to(notices.PACKAGE / "LICENSE")
        with self.assertRaisesRegex(ValueError, "BitMatch-LICENSE"):
            notices.check_bundle(self.app, mac=False)

    def test_all_missing_resources_are_reported_together(self):
        self.app.mkdir()
        with self.assertRaisesRegex(ValueError, "BitMatch-LICENSE.*xxHash-LICENSE"):
            notices.check_bundle(self.app, mac=False)

    def test_ipa_requires_exactly_one_copy_inside_the_app(self):
        files = [("Payload/Test.app/" + name, data) for name, data in self.mobile.items()]

        def check(entries):
            stream = BytesIO()
            with zipfile.ZipFile(stream, "w") as package, warnings.catch_warnings():
                warnings.filterwarnings("ignore", "Duplicate name:", UserWarning)
                for name, data in entries:
                    package.writestr(name, data)
            with zipfile.ZipFile(stream) as package:
                notices.check_ipa(package)

        check(files)
        linked = zipfile.ZipInfo(files[0][0])
        linked.external_attr = 0o120777 << 16
        with self.assertRaisesRegex(ValueError, "BitMatch-LICENSE"):
            check([(linked, files[0][1]), files[1]])
        for bad in (files + files[:1], [files[1], ("BitMatch-LICENSE.txt", files[0][1])],
                    files + [("Payload/Other.app/main", b"other")],
                    [files[0], (files[1][0], b"")]):
            with self.subTest(entries=[n for n, _ in bad]), self.assertRaises(ValueError):
                check(bad)


if __name__ == "__main__":
    unittest.main()
