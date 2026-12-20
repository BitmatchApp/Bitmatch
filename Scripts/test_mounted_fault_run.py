"""Validate the evidence parser with local strings only. No disk or SMB mounts."""
import re
import unittest

from check_mounted_fault_run import DIRECT, SUITE, check_run


def fixture(fs, skips=()):
    tests = re.findall(r'^\s*func (test\w+)\(', SUITE.read_text(), re.M)
    lines = []
    for name in tests:
        lines.append(f'MOUNTED_FAULT_MATRIX f_fstypename={fs}')
        outcome = 'skipped' if name in skips else 'passed'
        lines.append(f"Test Case '-[BitMatchEngineTests.MountedFilesystemFaultTests {name}]' {outcome} (0.005 seconds).")
    for pipeline in ('false', 'true'):
        for repeat in ('false', 'true'):
            lines.append(f'MOUNTED_READBACK pipelined={pipeline} repeat={repeat} marking=marked')
    prefix = f'{len(skips)} tests skipped and ' if skips else ''
    lines.append(f'Executed {len(tests)} tests, with {prefix}0 failures (0 unexpected)')
    return '\n'.join(lines)


class MountedRunTests(unittest.TestCase):
    def test_valid_runs(self):
        for fs in ['apfs', 'hfs']:
            self.assertEqual(check_run(fixture(fs, DIRECT), fs)[1], 2)
        for fs in ['exfat', 'msdos', 'smbfs']:
            self.assertEqual(check_run(fixture(fs), fs)[1], 0)

    def test_skips_cannot_be_smb_or_direct_write_evidence(self):
        for fs in ['smbfs', 'exfat', 'msdos']:
            with self.assertRaises(ValueError):
                check_run(fixture(fs, DIRECT), fs)

    def test_wrong_skips(self):
        altered = fixture('apfs', DIRECT).replace('testInterruptedDirectFileIsPreservedWhenTheShareReturns',
                                                  'testOther')
        with self.assertRaises(ValueError):
            check_run(altered, 'apfs')

    def test_empty_duplicate_changed_and_incomplete_logs(self):
        log = fixture('exfat')
        for invalid in ['', log + '\n' + log, log.replace('exfat', 'msdos', 1),
                        log.replace('passed', 'failed', 1), log.replace('repeat=true', 'repeat=false', 1),
                        log.replace('0 failures', '1 failure'), log[:log.index('Executed')]]:
            with self.subTest(log=invalid[-80:]), self.assertRaises(ValueError):
                check_run(invalid, 'exfat')


if __name__ == '__main__':
    unittest.main()
