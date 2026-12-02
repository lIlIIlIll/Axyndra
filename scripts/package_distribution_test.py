import hashlib
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest

from package_distribution import package_digest, seal_distribution

HELPER = Path(__file__).resolve().parents[1] / 'plugins/package_runtime_layer.py'


class DistributionTests(unittest.TestCase):
    def test_v2_tree_framing_includes_utf8_path_and_executable_mode(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / '雪.txt'
            path.write_bytes(b'known bytes')
            executable = 'true' if os.access(path, os.X_OK) else 'false'
            framing = (f'axyndra-package-tree-v2\n{len(path.name.encode())}:{path.name}:'
                       f'{executable}:11:{hashlib.sha256(b"known bytes").hexdigest()}\n')
            self.assertEqual(package_digest(root), 'sha256:' + hashlib.sha256(framing.encode()).hexdigest())
            old = package_digest(root)
            path.write_bytes(b'changed')
            self.assertNotEqual(package_digest(root), old)

    def test_real_files_manifest_binds_exact_package_recipe_and_refuses_overwrite(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            package = root / 'plugins/skills'
            package.mkdir(parents=True)
            (package / 'axyndra.plugin.json').write_text(json.dumps({
                'id': 'skills', 'version': '1.0.0', 'entry_kind': 'native-executable',
                'contributions': [{'kind': 'context_provider', 'name': 'skills'}]}))
            source = Path(__file__).resolve().parents[1] / 'profiles/coding-context.json'
            manifest = seal_distribution(root, source)
            self.assertEqual(manifest['plugins'][0]['package_digest'], package_digest(package))
            self.assertEqual(manifest['plugins'][0]['namespace'], 'axyndra:skills')
            self.assertTrue(manifest['plugins'][0]['enabled'])
            recipe = (root / manifest['context']['recipe']).read_bytes()
            self.assertEqual(manifest['context']['sha256'], hashlib.sha256(recipe).hexdigest())
            self.assertIn('${workspace_root}', recipe.decode())
            self.assertNotIn('capabilities', manifest)
            original = (root / 'distribution.json').read_bytes()
            with self.assertRaises(ValueError):
                seal_distribution(root, source)
            self.assertEqual((root / 'distribution.json').read_bytes(), original)

    def test_unknown_profile_and_path_escape_never_publish_manifest(self):
        original = json.loads((Path(__file__).resolve().parents[1] / 'profiles/coding-context.json').read_text())
        for path in ['../skills', '/tmp/skills', 'plugins\\skills']:
            with self.subTest(path=path), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                changed = json.loads(json.dumps(original))
                changed['provider']['package'] = path
                recipe = root / 'input.json'
                recipe.write_text(json.dumps(changed))
                with self.assertRaises(ValueError):
                    seal_distribution(root, recipe)
                self.assertFalse((root / 'distribution.json').exists())


_HELPER_SPEC = importlib.util.spec_from_file_location('package_runtime_layer', HELPER)
runtime_layer = importlib.util.module_from_spec(_HELPER_SPEC)
_HELPER_SPEC.loader.exec_module(runtime_layer)

# Locally computed fs-verity SHA-256 file digests, each confirmed against the
# kernel's FS_IOC_MEASURE_VERITY result on the same bytes.
KERNEL_VECTORS = {
    b'': '3d248ca542a24fc62d1c43b916eae5016878e2533c88238480b26128a1f1af95',
    b'known bytes': 'cf59092372f66790bdc79c247c544e01739f7c03cea82ffc885215799752561b',
    b'A' * 4096: '3fd7a78101899a79cd337b1b4e5414be8bcb376b133370156ef6e65026d930ed',
    b'A' * 5000: '0364529463a553106e763bec0c5010816d2589e2576beb3846ada92283840c5c',
    b'\0' * 8192: 'be54121da3877f8852c65136d731784f134c4dd9d95071502e80d7be9f99b263',
}


class RuntimeLayerDigestTests(unittest.TestCase):
    def package(self, root, libs=None, entry=b'A' * 4096, extra_bin=None):
        """Stage the smallest independent native package the host inspects."""
        manifest = {'id': 'layer', 'version': '1.0.0', 'entry_kind': 'native-executable',
                    'entrypoint': 'bin/layer-plugin', 'contributions': [{'kind': 'tool', 'name': 'layer'}]}
        (root / 'axyndra.plugin.json').write_text(json.dumps(manifest))
        (root / 'bin').mkdir()
        (root / 'bin/layer-plugin').write_bytes(entry)
        (root / 'bin/layer-plugin').chmod(0o755)
        if extra_bin is not None:
            (root / 'bin/rg').write_bytes(extra_bin)
            (root / 'bin/rg').chmod(0o755)
        (root / 'lib').mkdir()
        for name, data in (libs or {'liba.so': b'known bytes', 'libb.so': b'B' * 4096}).items():
            (root / 'lib' / name).write_bytes(data)
            (root / 'lib' / name).chmod(0o755)
        (root / 'licenses').mkdir()
        (root / 'licenses/axyndra.txt').write_text('license\n')
        (root / 'package-provenance.json').write_text('{}\n')
        return root

    def expected_v3(self, root):
        members = runtime_layer.runtime_layer_members(
            root, [row[0] for row in runtime_layer.package_tree_files(root)])
        framing = bytearray(b'axyndra-package-tree-v3\n')
        for relative, path, size in sorted(
                runtime_layer.package_tree_files(root), key=lambda row: row[0].encode()):
            mode = 'true' if os.access(path, os.X_OK) else 'false'
            member = members.get(relative)
            leaf = ('verity-sha256:' + member['verity_sha256'] if member
                    else hashlib.sha256(path.read_bytes()).hexdigest())
            framing += f'{len(relative.encode())}:{relative}:{mode}:{size}:{leaf}\n'.encode()
        return 'sha256:' + hashlib.sha256(framing).hexdigest()

    def test_v3_leaf_syntax_matches_the_shared_contract_by_literal_framing(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            manifest = json.dumps({'id': 'layer', 'version': '1.0.0',
                                   'entry_kind': 'native-executable',
                                   'entrypoint': 'bin/layer-plugin'}).encode()
            (root / 'axyndra.plugin.json').write_bytes(manifest)
            (root / 'bin').mkdir()
            (root / 'bin/layer-plugin').write_bytes(b'known bytes')
            (root / 'bin/layer-plugin').chmod(0o755)
            (root / 'lib').mkdir()
            (root / 'lib/libempty.so').write_bytes(b'')
            (root / 'lib/libempty.so').chmod(0o755)
            runtime_layer.prepare_runtime_layer(root)
            marker = (root / 'axyndra.runtime-layer.json').read_bytes()
            rows = [
                ('axyndra.plugin.json', 'false', manifest, hashlib.sha256(manifest).hexdigest()),
                ('axyndra.runtime-layer.json', 'false', marker,
                 hashlib.sha256(marker).hexdigest()),
                ('bin/layer-plugin', 'true', b'known bytes',
                 'verity-sha256:' + KERNEL_VECTORS[b'known bytes']),
                ('lib/libempty.so', 'true', b'',
                 'verity-sha256:' + KERNEL_VECTORS[b'']),
            ]
            framing = bytearray(b'axyndra-package-tree-v3\n')
            for relative, mode, _, leaf in sorted(rows, key=lambda row: row[0].encode()):
                size = len(next(data for name, _, data, _ in rows if name == relative))
                framing += f'{len(relative.encode())}:{relative}:{mode}:{size}:{leaf}\n'.encode()
            self.assertEqual(package_digest(root),
                             'sha256:' + hashlib.sha256(framing).hexdigest())

    def test_known_fsverity_vectors_match_the_kernel(self):
        with tempfile.TemporaryDirectory() as directory:
            for index, (payload, digest) in enumerate(KERNEL_VECTORS.items()):
                path = Path(directory) / ('vector-' + str(index))
                path.write_bytes(payload)
                self.assertEqual(runtime_layer.fsverity_digest_file(path), digest, len(payload))

    def test_unsealed_measurement_matches_kernel_when_available(self):
        candidates = [Path.home() / '.cache/agent-tmp', Path.home()]
        for base in candidates:
            if not base.is_dir():
                continue
            with tempfile.TemporaryDirectory(prefix='verity-', dir=base) as directory:
                path = Path(directory) / 'member'
                path.write_bytes(b'known bytes')
                try:
                    runtime_layer.enable_kernel_verity(path)
                except OSError:
                    continue
                self.assertEqual(runtime_layer.kernel_verity_digest(path),
                                 runtime_layer.fsverity_digest_file(path))
                return
        self.skipTest('kernel fs-verity is unavailable on this filesystem')

    def test_marker_emission_uses_actual_bytes_and_keeps_legacy_plain_packages_v2(self):
        with tempfile.TemporaryDirectory() as directory:
            root = self.package(Path(directory))
            legacy = package_digest(root)
            self.assertEqual(legacy, package_digest(root))
            self.assertFalse((root / 'axyndra.runtime-layer.json').exists())
            runtime_layer.prepare_runtime_layer(root)
            marker = json.loads((root / 'axyndra.runtime-layer.json').read_text())
            self.assertEqual(set(marker), {'schema', 'libraries', 'entrypoint'})
            self.assertEqual(marker['schema'], 'axyndra.runtime-layer/v1')
            self.assertEqual([row['path'] for row in marker['libraries']], ['lib/liba.so', 'lib/libb.so'])
            self.assertEqual(marker['entrypoint'], {'path': 'bin/layer-plugin', 'bytes': 4096,
                                                    'executable': True, 'verity_sha256':
                                                    KERNEL_VECTORS[b'A' * 4096]})
            for row in marker['libraries'] + [marker['entrypoint']]:
                self.assertEqual(set(row), {'path', 'bytes', 'executable', 'verity_sha256'})
                self.assertRegex(row['verity_sha256'], r'^[0-9a-f]{64}$')
            self.assertEqual(marker['libraries'][0]['verity_sha256'], KERNEL_VECTORS[b'known bytes'])
            sealed = package_digest(root)
            self.assertNotEqual(sealed, legacy)
            self.assertEqual(sealed, self.expected_v3(root))
            # The marker is an ordinary file for framing: SHA-256, not verity.
            members = runtime_layer.runtime_layer_members(
                root, [row[0] for row in runtime_layer.package_tree_files(root)])
            self.assertNotIn('axyndra.runtime-layer.json', members)
            self.assertEqual(set(members), {'lib/liba.so', 'lib/libb.so', 'bin/layer-plugin'})

    def test_marker_mismatch_and_second_emission_are_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            root = self.package(Path(directory))
            runtime_layer.prepare_runtime_layer(root)
            sealed = package_digest(root)
            with self.assertRaises(ValueError):
                runtime_layer.prepare_runtime_layer(root)
            (root / 'lib/liba.so').write_bytes(b'changed bytes')
            with self.assertRaises(ValueError):
                package_digest(root)
            (root / 'lib/liba.so').write_bytes(b'known bytes')
            self.assertEqual(package_digest(root), sealed)
            (root / 'lib/libc.so').write_bytes(b'B' * 8)
            with self.assertRaises(ValueError):
                package_digest(root)
            (root / 'lib/libc.so').unlink()
            (root / 'bin/layer-plugin').chmod(0o644)
            with self.assertRaises(ValueError):
                package_digest(root)

    def test_marker_path_that_is_not_a_regular_file_is_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            root = self.package(Path(directory))
            (root / 'axyndra.runtime-layer.json').write_text('{}')
            (root / 'axyndra.runtime-layer.json').unlink()
            (root / 'axyndra.runtime-layer.json').mkdir()
            with self.assertRaisesRegex(ValueError, 'marker'):
                package_digest(root)
            with self.assertRaisesRegex(ValueError, 'marker'):
                runtime_layer.prepare_runtime_layer(root)

    def test_marker_entrypoint_must_match_the_native_manifest(self):
        with tempfile.TemporaryDirectory() as directory:
            root = self.package(Path(directory), extra_bin=b'engine bytes')
            runtime_layer.prepare_runtime_layer(root)
            marker_path = root / 'axyndra.runtime-layer.json'
            original = marker_path.read_text()
            marker = json.loads(original)
            marker['entrypoint'] = {'path': 'bin/rg', 'bytes': 11, 'executable': True,
                                    'verity_sha256': runtime_layer.fsverity_digest_file(root / 'bin/rg')}
            marker_path.write_text(json.dumps(marker))
            with self.assertRaisesRegex(ValueError, 'entrypoint'):
                package_digest(root)
            marker_path.write_text(original)
            manifest = json.loads((root / 'axyndra.plugin.json').read_text())
            manifest['entrypoint'] = 'bin/other'
            (root / 'axyndra.plugin.json').write_text(json.dumps(manifest))
            with self.assertRaisesRegex(ValueError, 'entrypoint'):
                package_digest(root)

    def test_digest_functions_never_mutate_the_package(self):
        with tempfile.TemporaryDirectory() as directory:
            root = self.package(Path(directory))
            runtime_layer.prepare_runtime_layer(root)
            before = {path.relative_to(root).as_posix():
                      (path.stat().st_mode, path.stat().st_size, path.read_bytes())
                      for path in sorted(root.rglob('*')) if path.is_file()}
            package_digest(root)
            package_digest(root)
            after = {path.relative_to(root).as_posix():
                     (path.stat().st_mode, path.stat().st_size, path.read_bytes())
                     for path in sorted(root.rglob('*')) if path.is_file()}
            self.assertEqual(before, after)

    def test_marker_rows_are_strict_and_sorted_and_extra_bin_files_stay_sha256(self):
        with tempfile.TemporaryDirectory() as directory:
            root = self.package(Path(directory), extra_bin=b'engine bytes')
            runtime_layer.prepare_runtime_layer(root)
            marker = json.loads((root / 'axyndra.runtime-layer.json').read_text())
            marker['libraries'].reverse()
            (root / 'axyndra.runtime-layer.json').write_text(json.dumps(marker))
            with self.assertRaises(ValueError):
                package_digest(root)
            marker['libraries'].reverse()
            marker['libraries'].append({'path': 'lib/libz.so', 'bytes': 1, 'executable': True,
                                        'verity_sha256': 'a' * 64, 'extra': 1})
            (root / 'axyndra.runtime-layer.json').write_text(json.dumps(marker))
            with self.assertRaises(ValueError):
                package_digest(root)
            marker['libraries'].pop()
            uppercase = marker['libraries'][0]['verity_sha256'].upper()
            marker['libraries'][0]['verity_sha256'] = uppercase
            (root / 'axyndra.runtime-layer.json').write_text(json.dumps(marker))
            with self.assertRaises(ValueError):
                package_digest(root)
            marker['libraries'][0]['verity_sha256'] = uppercase.lower()
            (root / 'axyndra.runtime-layer.json').write_text(json.dumps(marker))
            sealed = package_digest(root)
            self.assertEqual(sealed, self.expected_v3(root))


if __name__ == '__main__':
    unittest.main()
