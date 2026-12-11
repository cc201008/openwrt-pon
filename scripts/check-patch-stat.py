#!/usr/bin/env python3
#
# Check that a patch's diffstat header matches the file sections that are
# actually present in the patch body.
#
# This catches patches that were truncated while editing/rebasing: GNU patch
# happily applies the remaining hunks and exits 0, so "patch applies" is not
# enough.  A missing file section is invisible to hunk accounting and to the
# offset/fuzz checks.
#
# Usage: check-patch-stat.py <patch> [...]
# Exit:  0 = consistent (or no diffstat header), 1 = missing file section(s)

import os
import re
import sys

STAT_RE = re.compile(r'^\s+(\S.*?)\s+\|\s+(\d+)\s*[+\-]*\s*$')


def normalize(path):
    path = path.strip()
    if path.startswith('a/') or path.startswith('b/'):
        path = path[2:]
    path = path.replace('//', '/')
    return path


def strip_suffix_ellipsis(path):
    """Return the path itself plus a suffix variant for '.../foo/bar'."""
    out = {path}
    if path.startswith('.../'):
        out.add(path[4:])
    return out


def stat_variants(entry):
    """Expand a diffstat entry to the old/new paths it can refer to."""
    entry = entry.strip()
    # git abbreviates long rename entries; a stray closing brace without an
    # opening one is a truncated rename entry, not a real path component.
    if entry.endswith('}') and '{' not in entry:
        entry = entry[:-1].rstrip()
    variants = set()
    if '{' in entry and '}' in entry:
        pre, rest = entry.split('{', 1)
        mid, post = rest.split('}', 1)
        if ' => ' in mid:
            old, new = mid.split(' => ', 1)
            variants.add(normalize(pre + old + post))
            variants.add(normalize(pre + new + post))
        else:
            variants.add(normalize(entry))
    elif ' => ' in entry:
        old, new = entry.split(' => ', 1)
        variants.add(normalize(old))
        variants.add(normalize(new))
    else:
        variants.add(normalize(entry))

    out = set()
    for v in variants:
        out.update(strip_suffix_ellipsis(v))
    return out


def parse_patch(path):
    with open(path, errors='replace') as f:
        lines = f.read().splitlines()

    # The diffstat block is everything before the first real file section.
    stat = []
    first_diff = len(lines)
    i = 0
    while i < len(lines):
        if (lines[i].startswith('--- ') and i + 1 < len(lines)
                and lines[i + 1].startswith('+++ ')):
            first_diff = i
            break
        i += 1
    for line in lines[:first_diff]:
        m = STAT_RE.match(line)
        if m:
            stat.append(m.group(1).strip())

    actual = set()
    commented = set()
    i = 0
    while i < len(lines):
        line = lines[i]
        if line.startswith('# --- a/') or line.startswith('# --- '):
            # commented-out file section (used by OpenWrt to disable hunks)
            p = line[2:].strip()
            if p.startswith('--- '):
                p = p[4:].strip()
                if p.startswith('a/') or p.startswith('b/'):
                    p = p[2:]
                if p != '/dev/null':
                    commented.add(normalize(p.split('\t')[0]))
        if line.startswith('diff --git '):
            # Covers renames and binary patches that have no ---/+++ pair.
            m = re.match(r'^diff --git a/(.*?) b/(.*)$', line)
            if m:
                actual.add(normalize(m.group(1)))
                actual.add(normalize(m.group(2)))
        if (line.startswith('--- ') and i + 1 < len(lines)
                and lines[i + 1].startswith('+++ ')):
            a = line[4:].strip().split('\t')[0]
            b = lines[i + 1][4:].strip().split('\t')[0]
            if a == '/dev/null':
                fname = b
            elif b == '/dev/null':
                fname = a
            else:
                fname = a
            fname = normalize(fname)
            if fname != '/dev/null':
                actual.add(fname)
            i += 2
            continue
        i += 1

    known = actual | commented
    missing = []
    for entry in stat:
        variants = stat_variants(entry)
        if not any(matches(v, known) for v in variants):
            missing.append((entry, sorted(variants)))
    return missing


def matches(variant, known):
    for k in known:
        if variant == k:
            return True
        if k.endswith('/' + variant) or variant.endswith('/' + k):
            return True
    return False


def main(argv):
    if len(argv) < 2:
        print('usage: check-patch-stat.py <patch> [...]', file=sys.stderr)
        return 2
    failed = False
    for patch in argv[1:]:
        if not os.path.isfile(patch):
            print(f'{patch}: not a file', file=sys.stderr)
            failed = True
            continue
        try:
            missing = parse_patch(patch)
        except OSError as e:
            print(f'{patch}: {e}', file=sys.stderr)
            failed = True
            continue
        for entry, variants in missing:
            print(f'{patch}: stat-only file (no diff section): {entry!r} '
                  f'(variants: {variants})')
            failed = True
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
