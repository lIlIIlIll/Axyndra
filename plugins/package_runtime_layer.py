#!/usr/bin/env python3
"""Emit and verify the optional shared-runtime marker for native packages.

A package becomes an ``axyndra-package-tree-v3`` package only when it carries
``axyndra.runtime-layer.json`` at its root. The marker names the shared
runtime members (``lib/<basename>``) and the one version-local entrypoint
(``bin/<basename>``) that the host measures through fs-verity instead of
re-hashing on every request. The marker is packaging metadata: it never grants
authority, and every digest used for the v3 tree framing is recomputed here
from the actual current bytes.

This module lives beside the plugin packagers so an independently relocated
plugin source tree can copy it next to itself instead of depending on the
repository's ``scripts`` directory.

The fs-verity SHA-256 file digest is the SHA-256 of the 256-byte fsverity
descriptor (version 1, SHA-256, 4096-byte blocks, no salt) whose root hash is
the Merkle tree over zero-padded 4096-byte data blocks and 4096-byte upper
level nodes (at most 128 child hashes per node).
"""
import argparse
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import stat
import struct
import sys

RUNTIME_LAYER_REPOSITORY = Path(__file__).resolve().parents[1]

RUNTIME_LAYER_MARKER = 'axyndra.runtime-layer.json'
RUNTIME_LAYER_SCHEMA = 'axyndra.runtime-layer/v1'
RUNTIME_LAYER_MAX_LIBRARIES = 128
RUNTIME_LAYER_MAX_BYTES = 268435456
RUNTIME_LAYER_BLOCK_BYTES = 4096
RUNTIME_LAYER_MAX_MARKER_BYTES = 1048576
RUNTIME_LAYER_ROW_FIELDS = ('path', 'bytes', 'executable', 'verity_sha256')
FS_IOC_MEASURE_VERITY = 0xC0046686
FS_IOC_ENABLE_VERITY = 0x40806685
_HEX = frozenset('0123456789abcdef')


def package_tree_files(root):
    """Every regular package file, with the host's walk bounds.

    The walk is shared with the legacy v2 digest so both formats see exactly
    the same file set: root-relative ``.git``/``.hg``/``.svn`` entries are
    skipped, symlinks and special files are refused, and the same depth, file
    count and 256 MiB bounds apply.
    """
    root = Path(root)
    if root.is_symlink() or not root.is_dir():
        raise ValueError('package root must be a real directory')
    files = []
    total = 0

    def visit(directory, depth):
        nonlocal total
        if depth > 64:
            raise ValueError('package depth exceeds the host bound')
        for path in directory.iterdir():
            relative = path.relative_to(root).as_posix()
            if relative in {'.git', '.hg', '.svn'}:
                continue
            info = path.lstat()
            if stat.S_ISLNK(info.st_mode):
                raise ValueError('package symlink is forbidden')
            if stat.S_ISDIR(info.st_mode):
                visit(path, depth + 1)
            elif stat.S_ISREG(info.st_mode):
                total += info.st_size
                if len(files) >= 10000 or total > RUNTIME_LAYER_MAX_BYTES:
                    raise ValueError('package file or byte bound exceeded')
                files.append((relative, path, info.st_size))
            else:
                raise ValueError('package special file is forbidden')

    visit(root, 0)
    return files


def _descriptor_digest(data_size, root_hash):
    descriptor = (struct.pack('<BBBB', 1, 1, 12, 0) + b'\0' * 4 +
                  struct.pack('<Q', data_size) + root_hash.ljust(64, b'\0') +
                  b'\0' * (32 + 144))
    return hashlib.sha256(descriptor).hexdigest()


