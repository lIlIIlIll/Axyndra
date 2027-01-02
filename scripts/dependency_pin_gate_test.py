import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from dependency_pin_gate import check_root, fingerprint


class DependencyPinGateTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        for owner, deps in {
            'vendor/oros/src/core': {},
            'vendor/oros/src/json/json_algorithms': {'oros': '../../core'},
            'vendor/llm4cj': {'oros': '../oros/src/core'},
            'model_adapters': {'llm4cj': '../vendor/llm4cj', 'http_transport': '../libs/http_transport'},
            'vendor/oros/src/platforms/linux': {'oros': '../../core'},
            'vendor/oros/src/providers/tls': {'oros': '../../core'},
            'libs/http_transport': {'oros_linux': '../../vendor/oros/src/platforms/linux',
                                    'oros_awslc': '../../vendor/oros/src/providers/tls'},
            'libs/mcp4cj': {'http_transport': '../http_transport'},
            'tools/http_worker': {'http_transport': '../../libs/http_transport'},
            'libs/json_support': {'oros': '../../vendor/oros/src/core',
                                  'oros_json_algorithms': '../../vendor/oros/src/json/json_algorithms'},
        }.items():
            directory = self.root / owner
            directory.mkdir(parents=True)
            (directory / 'cjpm.toml').write_text('[dependencies]\n' + ''.join(
                f'{key} = {{path="{path}"}}\n' for key, path in deps.items()))
        pins = {name: fingerprint(self.root / 'vendor' / name) for name in ('oros', 'llm4cj')}
        guard = patch('dependency_pin_gate.PINS', pins)
        guard.start()
        self.addCleanup(guard.stop)
        self.assertEqual(check_root(self.root), [])

    def test_source_drift(self):
        (self.root / 'vendor/oros/src/core/extra.cj').write_text('package oros')
        self.assertIn('vendor/oros', check_root(self.root)[0])

    def test_wrong_path_or_alternate_source(self):
        for spec in ('path="../other"', 'path="vendor/oros/src/core", git="https://example.test/other"'):
            (self.root / 'cjpm.toml').write_text('[target.linux.dependencies]\noros={' + spec + '}')
            self.assertIn('oros must use', check_root(self.root)[0])

    def test_removed_pin(self):
        (self.root / 'model_adapters/cjpm.toml').write_text('[dependencies]')
        self.assertTrue(any('missing llm4cj' in e for e in check_root(self.root)))

    def test_retired_dependencies_and_stale_remote_locks(self):
        for key in ('yjson', 'yjson_macros', 'yjson_support'):
            (self.root / 'cjpm.toml').write_text(f'[test-dependencies]\n{key}={{path="old"}}')
            self.assertIn('retired dependency', check_root(self.root)[0])
        (self.root / 'cjpm.toml').unlink()
        for spec in ('[requires.llm4cj]', '[requires.yjson]', '[requires.other]\ndependencies=["yjson"]'):
            (self.root / 'cjpm.lock').write_text('version=1\n' + spec)
            self.assertIn('unexpected remote', check_root(self.root)[0])

    def test_retired_import_in_standalone_source(self):
        source = self.root / 'consumer.cj'
        for declaration in ('import yjson.*', '  import yjson_support.stringifyUnifiedJson',
                            'public import yjson.{JsonNode, JsonArray}'):
            source.write_text('package consumer\n' + declaration)
            self.assertIn('retired import', check_root(self.root)[0])
        source.write_text('package consumer\n// import yjson.*\nimport oros.json.*')
        self.assertEqual(check_root(self.root), [])

    def test_transport_cannot_reintroduce_the_old_engine(self):
        for module in ('stdx.net.http', 'stdx.net.tls'):
            (self.root / 'consumer.cj').write_text(f'package consumer\nimport {module}.*\n')
            self.assertIn('retired HTTP/TLS engine', check_root(self.root)[0])

    def test_unknown_lock_format(self):
        for version in ('true', '2', '"1"'):
            (self.root / 'cjpm.lock').write_text(f'version={version}')
            self.assertIn('unsupported lock version', check_root(self.root)[0])


if __name__ == '__main__':
    unittest.main()
