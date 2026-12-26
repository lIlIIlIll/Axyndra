"""Select only the two local mock endpoints through the installed Provider package."""
import json
from pathlib import Path
import re
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from provider_operator import install_package, install_provider, write_provider_grants


def configure(binary: Path, home: Path, base: str) -> None:
    if not re.fullmatch(r'http://127\.0\.0\.1:[0-9]+', base):
        raise ValueError('expected the loopback fixture origin')
    record = install_provider(binary, home, home.parent)
    selection = home / 'operator-selection.json'
    profiles = ('mock-responses', 'mock-messages')
    selection.write_text(json.dumps(dict(namespace=record['namespace'], package_digest=record['content_digest'],
        package_version=record['version'], providers={name: dict(credential_source=dict(file=name + '.key'),
            private_addresses=['127.0.0.1']) for name in profiles})))
    migration = Path(record['locator']) / 'tools/migrate_configuration.py'
    converted = subprocess.run([sys.executable, str(migration), '--providers', str(home / 'providers.yml'),
        '--models', str(home / 'models.yml'), '--selection', str(selection)],
        stdout=subprocess.PIPE, text=True, check=True, timeout=10)
    entry = json.loads(converted.stdout)['plugin_entry']
    requests = entry['requests']
    if (len(requests) != 2 or {r['url'] for r in requests} != {base + '/v1/responses', base + '/v1/messages'}
            or any(r['methods'] != ['POST'] or r['private_addresses'] != ['127.0.0.1'] for r in requests)):
        raise ValueError('unexpected mock provider grant')
    write_provider_grants(home, record, entry['configuration']['model_providers'], requests, entry['credentials'])
    install_workspace_reader(binary, home, home.parent)


def install_workspace_reader(binary: Path, home: Path, root: Path) -> None:
    # Keep the read tool on its own package digest. No HTTP or write grant
    # is inherited from the provider that proposed the call.
    workspace = install_package(binary, home, root, binary.parent.parent / 'share/axyndra/plugins/workspace',
                                'axyndra:workspace')
    path = home / 'plugins/services.json'
    document = json.loads(path.read_text())
    document['plugins'] = [item for item in document['plugins'] if item['namespace'] != workspace['namespace']]
    document['plugins'].append(dict(namespace=workspace['namespace'], package_digest=workspace['content_digest'],
        configuration={}, requests=[], credentials=[], tool_read_grants=[
            dict(kind='tool', name='read', effect='read_only', services=['process.readview'])]))
    path.write_text(json.dumps(document))


if __name__ == '__main__':
    configure(Path(sys.argv[1]).resolve(strict=True), Path(sys.argv[2]), sys.argv[3])
