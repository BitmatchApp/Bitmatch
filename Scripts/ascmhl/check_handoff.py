#!/usr/bin/env python3
"""Read-only audit of a trusted, stationary, single-generation BitMatch handoff.

Run once at creation with --record, redirecting stdout to a NEW private file
on a different volume. Later use --check with that local record. This tool never
edits a manifest or reads ignore rules from the record or from the drive.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import unicodedata

from validate_corpus import REFERENCE_COMMIT, reference_tools

MANIFEST = re.compile(r'ascmhl/0001_BitMatch_(?:FAT_|DIRECT_)?\d{4}-\d\d-\d\d_\d{6}Z\.mhl')
CHAIN = 'ascmhl/ascmhl_chain.xml'
MAX_XML = 32 * 1024 * 1024
XML = '{urn:ASC:MHL:v2.0}'
DIRECTORY = '{urn:ASC:MHL:DIRECTORY:v2.0}'


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def literal(path):
    # Both reference commands use git-style patterns, with different roots.
    return all(c not in '*?[]\\\r\n' and c.isprintable() for c in path) and path == path.strip()


def inventory(root):
    """Reject links, ambiguous spellings, other devices and non-regular files."""
    root_info = root.lstat()
    require(stat.S_ISDIR(root_info.st_mode) and literal(str(root)), 'Expected a literal directory path')
    files, dirs, seen = {}, {}, set()
    stack = [root]
    while stack:
        folder = stack.pop()
        info = folder.lstat()
        require(stat.S_ISDIR(info.st_mode) and info.st_dev == root_info.st_dev, 'Directory changed')
        dirs[folder.relative_to(root).as_posix()] = (info.st_dev, info.st_ino, info.st_mtime_ns, info.st_ctime_ns)
        for path in folder.iterdir():
            name = path.relative_to(root).as_posix()
            key = unicodedata.normalize('NFC', name).casefold()
            require(key not in seen and literal(path.name), f'Ambiguous or non-literal name {name!r}')
            seen.add(key)
            info = path.lstat()
            require(info.st_dev == root_info.st_dev, 'Nested mount')
            if stat.S_ISDIR(info.st_mode):
                stack.append(path)
            else:
                require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, f'Unsupported entry {name!r}')
                files[name] = (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)
    return files, dirs


def bounded(path, limit=MAX_XML):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as handle:
        info = os.fstat(handle.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_size <= limit, f'Wrong file type or size {path.name!r}')
        data = handle.read(limit + 1)
        require(len(data) == info.st_size, 'File changed while reading')
        return data


def inspect(reference, fixture, root, tools):
    _, etree, _, _, c4 = tools
    files, dirs = inventory(root)
    manifests = [name for name in files if MANIFEST.fullmatch(name)]
    require(len(manifests) == 1 and CHAIN in files, 'Expected a single BitMatch generation and chain')
    manifest = manifests[0]

    def xml(name, schema):
        raw = bounded(root / name)
        require(raw.startswith(b'<?xml version="1.0" encoding="UTF-8"?>') and b'<!' not in raw,
                'Expected unmodified BitMatch UTF-8 XML')
        doc = etree.fromstring(raw, parser=etree.XMLParser(resolve_entities=False, no_network=True))
        etree.XMLSchema(etree.parse(str(reference / 'xsd' / schema))).assertValid(doc)
        return raw, doc

    data, doc = xml(manifest, 'ASCMHL.xsd')
    _, chain = xml(CHAIN, 'ASCMHLDirectory__combined.xsd')
    generation, = chain.findall(DIRECTORY + 'hashlist')
    digest = c4()
    digest.update(data)
    require(generation.findtext(DIRECTORY + 'path') == Path(manifest).name
            and generation.findtext(DIRECTORY + 'c4') == digest.string_digest(), 'Wrong chain digest or filename')
    require(doc.findtext(XML + 'creatorinfo/' + XML + 'tool') == 'BitMatch', 'Expected BitMatch creator')
    media = set()
    for entry in doc.findall(XML + 'hashes/' + XML + 'hash'):
        path, = entry.findall(XML + 'path')
        name = path.text
        require(name in files and name not in media and not name.startswith('ascmhl/')
                and files[name][2] == int(path.attrib['size']), f'Missing, repeated or resized file {name!r}')
        require(len(entry) == 2 and entry.find(XML + 'md5') is not None, 'Unexpected hash entry')
        media.add(name)
    require(media and len(doc.find(XML + 'hashes')) == len(media) and len(chain) == 1, 'Unexpected history')
    require([etree.QName(child).localname for child in doc] == ['creatorinfo', 'processinfo', 'hashes'],
            'Unexpected manifest directives')
    # Only the local Swift parser can nominate metadata. Never derive a rule
    # from an arbitrary ._ prefix, a portable path list, or the local record.
    probe = subprocess.run([fixture, '--inspect-handoff', root], capture_output=True, timeout=120)
    if probe.returncode == 1 and probe.stderr.strip() == b'Could not validate handoff metadata.':
        raise ValueError('Invalid transfer or publication status')
    probe.check_returncode()
    parsed = json.loads(probe.stdout)
    history, markers = set(parsed['history']), set(parsed['markers'])
    require(bool(history) == manifest.startswith(('ascmhl/0001_BitMatch_FAT_', 'ascmhl/0001_BitMatch_DIRECT_')),
            'Wrong history status')
    if manifest.startswith('ascmhl/0001_BitMatch_FAT_'):
        require(len(markers) == 1, 'Expected one complete transfer marker')
    require(not markers & media, 'A marker is also inventoried media')
    known = media | markers | history | {manifest, CHAIN}
    containers = {p.as_posix() for name in known for p in Path(name).parents}
    require(set(dirs) == containers, 'Unexpected directory')
    companions = set()
    for name in parsed['companions']:
        if name in known:
            continue  # An inventoried companion is always verified as media.
        peer = Path(name).with_name(Path(name).name[2:]).as_posix()
        require(peer in known | containers, f'Unrelated companion {name!r}')
        companions.add(name)
    require(set(files) == known | companions, f'Unexpected file(s) {sorted(set(files) - known - companions)!r}')
    # The reference already treats the history directory specially.
    excluded = sorted(markers | {n for n in companions if not n.startswith('ascmhl/')})
    facts = {}
    for name in sorted(set(files) - media):
        raw = bounded(root / name)
        facts[name] = [len(raw), hashlib.sha256(raw).hexdigest()]
    require((files, dirs) == inventory(root), 'Handoff changed during inspection')
    record = {'version': 1, 'reference': REFERENCE_COMMIT, 'metadata': facts, 'mediaCount': len(media)}
    return record, media, excluded, (files, dirs)


def audit(reference, fixture, root, tools, previous=None):
    record, media, excluded, before = inspect(reference, fixture, root, tools)
    require(previous is None or record == previous, 'Metadata or inventory differs from the independent record')
    runner, _, cli, debug, _ = tools
    for tool, flags, prefix in [(debug, ['verify', '-v'], str(root)), (cli, ['diff'], '')]:
        raw = runner.invoke(tool, [*flags, str(root)])
        print(f'Unfiltered {flags[0]} exit {raw.exit_code}', file=sys.stderr)
        require(raw.exit_code == (21 if excluded else 0), f'Unexpected unfiltered {flags[0]} result')
        result = raw
        if excluded:
            reported = {line.split('found new file ', 1)[1] for line in raw.output.splitlines()
                        if 'found new file ' in line}
            require(reported == set(excluded), 'Reference inventory differs from approved exceptions')
            options = [arg for name in excluded for arg in ('-i', prefix + '/' + name)]
            result = runner.invoke(tool, [*flags, *options, str(root)])
        require(result.exit_code == 0, f'Reference {flags[0]} failed ({result.exit_code})')
        if flags[0] == 'verify':
            lines = result.output.splitlines()
            verified = {line.split(' of file ', 1)[1][:-4] for line in lines
                        if ' of file ' in line and line.endswith(': OK')}
            require(verified == media, 'Reference did not confirm every media path')
    require(before == inventory(root), 'Handoff changed during verification')
    print(f'ASC MD5 matched {len(media)} media file(s). Metadata exceptions {excluded!r}. '
          'No whole-card clearance.', file=sys.stderr)
    return record


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('reference', 'fixture', 'root'):
        parser.add_argument(name, type=Path)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--record', action='store_true')
    mode.add_argument('--check', type=Path)
    args = parser.parse_args()
    require(not args.root.is_symlink(), 'Do not use a linked root')
    root = args.root.resolve(strict=True)
    reference = args.reference.resolve(strict=True)
    fixture = args.fixture.resolve(strict=True)
    require(not reference.is_relative_to(root) and not fixture.is_relative_to(root), 'Keep tools outside the backup')
    previous = None
    if args.check:
        require(args.check.resolve(strict=True).stat().st_dev != root.stat().st_dev,
                'Keep the record on a separate volume')
        previous = json.loads(bounded(args.check))
        require(isinstance(previous, dict), 'Missing local record')
    record = audit(reference, fixture, root, reference_tools(reference), previous)
    if args.record:
        print(json.dumps(record, sort_keys=True))


if __name__ == '__main__':
    main()