def fsverity_digest_file(path):
    """Compute the fs-verity SHA-256 file digest of the actual current bytes.

    The file is read once in 4096-byte blocks under a bounded size check; an
    inode/size/mtime change during the read is rejected rather than described.
    """
    path = Path(path)
    before = path.lstat()
    if not stat.S_ISREG(before.st_mode) or stat.S_ISLNK(before.st_mode):
        raise ValueError('runtime layer member must be a regular file')
    size = before.st_size
    if size < 0 or size > RUNTIME_LAYER_MAX_BYTES:
        raise ValueError('runtime layer member exceeds the 256 MiB digest limit')
    level = bytearray()
    actual = 0
    with path.open('rb') as stream:
        while True:
            block = stream.read(RUNTIME_LAYER_BLOCK_BYTES)
            if not block:
                break
            actual += len(block)
            if actual > size:
                raise ValueError('runtime layer member changed while hashing')
            if len(block) < RUNTIME_LAYER_BLOCK_BYTES:
                block += b'\0' * (RUNTIME_LAYER_BLOCK_BYTES - len(block))
            level += hashlib.sha256(block).digest()
    after = path.lstat()
    if (path.is_symlink() or actual != size or
            (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns) !=
            (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns)):
        raise ValueError('runtime layer member changed while hashing')
    if size == 0:
        # The kernel stores an all-zero root hash for an empty verity file.
        root_hash = bytes(32)
    else:
        while len(level) > 32:
            next_level = bytearray()
            for offset in range(0, len(level), RUNTIME_LAYER_BLOCK_BYTES):
                node = bytes(level[offset:offset + RUNTIME_LAYER_BLOCK_BYTES])
                if len(node) < RUNTIME_LAYER_BLOCK_BYTES:
                    node += b'\0' * (RUNTIME_LAYER_BLOCK_BYTES - len(node))
                next_level += hashlib.sha256(node).digest()
            level = next_level
        root_hash = bytes(level)
    return _descriptor_digest(size, root_hash)


def kernel_verity_digest(path):
    """Measure the kernel fs-verity digest of one sealed file.

    Raises OSError with ENODATA when the file is not sealed, and ENOTTY /
    EOPNOTSUPP when the filesystem cannot implement fs-verity.
    """
    descriptor = os.open(path, os.O_RDONLY | os.O_CLOEXEC)
    try:
        buffer = bytearray(4 + 64)
        struct.pack_into('<HH', buffer, 0, 1, 64)
        fcntl.ioctl(descriptor, FS_IOC_MEASURE_VERITY, buffer)
        algorithm, digest_size = struct.unpack_from('<HH', buffer, 0)
        if algorithm != 1 or digest_size != 32:
            raise ValueError('kernel returned a non-SHA-256 fs-verity digest')
        return bytes(buffer[4:4 + digest_size]).hex()
    finally:
        os.close(descriptor)


def enable_kernel_verity(path):
    """Seal one existing file with the kernel (test and inspection helper)."""
    argument = (struct.pack('<IIIIQIIQ', 1, 1, RUNTIME_LAYER_BLOCK_BYTES, 0, 0, 0, 0, 0) +
                b'\0' * 88)
    descriptor = os.open(path, os.O_RDONLY | os.O_CLOEXEC)
    try:
        fcntl.ioctl(descriptor, FS_IOC_ENABLE_VERITY, argument)
    finally:
        os.close(descriptor)


def _kernel_agreement(path, computed):
    """Cross-check an unsealed Merkle digest against the kernel when it can.

    A file that is already fs-verity sealed has a kernel digest of the same
    actual bytes; if the filesystem cannot answer (ENODATA, ENOTTY,
    EOPNOTSUPP, ENOSYS) the locally computed construction remains the only
    measurement, which is exactly the value the kernel would later report.
    """
    try:
        measured = kernel_verity_digest(path)
    except OSError as error:
        if error.errno in {errno.ENODATA, errno.ENOTTY, errno.EOPNOTSUPP, errno.ENOSYS}:
            return
        raise ValueError('fs-verity measurement failed for ' + str(path) + ': ' + error.strerror)
    if measured != computed:
        raise ValueError('computed fs-verity digest differs from the kernel measurement: ' + str(path))


def _digest_text(value, field):
    if not isinstance(value, str) or len(value) != 64 or any(c not in _HEX for c in value):
        raise ValueError('runtime layer digest must be 64 lower-case hexadecimal characters: ' + field)
    return value


def _bounded_member_path(value, prefix):
    if not isinstance(value, str) or not value.startswith(prefix) or len(value) == len(prefix):
        raise ValueError('runtime layer member path must be ' + prefix + '<basename>')
    suffix = value[len(prefix):]
    if '/' in suffix or '\\' in suffix or '\0' in suffix or suffix in {'.', '..'} or len(value.encode()) > 4096:
        raise ValueError('runtime layer member path must be ' + prefix + '<basename>')
    return value


def _member_row(value):
    if not isinstance(value, dict):
        raise ValueError('runtime layer row must be an object')
    extra = sorted(set(value) - set(RUNTIME_LAYER_ROW_FIELDS))
    if extra:
        raise ValueError('runtime layer row contains an unsupported field: ' + extra[0])
    missing = sorted(set(RUNTIME_LAYER_ROW_FIELDS) - set(value))
    if missing:
        raise ValueError('runtime layer row is missing its ' + missing[0])
    bounded = value['bytes']
    if type(bounded) is not int or bounded < 0 or bounded > RUNTIME_LAYER_MAX_BYTES:
        raise ValueError('runtime layer member bytes must be a bounded integer')
    if type(value['executable']) is not bool:
        raise ValueError('runtime layer member executable flag must be a boolean')
    _digest_text(value['verity_sha256'], 'verity_sha256')
    return value


