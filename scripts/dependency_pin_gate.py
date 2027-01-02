#!/usr/bin/env python3
"""Verify the reviewed Oros and model codec source closures, including standalone consumers."""

import hashlib
import os
import re
from pathlib import Path
import tomllib


PACKAGES = {
    'oros': 'vendor/oros/src/core',
    'oros_json_algorithms': 'vendor/oros/src/json/json_algorithms',
    'oros_linux': 'vendor/oros/src/platforms/linux',
    'oros_awslc': 'vendor/oros/src/providers/tls',
    'http_transport': 'libs/http_transport',
    'llm4cj': 'vendor/llm4cj',
    'json_support': 'libs/json_support',
}
# SHA-256 of sorted sha256sum records, with paths relative to the vendor root.
PINS = {
    # lIlIIlIll/oros b83a23a23bf33bdbe11d359d63d920e284afa21f, Linux, AWS-LC, SSE and HTTP/1.0 responses.
    'oros': '31781ea61ebfd0c571c07966fafc3694fa3cf33ec9272d014ac5826f268d84d7',
    # lIlIIlIll/llm4cj fd83641c4f39fc5c299298187028e581e7a8616c, Oros imports and manifest.
    'llm4cj': '48a063a4787a76c9e6dbfd7e75e94b3c6f725d0096933b0c2a1de8e011943d3f',
}
RETIRED = {'yjson', 'yjson_support', 'yjson_macros', 'yjson_algorithms'}
IMPORT = re.compile(r'^\s*(?:public\s+)?import\s+(\w+)\b', re.MULTILINE)


def files(root: Path):
    for directory, dirs, names in os.walk(root):
        dirs[:] = [d for d in dirs if d not in {'.git', 'target', '.cache', '.agent-state', 'node_modules'}]
        for name in names:
            yield Path(directory) / name


def fingerprint(root: Path) -> str:
    digest = hashlib.sha256()
    for name in sorted(p.relative_to(root).as_posix() for p in files(root)
                       if p.suffix in {'.cj', '.toml', '.c', '.h', '.sh', '.py', '.dat'}
                       or p.name.startswith('LICENSE') or p.name in {'THIRD_PARTY_NOTICES.md', 'source.json'}):
        sha = hashlib.sha256((root / name).read_bytes()).hexdigest()
        digest.update(f'{sha}  {name}\n'.encode())
    return digest.hexdigest()


def dependencies(table: dict):
    for key, value in table.items():
        if key in {'dependencies', 'test-dependencies', 'dev-dependencies', 'replace'}:
            yield from value.items()
        elif isinstance(value, dict):
            yield from dependencies(value)


def check_root(root: Path) -> list[str]:
    errors = []
    for name, expected in PINS.items():
        if fingerprint(root / 'vendor' / name) != expected:
            errors.append(f'vendor/{name}: source tree differs from reviewed pin')
    required = {('model_adapters', 'llm4cj'), ('vendor/llm4cj', 'oros'),
                ('model_adapters', 'http_transport'), ('libs/mcp4cj', 'http_transport'),
                ('libs/http_transport', 'oros_linux'), ('libs/http_transport', 'oros_awslc'),
                ('tools/http_worker', 'http_transport'),
                ('libs/json_support', 'oros'), ('libs/json_support', 'oros_json_algorithms')}
    for path in files(root):
        if path.suffix == '.cj':
            text = path.read_text(encoding='utf-8')
            if not path.name.endswith('_test.cj') and re.search(
                    r'^\s*(?:public\s+)?import\s+stdx\.net\.(?:http|tls)\b', text, re.MULTILINE):
                errors.append(f'{path.relative_to(root)}: retired HTTP/TLS engine')
            for name in RETIRED.intersection(IMPORT.findall(text)):
                errors.append(f'{path.relative_to(root)}: retired import {name}')
            continue
        if path.name not in {'cjpm.toml', 'cjpm.lock'}:
            continue
        rel = path.relative_to(root)
        doc = tomllib.loads(path.read_text(encoding='utf-8'))
        if path.name == 'cjpm.lock':
            version = doc.get('version', 0)
            if type(version) is not int or version not in (0, 1):
                errors.append(f'{rel}: unsupported lock version {version!r}')
            for name, spec in doc.get('requires', {}).items():
                if name in RETIRED or name in PACKAGES or RETIRED.intersection(spec.get('dependencies', [])):
                    errors.append(f'{rel}: unexpected remote dependency {name}')
            continue
        for name, spec in dependencies(doc):
            if name in RETIRED:
                errors.append(f'{rel}: retired dependency {name}')
            if name not in PACKAGES:
                continue
            required.discard((rel.parent.as_posix(), name))
            expected = root / PACKAGES[name]
            if (not isinstance(spec, dict) or set(spec) - {'path', 'output-type'} or
                    spec.get('output-type', 'static') != 'static' or
                    spec.get('path') != os.path.relpath(expected, path.parent) or
                    not (expected / 'cjpm.toml').is_file()):
                errors.append(f'{rel}: {name} must use {PACKAGES[name]}')
    errors.extend(f'{owner}: missing {name}' for owner, name in sorted(required))
    return errors


if __name__ == '__main__':
    failures = check_root(Path(__file__).resolve().parents[1])
    if failures:
        raise SystemExit('dependency pin gate: ' + '\n'.join(failures))
    print('dependency pin gate passed: Oros and llm4cj source pins')
