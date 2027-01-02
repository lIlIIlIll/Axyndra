"""Copy the genuine licenses for the relocated host and bundled SDK libraries.

The separate provenance records exact license bytes only. It does not grant
runtime authority or certify that the host was built from a particular tree.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
from package_host_provenance import digest

PINNED_AWS_LC_LICENSES = {
    'oros/aws-lc/LICENSE': '977c541bd25ffe36975dde25c028c0cd15ddf3d08243983b58e8a6a3d9447523',
    'oros/aws-lc/NOTICE': 'f97c469fa666b51b3dae2e1530504a5ee73bbf47b980aa76746d26c271dd591d',
}


def resolve_aws_lc_package_dir(explicit_dir=None):
    if explicit_dir is not None:
        return Path(explicit_dir)
    if env_pkg := os.environ.get('OROS_TLS_PACKAGE_DIR'):
        return Path(env_pkg)
    if env_lib := os.environ.get('OROS_TLS_NATIVE_DIR'):
        return Path(env_lib).parent
    return None


def publish(root, sdk_root, stdx_root, repository_license, oros_tls_package_dir=None):
    root, sdk_root, stdx_root = Path(root), Path(sdk_root), Path(stdx_root)
    if root.is_symlink() or not root.is_dir():
        raise ValueError('host license output must be a real directory')
    binary = root / 'bin/axyndra'
    binary_before = digest(binary)
    vendor = Path(repository_license).parent / 'vendor'
    source_files = {
        'cangjie/LICENSE': sdk_root / 'LICENSE',
        'stdx/LICENSE': stdx_root.parent.parent / 'LICENSE',
        'stdx/Open_Source_Software_Notice.docx': stdx_root.parent.parent / 'Open_Source_Software_Notice.docx',
        'axyndra/LICENSE': Path(repository_license),
        'oros/LICENSE': vendor / 'oros/LICENSE',
        'oros/THIRD_PARTY_NOTICES.md': vendor / 'oros/THIRD_PARTY_NOTICES.md',
        'oros/third_party/yjson/LICENSE': vendor / 'oros/third_party/yjson/LICENSE',
        'oros/third_party/public_suffix/LICENSE.MPL-2.0': vendor / 'oros/third_party/public_suffix/LICENSE.MPL-2.0',
        'oros/third_party/rfc7541/LICENSE': vendor / 'oros/third_party/rfc7541/LICENSE',
        'llm4cj/LICENSE': vendor / 'llm4cj/LICENSE',
    }
    tls_pkg = resolve_aws_lc_package_dir(oros_tls_package_dir)
    if tls_pkg is not None:
        source_files['oros/aws-lc/LICENSE'] = tls_pkg / 'licenses/aws-lc/LICENSE'
        source_files['oros/aws-lc/NOTICE'] = tls_pkg / 'licenses/aws-lc/NOTICE'
    frozen = {name: digest(path) for name, path in source_files.items()}
    if tls_pkg is not None:
        for name, expected in PINNED_AWS_LC_LICENSES.items():
            if frozen[name] != expected:
                raise ValueError(f'{name} digest mismatch: got {frozen[name]}, expected {expected}')
    destination = root / 'licenses'
    if destination.exists() or destination.is_symlink() or (root / 'license-provenance.json').exists():
        raise ValueError('host licenses must be copied into a fresh output')
    destination.mkdir()
    copied = {}
    for name, source in sorted(source_files.items()):
        target = destination / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, target)
        if digest(target) != frozen[name] or digest(source) != frozen[name]:
            raise ValueError('host license bytes changed during copying')
        copied[name] = frozen[name]
    if digest(binary) != binary_before or any(digest(path) != frozen[name] for name, path in source_files.items()):
        raise ValueError('host or original license bytes changed before publication')
    value = dict(schema='axyndra.actual-host-license-copies/v1',
        packaged_binary_sha256=binary_before,
        source_files={str(path): frozen[name] for name, path in source_files.items()},
        license_files=copied, actual_build_claim=False)
    with (root / 'license-provenance.json').open('x', encoding='utf-8', newline='\n') as stream:
        stream.write(json.dumps(value, indent=2) + '\n')
    return value


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, required=True)
    parser.add_argument('--sdk-root', type=Path, required=True)
    parser.add_argument('--stdx-root', type=Path, required=True)
    parser.add_argument('--repository-license', type=Path, required=True)
    parser.add_argument('--oros-tls-package-dir', type=Path, default=None)
    args = parser.parse_args()
    publish(args.root, args.sdk_root, args.stdx_root, args.repository_license, args.oros_tls_package_dir)