def _manifest_entrypoint(root):
    manifest_path = Path(root) / 'axyndra.plugin.json'
    try:
        manifest = json.loads(manifest_path.read_text(encoding='utf8'))
    except (OSError, ValueError) as error:
        raise ValueError('runtime layer package has no readable native manifest: ' + str(error))
    if not isinstance(manifest, dict) or manifest.get('entry_kind') != 'native-executable':
        raise ValueError('runtime layer packages must declare entry_kind native-executable')
    return _bounded_member_path(manifest.get('entrypoint'), 'bin/')


def _declared_layout(root, paths):
    entrypoint = _manifest_entrypoint(root)
    libraries = [path for path in paths if path.startswith('lib/')]
    for path in libraries:
        if '/' in path[len('lib/'):]:
            raise ValueError('runtime layer libraries must be listed as lib/<basename>: ' + path)
    libraries.sort(key=lambda value: value.encode())
    return entrypoint, libraries


def runtime_layer_members(root, paths):
    """Validate the marker and return its proven member set.

    ``paths`` is the package-relative regular file list from
    :func:`package_tree_files`. Every declared member is measured from its
    actual bytes; the declared digest is only compared, never used.
    """
    root = Path(root)
    marker_path = root / RUNTIME_LAYER_MARKER
    if RUNTIME_LAYER_MARKER not in paths:
        raise ValueError('runtime layer marker does not exist as a regular file')
    info = marker_path.lstat()
    if not stat.S_ISREG(info.st_mode) or stat.S_ISLNK(info.st_mode):
        raise ValueError('runtime layer marker must be a regular file')
    if info.st_size > RUNTIME_LAYER_MAX_MARKER_BYTES:
        raise ValueError('runtime layer marker exceeds the 1 MiB limit')
    try:
        marker = json.loads(marker_path.read_text(encoding='utf8'))
    except (OSError, ValueError) as error:
        raise ValueError('runtime layer marker is not valid JSON: ' + str(error))
    if not isinstance(marker, dict):
        raise ValueError('runtime layer marker must be an object')
    extra = sorted(set(marker) - {'schema', 'libraries', 'entrypoint'})
    if extra:
        raise ValueError('runtime layer marker contains an unsupported field: ' + extra[0])
    if set(marker) != {'schema', 'libraries', 'entrypoint'}:
        raise ValueError('runtime layer marker must contain exactly schema, libraries and entrypoint')
    if marker.get('schema') != RUNTIME_LAYER_SCHEMA:
        raise ValueError('runtime layer marker schema must be ' + RUNTIME_LAYER_SCHEMA)
    declared = marker.get('libraries')
    if not isinstance(declared, list):
        raise ValueError('runtime layer libraries must be an array of at most 128 rows')
    if len(declared) > RUNTIME_LAYER_MAX_LIBRARIES:
        raise ValueError('runtime layer libraries must be an array of at most 128 rows')
    total = 0
    rows = {}
    ordered = []
    previous = None
    for value in declared:
        row = _member_row(value)
        path = _bounded_member_path(row['path'], 'lib/')
        if path != row['path']:
            raise ValueError('runtime layer member path must be lib/<basename>')
        if previous is not None and previous.encode() >= path.encode():
            raise ValueError('runtime layer libraries must be sorted by unique path')
        previous = path
        total += row['bytes']
        if total > RUNTIME_LAYER_MAX_BYTES:
            raise ValueError('runtime layer members exceed the 256 MiB digest limit')
        rows[path] = row
        ordered.append(path)
    entry = marker.get('entrypoint')
    if not isinstance(entry, dict):
        raise ValueError('runtime layer entrypoint must be one object row')
    entry = _member_row(entry)
    entry_path = _bounded_member_path(entry['path'], 'bin/')
    if entry_path != entry['path']:
        raise ValueError('runtime layer entrypoint path must be bin/<native entrypoint basename>')
    if not entry['executable']:
        raise ValueError('runtime layer entrypoint must be executable')
    if entry_path in rows:
        raise ValueError('runtime layer marker lists the entrypoint as a library too')
    total += entry['bytes']
    if total > RUNTIME_LAYER_MAX_BYTES:
        raise ValueError('runtime layer members exceed the 256 MiB digest limit')
    entrypoint, libraries = _declared_layout(root, paths)
    if entry_path != entrypoint:
        raise ValueError('runtime layer marker entrypoint does not match the native manifest entrypoint')
    declared_set = set(ordered)
    actual_set = set(libraries)
    for path in sorted(declared_set - actual_set, key=lambda value: value.encode()):
        raise ValueError('runtime layer marker names a library that is not a package file: ' + path)
    for path in sorted(actual_set - declared_set, key=lambda value: value.encode()):
        raise ValueError('runtime layer package contains an unlisted file under lib/: ' + path)
    members = {}
    for path in ordered + [entry_path]:
        row = rows.get(path, entry)
        if path not in paths:
            raise ValueError('runtime layer marker entrypoint is not a regular package file: ' + path)
        member_path = root / path
        member_info = member_path.lstat()
        if not stat.S_ISREG(member_info.st_mode) or stat.S_ISLNK(member_info.st_mode):
            raise ValueError('runtime layer member must be a regular file: ' + path)
        executable = os.access(member_path, os.X_OK)
        if member_info.st_size != row['bytes'] or executable != row['executable']:
            raise ValueError('runtime layer marker size or mode differs from the actual member: ' + path)
        digest = fsverity_digest_file(member_path)
        _kernel_agreement(member_path, digest)
        if digest != row['verity_sha256']:
            raise ValueError('runtime layer marker digest differs from the actual member bytes: ' + path)
        members[path] = dict(path=path, bytes=member_info.st_size, executable=executable,
                             verity_sha256=digest,
                             identity=(member_info.st_dev, member_info.st_ino,
                                       member_info.st_size, member_info.st_mtime_ns))
    return members


