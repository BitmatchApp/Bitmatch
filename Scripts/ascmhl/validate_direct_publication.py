#!/usr/bin/env python3
"""Exercise a new one-clip transfer on a disposable mounted image only.

Pass the pinned ASC checkout, built ASCMHLFixture executable, and an empty
scratch directory. Use --direct for FAT32/exFAT. Never pass a camera card.
"""
import argparse
import json
from pathlib import Path
import re
import subprocess
import tempfile
import sys

from validate_corpus import reference_tools, snapshot


def fixture_extras(root, companions, direct):
    # Only this freshly created fixture has a known complete inventory. Never
    # infer what to exclude from arbitrary media, or write rules into the MHL.
    allowed = {'._clip.bin', '._ascmhl'}
    names = set()
    if direct:
        marker, = root.glob('BITMATCH_TRANSFER_STATUS_*.txt')
        if not re.fullmatch(r'BITMATCH_TRANSFER_STATUS_[A-F0-9]{8}(?:-[A-F0-9]{4}){3}-[A-F0-9]{12}\.txt', marker.name):
            raise ValueError('Unexpected transfer status name')
        marker_id = marker.stem.removeprefix('BITMATCH_TRANSFER_STATUS_')
        lines = marker.read_text().splitlines()
        if (lines[0] != 'BITMATCH TRANSFER STATUS V1' or f'Marker: {marker_id}' not in lines
                or not lines[-1].startswith('Record: 1 filesVerified ')):
            raise ValueError('Expected completed transfer status for this fixture')
        names.add(marker.name)
        allowed.add('._' + marker.name)
    # Swift only reports files accepted by BitMatch's metadata-only parser.
    return sorted(names | (allowed & set(companions)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('reference', type=Path)
    parser.add_argument('fixture', type=Path)
    parser.add_argument('scratch', type=Path)
    parser.add_argument('--direct', action='store_true')
    parser.add_argument('--audit', action='store_true',
                        help='Also exercise the experimental local record and full-folder audit')
    parser.add_argument('--record-parent', type=Path,
                        help='Private directory on a different volume for the temporary audit record')
    args = parser.parse_args()
    if args.record_parent is not None and not args.audit:
        parser.error('--record-parent requires --audit')
    if args.audit:
        record_parent = args.record_parent or Path(tempfile.gettempdir())
        if not record_parent.is_dir() or record_parent.stat().st_dev == args.scratch.stat().st_dev:
            parser.error('Choose --record-parent on a separate volume from the disposable handoff')
    reference = args.reference.resolve(strict=True)
    runner, etree, cli, debug, c4 = reference_tools(reference)
    if args.scratch.is_symlink() or any(args.scratch.iterdir()):
        raise ValueError('Use an empty disposable workspace')

    with tempfile.TemporaryDirectory(dir=args.scratch.resolve(strict=True)) as temporary:
        target = Path(temporary) / 'Destination'
        report = json.loads(subprocess.check_output([args.fixture.resolve(strict=True), '--transfer', target]))
        root = Path(report['root']).resolve(strict=True)
        if root.parent != target or target.is_symlink() or any(p.is_symlink() for p in root.rglob('*')):
            raise ValueError('Unexpected fixture path')
        media = root / 'clip.bin'
        if media.read_bytes() != b'Frame 1\n':
            raise ValueError('Expected original test clip')
        before = snapshot(root)
        history = root / 'ascmhl'
        manifest, = (p for p in history.glob('*.mhl') if not p.name.startswith('._'))
        chain = history / 'ascmhl_chain.xml'
        for path, schema in [(manifest, 'ASCMHL.xsd'), (chain, 'ASCMHLDirectory__combined.xsd')]:
            etree.XMLSchema(etree.parse(str(reference / 'xsd' / schema))).assertValid(etree.parse(str(path)))
        namespace = '{urn:ASC:MHL:DIRECTORY:v2.0}'
        entry, = etree.parse(str(chain)).findall(namespace + 'hashlist')
        digest = c4()
        digest.update(manifest.read_bytes())
        if (entry.findtext(namespace + 'path') != manifest.name
                or entry.findtext(namespace + 'c4') != digest.string_digest()):
            raise ValueError('Wrong generation or C4 in chain')

        def check(command, expected, exclusions=(), required=()):
            # At this pinned revision verify matches absolute paths, while
            # diff matches paths relative to the root. Anchor both explicitly.
            prefix = str(root) if command == 'verify' else ''
            if any(c in prefix for c in '*?[]\\\r\n'):
                raise ValueError('Use a scratch path without glob syntax')
            options = [flag for name in exclusions for flag in ('-i', prefix + '/' + name)]
            tool, flags = (debug, ['verify', '-v']) if command == 'verify' else (cli, ['diff'])
            result = runner.invoke(tool, [*flags, *options, str(root)])
            if result.exit_code != expected or any(item not in result.output for item in required):
                raise RuntimeError(f'{command} expected {expected}, got {result.exit_code}\n{result.output}') from result.exception

        extras = fixture_extras(root, report['companions'], args.direct)
        print(f'Parser-confirmed sidecars {report["companions"]}')
        for command in ('verify', 'diff'):
            check(command, 21 if extras else 0, required=extras)
            check(command, 0, extras, ['of file clip.bin: OK'] if command == 'verify' else [])
        if snapshot(root) != before:
            raise RuntimeError('Reference checks changed the fixture')
        print(f'XSD and C4 passed. Unfiltered exit {21 if extras else 0}. Exact exclusions {extras}. Both checks passed.')

        if args.audit:
            from check_handoff import audit
            tools = runner, etree, cli, debug, c4

            def review(saved=None):
                return audit(reference, args.fixture.resolve(strict=True), root, tools, saved)

            def must_reject(saved, reason):
                try:
                    review(saved)
                except ValueError as failure:
                    if str(failure).startswith(reason):
                        return
                    raise
                raise AssertionError('Accepted a changed handoff')

            record = json.loads(json.dumps(review()))
            review(record)
            # A record built from the drive's current state cannot displace
            # metadata independently retained at the time of the transfer.
            stale = json.loads(json.dumps(record))
            stale['metadata']['ascmhl/ascmhl_chain.xml'][1] = '0' * 64
            must_reject(stale, 'Metadata or inventory differs')
            if args.direct:
                marker = next(root.glob('BITMATCH_TRANSFER_STATUS_*.txt'))
                for metadata in [marker, root / '._clip.bin', history / 'BITMATCH_HISTORY_STATUS.txt']:
                    if not metadata.is_file():
                        raise AssertionError(f'Missing test metadata {metadata.name}')
                    clean = metadata.read_bytes()
                    altered = bytearray(clean)
                    altered[-1] ^= 1
                    try:
                        metadata.write_bytes(altered)
                        reason = 'Metadata or inventory differs' if metadata.name == '._clip.bin' else 'Invalid transfer'
                        must_reject(record, reason)
                    finally:
                        metadata.write_bytes(clean)
                review(record)
            if snapshot(root) != before:
                raise RuntimeError('Local audit changed the fixture')
            print('Local audit repeated. Stale record rejected.' + (' Altered metadata rejected.' if args.direct else ''))

            # Exercise the real public CLI in separate processes. Move the
            # entire handoff, retaining its independent local record.
            nested_target = target.parent / 'Nested'
            nested_report = json.loads(subprocess.check_output(
                [args.fixture.resolve(strict=True), '--nested-transfer', nested_target]))
            nested_root = Path(nested_report['root']).resolve(strict=True)
            if nested_root.parent != nested_target or nested_target.is_symlink():
                raise ValueError('Unexpected nested fixture path')
            with tempfile.TemporaryDirectory(dir=record_parent) as private:
                saved = Path(private) / 'record.json'
                command = [sys.executable, '-B', str(Path(__file__).with_name('check_handoff.py')),
                           str(reference), str(args.fixture.resolve(strict=True))]
                with saved.open('xb') as handle:
                    subprocess.run([*command, str(nested_root), '--record'], stdout=handle, check=True)
                if json.loads(saved.read_bytes())['mediaCount'] != 2:
                    raise AssertionError('Expected two media paths')
                moved = nested_root.with_name('Moved')
                if moved.exists() or moved.is_symlink():
                    raise ValueError('Occupied test path')
                nested_root.rename(moved)
                subprocess.run([*command, str(moved), '--check', str(saved)], check=True)
                print('Moved two-clip handoff passed with separate local record.')

        # Damage only the fixture generated above, never a supplied dataset.
        nested = root / 'Roll'
        nested.mkdir()
        unlisted = [root / 'extra.mxf', root / '._other', root / 'BITMATCH_TRANSFER_STATUS_unrecorded.txt',
                    nested / '._clip.bin']
        if args.direct:
            unlisted.append(nested / next(name for name in extras if name.startswith('BITMATCH_')))
        for path in unlisted:
            with path.open('xb') as handle:
                handle.write(b'new file\n')
        for command in ('diff', 'verify'):
            check(command, 21, extras, [p.relative_to(root).as_posix() for p in unlisted])
        if args.audit:
            must_reject(record, 'Unexpected directory')
        for path in unlisted:
            path.unlink()
        nested.rmdir()
        media.write_bytes(b'Frame 2\n')
        check('verify', 11, extras, ['clip.bin'])
        if args.audit:
            must_reject(record, 'Unexpected unfiltered verify result')
        print('Unlisted media, lookalike names, nested files and changed clip all rejected.')


if __name__ == '__main__':
    main()
