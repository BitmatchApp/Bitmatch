#!/usr/bin/env python3
"""Validate one completed mounted fault suite. Never opens a test volume."""
import argparse
from collections import Counter
from pathlib import Path
import re

SUITE = (Path(__file__).resolve().parents[1] /
         'Packages/BitMatchEngine/Tests/BitMatchEngineTests/MountedFilesystemFaultTests.swift')
DIRECT = {'testDirectPublicationFilesystemsAndHandoff',
          'testInterruptedDirectFileIsPreservedWhenTheShareReturns'}
FILESYSTEMS = ('apfs', 'hfs', 'exfat', 'msdos', 'smbfs')


def check_run(log, filesystem):
    # An SMB server that supports links can skip direct publication. Such a
    # run does not validate direct interruption on a share and must fail here.
    if filesystem not in FILESYSTEMS:
        raise ValueError('Unknown filesystem')
    skips = DIRECT if filesystem in ('apfs', 'hfs') else set()
    names = set(re.findall(r'^\s*func (test\w+)\(', SUITE.read_text(), re.M))
    if not (DIRECT | {'testNestedReadbackMismatchAndSingleRecopy'}) <= names:
        raise ValueError('Missing mounted interruption or readback tests in source')
    actual = re.findall(r"Test Case '[^'\n]*MountedFilesystemFaultTests (test\w+)\]' (passed|failed|skipped)", log)
    expected = {(name, 'skipped' if name in skips else 'passed') for name in names}
    if len(actual) != len(names) or set(actual) != expected:
        raise ValueError(f'Incomplete or repeated suite. Missing expected results {sorted(expected - set(actual))}')
    summaries = re.findall(r'Executed (\d+) tests, with (?:(\d+) tests? skipped and )?(\d+) failures', log)
    if not summaries or any((int(count), int(skipped or 0), int(failed)) != (len(names), len(skips), 0)
                            for count, skipped, failed in summaries):
        raise ValueError('Missing or inconsistent XCTest summary')
    observed = re.findall(r'MOUNTED_FAULT_MATRIX f_fstypename=(\w+)', log)
    if observed != [filesystem] * len(names):
        raise ValueError('Wrong or missing filesystem evidence')
    pairs = re.findall(r'MOUNTED_READBACK pipelined=(true|false) repeat=(true|false)', log)
    flags = ('true', 'false')
    if Counter(pairs) != Counter((a, b) for a in flags for b in flags):
        raise ValueError('Missing or duplicate nested readback scenario')
    return len(names) - len(skips), len(skips)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('filesystem', choices=FILESYSTEMS)
    parser.add_argument('log', type=Path)
    args = parser.parse_args()
    try:
        passed, skipped = check_run(args.log.read_text(), args.filesystem)
    except (OSError, ValueError) as error:
        parser.exit(1, f'{args.filesystem} validation failed: {error}\n')
    print(f'{args.filesystem} mounted tests passed {passed}, expected skips {skipped}. '
          'Injected faults only. No physical or server interruption proven.')
