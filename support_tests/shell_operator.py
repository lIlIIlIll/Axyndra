"""Install a real Shell service for a fresh frontend fixture, with networking denied."""
import json
import os
from pathlib import Path

from provider_operator import install_package


SHELL_START = 'plugins service start axyndra:shell stdio session --approve'
BASH_TOOL = 'plugin.axyndra:shell.service.stdio.bash'


def configure_shell(binary: Path, root: Path) -> tuple[Path, Path]:
    # A writable workspace must not contain the installed package.
    home, workspace = root / 'settings', root / 'workspace'
    workspace.mkdir()
    package = binary.parent.parent / 'share/axyndra/plugins/shell'
    if not (package / 'axyndra.plugin.json').is_file():
        package = Path(os.environ['AXYNDRA_SHELL_PLUGIN_PACKAGE'])
    record = install_package(binary, home, workspace, package, 'axyndra:shell')
    plugins = home / 'plugins'
    records = [json.loads(line) for line in (plugins / 'lock.jsonl').read_text().splitlines()]
    [installed] = [item for item in records if item['namespace'] == record['namespace']]
    assert installed['content_digest'] == record['content_digest'] and installed['enabled']
    backend = Path(installed['root']) / 'backend/shell_backend.py'
    assert backend.is_file() and not backend.is_symlink()
    service = dict(
        id='stdio', executable='/usr/bin/python3',
        arguments=['-u', str(backend), '--workspace', str(workspace)],
        read_only_mounts=[], workspace_mode='workspace_readwrite', network=dict(mode='denied'),
        environment={}, credential_refs=[], lifetime_ms=180000,
        max_input_bytes=262144, max_output_bytes=1048576,
        resources=dict(max_output_bytes=1048576, address_space_bytes=536870912,
                       file_size_bytes=1048576, open_files=64, processes=32, cpu_seconds=10),
        startup=dict(timeout_ms=30000, max_input_bytes=4096, max_output_bytes=16384, max_writes=4),
    )
    identity = dict(namespace=record['namespace'], package_digest=record['content_digest'])
    selection = dict(**identity, configuration=dict(version=1, request_timeout_ms=10000),
                     max_instances=1, services=[service])
    with (plugins / 'lifecycle.json').open('x') as file:
        json.dump(dict(version=1, plugins=[selection]), file)
    with (plugins / 'shell-tools.json').open('x') as file:
        json.dump(dict(**identity, schema='axyndra.shell-tools/v1', service_id='stdio', route='session'), file)
    return workspace, home
