#!/usr/bin/env python3
"""Bundle the independent Eval endpoint and its Cangjie runtime closure."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent
REPOSITORY = ROOT.parents[1]
sys.path.insert(0, str(ROOT.parent))
from package_runtime_layer import prepare_runtime_layer


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def runner_provenance():
    evidence = json.loads((ROOT / 'runners/extraction.json').read_text())
    expected = {'python.py', 'javascript.mjs', 'ruby.rb', 'julia.jl'}
    if set(evidence['runners']) != expected or not re.fullmatch('[0-9a-f]{40}', evidence['source_commit']):
        raise ValueError('runner extraction inventory is invalid')
    for name, record in evidence['runners'].items():
        if digest(ROOT / 'runners' / name) != record['packaged_sha256']:
            raise ValueError(f'runner differs from reviewed extraction provenance: {name}')
    return evidence


def dependencies(binary, environment=None):
    result = subprocess.run(['ldd', str(binary)], env=environment, text=True, capture_output=True, check=True)
    if 'not found' in result.stdout:
        raise ValueError(f'unresolved dependency in {binary.name}: {result.stdout}')
    for line in result.stdout.splitlines():
        match = re.match(r'\s*(\S+)\s+=>\s+(/.+?)\s+\(0x[0-9a-f]+\)', line)
        if match:
            yield match.group(1), Path(match.group(2)).resolve()
            continue
        match = re.match(r'\s*(/.+?)\s+\(0x[0-9a-f]+\)', line)
        if match:
            source = Path(match.group(1)).resolve()
            yield source.name, source


def system_library(path):
    return any(path.is_relative_to(prefix) for prefix in [Path('/lib'), Path('/lib64'), Path('/usr/lib'), Path('/usr/lib64')])


def stdx_notices(library_directory):
    if library_directory is None or not library_directory.is_dir():
        raise ValueError('the resolved StdX runtime library directory is required')
    directory = library_directory.resolve()
    # Supported StdX layouts put notices beside dynamic/stdx, or at one of
    # its two enclosing distribution directories. Never search arbitrary roots.
    for candidate in [directory, directory.parent, directory.parent.parent]:
        license_file = candidate / 'LICENSE'
        notice_file = candidate / 'Open_Source_Software_Notice.docx'
        if license_file.is_file() and notice_file.is_file():
            return license_file, notice_file
    raise ValueError('StdX LICENSE and Open_Source_Software_Notice.docx are required')


def package(arguments):
    extraction = runner_provenance()
    if not arguments.binary or not arguments.binary.is_file():
        raise ValueError('compiled plugin is missing; run build-package.sh without --skip-build')
    if not arguments.sdk_root or not (arguments.sdk_root / 'LICENSE').is_file():
        raise ValueError('SDK runtime license is required')
    stdx_license, stdx_notice = stdx_notices(arguments.stdx_root)
    output = arguments.output.resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.eval-package-', dir=output.parent) as temporary:
        stage = Path(temporary)
        for name in ['bin', 'lib', 'licenses', 'runners']:
            (stage / name).mkdir()
        plugin = stage / 'bin/eval-plugin'
        shutil.copy2(arguments.binary, plugin)
        plugin.chmod(0o755)
        shutil.copy2(ROOT / 'axyndra.plugin.json', stage / 'axyndra.plugin.json')
        for runner in ['python.py', 'javascript.mjs', 'ruby.rb', 'julia.jl']:
            shutil.copy2(ROOT / 'runners' / runner, stage / 'runners' / runner)
        shutil.copy2(ROOT / 'runners/extraction.json', stage / 'runners/extraction.json')
        shutil.copy2(ROOT / 'README.md', stage / 'README.md')
        shutil.copy2(arguments.sdk_root / 'LICENSE', stage / 'licenses/cangjie-runtime.txt')
        shutil.copy2(stdx_license, stage / 'licenses/cangjie-stdx.txt')
        shutil.copy2(stdx_notice, stage / 'licenses/cangjie-stdx-Open_Source_Software_Notice.docx')
        shutil.copy2(REPOSITORY / 'LICENSE', stage / 'licenses/axyndra.txt')
        if (REPOSITORY / 'NOTICE').is_file():
            shutil.copy2(REPOSITORY / 'NOTICE', stage / 'licenses/axyndra-NOTICE.txt')
        queue = [plugin]
        copied = {}
        required_system = set()
        while queue:
            current = queue.pop(0)
            for name, source in dependencies(current):
                if system_library(source):
                    required_system.add(name)
                    continue
                if name in copied:
                    if copied[name] != source and digest(source) != digest(stage / 'lib' / name):
                        raise ValueError(f'library name resolves to conflicting sources: {name}')
                    continue
                if len(copied) >= 128 or Path(name).name != name:
                    raise ValueError('unexpected dependency closure')
                destination = stage / 'lib' / name
                shutil.copy2(source, destination)
                copied[name] = source
                queue.append(destination)
        subprocess.run(['patchelf', '--set-rpath', '$ORIGIN/../lib', str(plugin)], check=True)
        for library in (stage / 'lib').iterdir():
            # System-only leaves need no package search path. Adding one can
            # expand an ELF by its large load alignment without changing code.
            has_bundled_dependency = any(not system_library(source) for _, source in dependencies(library))
            option = ['--set-rpath', '$ORIGIN'] if has_bundled_dependency else ['--remove-rpath']
            subprocess.run(['patchelf', *option, str(library)], check=True)
        clean = os.environ.copy()
        clean.pop('LD_LIBRARY_PATH', None)
        for binary in [plugin, *(stage / 'lib').iterdir()]:
            for name, resolved in dependencies(binary, clean):
                if not system_library(resolved) and not resolved.is_relative_to(stage):
                    raise ValueError(f'packaged dependency still escapes package: {name}')
        provenance = {
            'schema_version': 1, 'platform': 'linux-x86_64', 'version': '1.0.0',
            'runner_source_commit': extraction['source_commit'],
            'runner_source_file': extraction['source_file'],
            'runners_sha256': {p.name: digest(p) for p in sorted((stage / 'runners').iterdir())},
            'optional_backend_dependencies': ['selected Python 3, Bun, Ruby or Julia interpreter'],
            'source_binary_sha256': digest(arguments.binary), 'plugin_sha256': digest(plugin),
            'required_system_libraries': sorted(required_system),
            'bundled_libraries_sha256': {path.name: digest(path) for path in sorted((stage / 'lib').iterdir())},
            'bundled_licenses_sha256': {path.name: digest(path) for path in sorted((stage / 'licenses').iterdir())},
        }
        (stage / 'package-provenance.json').write_text(json.dumps(provenance, indent=2) + '\n')
        prepare_runtime_layer(stage)
        if sum(path.stat().st_size for path in stage.rglob('*') if path.is_file()) > 268435456:
            raise ValueError('package exceeds the host package byte limit')
        if output.exists():
            raise ValueError('output appeared during packaging; refusing to replace it')
        stage.rename(output)
    print(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--binary', type=Path)
    parser.add_argument('--sdk-root', type=Path)
    parser.add_argument('--stdx-root', type=Path)
    parser.add_argument('--validate', action='store_true')
    arguments = parser.parse_args()
    try:
        runner_provenance()
        if arguments.output.resolve().exists():
            raise ValueError('output must be a new directory; existing packages are never merged or deleted')
        if not arguments.validate:
            package(arguments)
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        parser.exit(1, f'Eval package failed: {error}\n')


if __name__ == '__main__':
    main()
