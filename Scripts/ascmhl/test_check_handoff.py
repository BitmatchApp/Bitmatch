"""Read-only guard tests, independent of an ASC installation or a mounted volume."""
import os
from pathlib import Path
import tempfile
import unittest

from check_handoff import bounded, inventory


class HandoffPathTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.media = self.root / 'Angle A'
        self.media.mkdir()
        self.clip = self.media / 'clip & café.mxf'
        self.clip.write_bytes(b'bytes')

    def test_literal_unicode_and_size(self):
        files, dirs = inventory(self.root)
        self.assertEqual(set(files), {'Angle A/clip & café.mxf'})
        self.assertEqual(set(dirs), {'.', 'Angle A'})
        self.assertEqual(bounded(self.clip, 5), b'bytes')
        with self.assertRaises(ValueError):
            bounded(self.clip, 4)

    def test_no_patterns_or_ambiguous_suffixes(self):
        for name in ('._*.mxf', '._a?.mov', '._a[b]', '._x\\y', '._foo\nbar', '._name '):
            path = self.media / name
            with self.subTest(name=name):
                path.write_bytes(b'unexpected')
                try:
                    with self.assertRaises(ValueError):
                        inventory(self.root)
                finally:
                    path.unlink()

    def test_links_and_non_regular_files_are_rejected_before_opening(self):
        other = self.root / 'other'
        for create in (lambda: other.symlink_to(self.media), lambda: other.symlink_to(self.clip),
                       lambda: os.link(self.clip, other), lambda: os.mkfifo(other)):
            create()
            try:
                with self.assertRaises(ValueError):
                    inventory(self.root)
            finally:
                other.unlink()


if __name__ == '__main__':
    unittest.main()