def prepare_runtime_layer(root):
    """Write the marker for one fully staged native package.

    This is the explicit release-packaging preparation step: it is the only
    function here that writes, it never rewrites an existing marker, and it
    derives every row from the actual staged bytes.
    """
    root = Path(root)
    files = package_tree_files(root)
    marker_path = root / RUNTIME_LAYER_MARKER
    if marker_path.exists() or marker_path.is_symlink():
        raise ValueError('runtime layer marker already exists')
    paths = [relative for relative, _, _ in files]
    entrypoint, libraries = _declared_layout(root, paths)
    if entrypoint not in paths:
        raise ValueError('runtime layer entrypoint is not a regular package file: ' + entrypoint)
    rows = []
    for path in libraries:
        rows.append(_prepared_row(root, path))
    entry = _prepared_row(root, entrypoint)
    payload = {'schema': RUNTIME_LAYER_SCHEMA, 'libraries': rows, 'entrypoint': entry}
    encoded = (json.dumps(payload, ensure_ascii=False, indent=2) + '\n').encode('utf8')
    descriptor = os.open(marker_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC, 0o644)
    try:
        os.fchmod(descriptor, 0o644)
        written = 0
        while written < len(encoded):
            written += os.write(descriptor, encoded[written:])
            if written > len(encoded):
                raise ValueError('runtime layer marker write exceeded its bytes')
    finally:
        os.close(descriptor)
    return marker_path


def _prepared_row(root, path):
    member_path = Path(root) / path
    info = member_path.lstat()
    if not stat.S_ISREG(info.st_mode) or stat.S_ISLNK(info.st_mode):
        raise ValueError('runtime layer member must be a regular file: ' + path)
    digest = fsverity_digest_file(member_path)
    _kernel_agreement(member_path, digest)
    return dict(path=path, bytes=info.st_size,
                executable=os.access(member_path, os.X_OK),
                verity_sha256=digest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--package', type=Path, help='staged package directory')
    parser.add_argument('--verify', action='store_true',
                        help='validate the marker and print the v3 tree digest without writing')
    parser.add_argument('--measure', type=Path, help='print the kernel fs-verity digest of one sealed file')
    arguments = parser.parse_args()
    if arguments.measure is not None:
        if arguments.package is not None or arguments.verify:
            parser.error('--measure must be used alone')
        print(kernel_verity_digest(arguments.measure))
        return 0
    if arguments.package is None:
        parser.error('--package is required')
    package = arguments.package.resolve()
    try:
        if arguments.verify:
            sys.path.insert(0, str(RUNTIME_LAYER_REPOSITORY / 'scripts'))
            from package_distribution import package_digest
            print(package_digest(package))
        else:
            prepare_runtime_layer(package)
    except (ValueError, OSError) as error:
        parser.exit(1, 'runtime layer failed: ' + str(error) + '\n')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
