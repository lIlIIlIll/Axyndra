#!/usr/bin/env python3
"""Package one compiled Workspace plugin with its pinned engine and Cangjie libraries."""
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
LOCK = json.loads((ROOT / 'engine.lock.json').read_text())


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def validate(arguments):
    output = arguments.output.resolve()
    if output.exists():
        raise ValueError('output must be a new directory; existing packages are never merged or deleted')
    for path, expected, label in [
        (arguments.engine, LOCK['binary_sha256'], 'engine'),
        (arguments.engine_license, LOCK['license_sha256'], 'engine license'),
        (ROOT / 'licenses/ripgrep-COPYING.txt', LOCK['copying_sha256'], 'COPYING'),
        (ROOT / 'licenses/ripgrep-UNLICENSE.txt', LOCK['unlicense_sha256'], 'UNLICENSE'),
    ]:
        if not path.is_file() or digest(path) != expected:
            raise ValueError(f'{label} does not match engine.lock.json')
    version = subprocess.check_output([str(arguments.engine.resolve()), '--version'], text=True).strip()
    if not re.fullmatch(r"ripgrep " + re.escape(LOCK["version"]) + r"(?: \(rev [0-9a-f]+\))?", version.splitlines()[0]):
        raise ValueError('engine version does not match its lock')


def dependencies(binary, environment=None):
    result = subprocess.run(['ldd', str(binary)], env=environment, text=True, capture_output=True)
    if result.returncode:
        if any(label in (result.stdout + result.stderr) for label in ['not a dynamic executable', 'statically linked']):
            return
        raise ValueError('ldd could not inspect dependency closure: ' + binary.name)
    if 'not found' in result.stdout:
        raise ValueError(f'unresolved dependency in {binary.name}: {result.stdout}')
    for line in result.stdout.splitlines():
        match = re.match(r'\s*(\S+)\s+=>\s+(/.+?)\s+\(0x[0-9a-f]+\)', line)
        if match:
            yield match.group(1), Path(match.group(2)).resolve()
            continue
        match = re.match(r'\s*(/.+?)\s+\(0x[0-9a-f]+\)', line)
        if match:
            resolved = Path(match.group(1)).resolve()
            yield resolved.name, resolved


def system_library(path):
    return any(path.is_relative_to(prefix) for prefix in [Path('/lib'), Path('/lib64'), Path('/usr/lib'), Path('/usr/lib64')])


def package(arguments):
    if not arguments.binary or not arguments.binary.is_file():
        raise ValueError('compiled plugin is missing; run build-package.sh without --skip-build')
    if not arguments.sdk_root or not (arguments.sdk_root / 'LICENSE').is_file():
        raise ValueError('SDK runtime license is required')
    output = arguments.output.resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.workspace-package-', dir=output.parent) as temporary:
        stage = Path(temporary)
        for name in ['bin', 'lib', 'licenses']:
            (stage / name).mkdir()
        plugin = stage / 'bin/workspace-plugin'
        engine = stage / 'bin/rg'
        shutil.copy2(arguments.binary, plugin)
        shutil.copy2(arguments.engine, engine)
        plugin.chmod(0o755)
        engine.chmod(0o755)
        shutil.copy2(ROOT / 'axyndra.plugin.json', stage / 'axyndra.plugin.json')
        shutil.copy2(ROOT / 'engine.lock.json', stage / 'engine.lock.json')
        shutil.copy2(arguments.engine_license, stage / 'licenses/ripgrep-MIT.txt')
        for license_name in ['ripgrep-COPYING.txt', 'ripgrep-UNLICENSE.txt']:
            shutil.copy2(ROOT / 'licenses' / license_name, stage / 'licenses' / license_name)
        shutil.copy2(arguments.sdk_root / 'LICENSE', stage / 'licenses/cangjie-runtime.txt')
        shutil.copy2(REPOSITORY / 'LICENSE', stage / 'licenses/axyndra.txt')
        if (REPOSITORY / 'NOTICE').is_file():
            shutil.copy2(REPOSITORY / 'NOTICE', stage / 'licenses/axyndra-NOTICE.txt')

        queue = [plugin, engine]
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
        clean_environment = os.environ.copy()
        clean_environment.pop('LD_LIBRARY_PATH', None)
        for binary in [plugin, engine, *(stage / 'lib').iterdir()]:
            for name, resolved in dependencies(binary, clean_environment):
                if not system_library(resolved) and not resolved.is_relative_to(stage):
                    raise ValueError(f'packaged dependency still escapes package: {name}')
        if digest(engine) != LOCK['binary_sha256']:
            raise ValueError('pinned engine bytes changed while packaging')
        provenance = {
            'schema_version': 1, 'platform': LOCK['platform'],
            'source_binary_sha256': digest(arguments.binary),
            'plugin_sha256': digest(plugin), 'engine': LOCK,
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
    parser.add_argument('--engine', type=Path, required=True)
    parser.add_argument('--engine-license', type=Path, required=True)
    parser.add_argument('--binary', type=Path)
    parser.add_argument('--sdk-root', type=Path)
    parser.add_argument('--validate', action='store_true')
    arguments = parser.parse_args()
    try:
        validate(arguments)
        if not arguments.validate:
            package(arguments)
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        parser.exit(1, f'Workspace package failed: {error}\n')


if __name__ == '__main__':
    main()
