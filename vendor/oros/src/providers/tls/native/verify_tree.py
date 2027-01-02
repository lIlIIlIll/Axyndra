#!/usr/bin/env python3
"""Verify a private source snapshot against the pinned AWS-LC Git tree."""
import hashlib
import os
from pathlib import Path
import stat
import sys

TREE = 'ae54cd9455f9630451d505855afe808a9f028b25'


def object_hash(kind, data):
    return hashlib.sha1(kind + b' ' + str(len(data)).encode('ascii') + b'\0' + data).digest()


def git_tree(path, root):
    entries = []
    for entry in path.iterdir():
        mode = entry.lstat().st_mode
        name = os.fsencode(entry.name)
        if stat.S_ISDIR(mode):
            oid, perm, order = git_tree(entry, root), b'40000', name + b'/'
        elif stat.S_ISLNK(mode):
            target = entry.readlink()
            if target.is_absolute() or not entry.resolve(strict=True).is_relative_to(root):
                raise ValueError('link escapes source tree: ' + str(entry.relative_to(root)))
            oid, perm, order = object_hash(b'blob', os.fsencode(os.readlink(entry))), b'120000', name
        elif stat.S_ISREG(mode):
            oid = object_hash(b'blob', entry.read_bytes())
            perm, order = (b'100755' if mode & stat.S_IXUSR else b'100644'), name
        else:
            raise ValueError('unexpected source entry: ' + str(entry.relative_to(root)))
        entries.append((order, perm + b' ' + name + b'\0' + oid))
    return object_hash(b'tree', b''.join(data for _, data in sorted(entries)))


if __name__ == '__main__':
    root = Path(sys.argv[1]).resolve(strict=True)
    actual = git_tree(root, root).hex()
    if actual != TREE:
        raise SystemExit('refusing AWS-LC tree ' + actual + ', expected ' + TREE)
    print(actual)
