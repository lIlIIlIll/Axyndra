#!/usr/bin/env python3
import unittest
from product_unit_gate import (dry_run_cases, summary, inventory, run_logged,
                               prepare_bundled_plugin, requested_scope, run_isolated_agent_product,
                               isolated_case_timeouts, configure_http_fixture_environment, configure_service_fixture_environment,
                               configure_business_fixture_environment, configure_model_provider_fixture_environment,
                               configure_language_fixture_environment, configure_installed_model_fixture_environment)
from pathlib import Path
import hashlib
import json
import os
import tempfile
import subprocess
import sys
from unittest.mock import patch

class UnitGateTest(unittest.TestCase):
    def test_language_fixture_requires_all_peers_before_replacing_environment(self):
        fixtures = {
            'AXYNDRA_LSP_TEST_SERVER': 'plugins/lsp/tests/lsp_peer.py',
            'AXYNDRA_DAP_TEST_SERVER': 'plugins/dap/tests/dap_peer.py',
            'AXYNDRA_DAP_OWNED_TEST_SERVER': 'plugins/dap/tests/dap_owned_peer.py',
        }
        stale = {name: 'stale-' + name for name in fixtures}
        for absent in fixtures:
            with self.subTest(missing=absent), tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, stale):
                root = Path(temporary).resolve()
                for name, relative in fixtures.items():
                    if name != absent:
                        path = root / relative
                        path.parent.mkdir(parents=True, exist_ok=True)
                        path.write_bytes(name.encode())
                with self.assertRaisesRegex(ValueError, absent + ' fixture is missing'):
                    configure_language_fixture_environment(root)
                for name, value in stale.items():
                    self.assertEqual(os.environ[name], value)
                missing = root / fixtures[absent]
                missing.parent.mkdir(parents=True, exist_ok=True)
                missing.write_bytes(absent.encode())
                result = configure_language_fixture_environment(root)
                for name, relative in fixtures.items():
                    self.assertEqual(os.environ[name], str(root / relative))
                self.assertEqual(result['language_fixture_sha256'], {
                    relative: hashlib.sha256(name.encode()).hexdigest()
                    for name, relative in fixtures.items()})

    def test_business_fixture_overrides_stale_path_and_records_exact_bytes(self):
        fixtures = {
            'AXYNDRA_GITHUB_TEST_COMMAND': 'support_tests/plugin_github_service_peer/command.py',
            'AXYNDRA_READ_VIEW_PLUGIN_FIXTURE': 'support_tests/read_view_fixture/main.py',
            'AXYNDRA_DOCUMENT_PLUGIN_FIXTURE': 'support_tests/plugin_document_fixture/main.py',
            'AXYNDRA_DATA_ONLY_PLUGIN_FIXTURE': 'support_tests/plugin_data_only_fixture/main.py',
            'AXYNDRA_WORKFLOW_MIXED_FIXTURE': 'support_tests/plugin_document_fixture/mixed_provider.py',
        }
        stale = {name: 'stale-' + name for name in fixtures}
        with tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, stale):
            root = Path(temporary).resolve()
            for name, relative in fixtures.items():
                path = root / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(name.encode())
            result = configure_business_fixture_environment(root)
            for name, relative in fixtures.items():
                self.assertEqual(os.environ[name], str(root / relative))
            self.assertEqual(result['business_fixture_sha256'], {
                relative: hashlib.sha256(name.encode()).hexdigest()
                for name, relative in fixtures.items()})

    def test_missing_business_fixture_preserves_environment(self):
        fixtures = {
            'AXYNDRA_GITHUB_TEST_COMMAND': 'support_tests/plugin_github_service_peer/command.py',
            'AXYNDRA_READ_VIEW_PLUGIN_FIXTURE': 'support_tests/read_view_fixture/main.py',
            'AXYNDRA_DOCUMENT_PLUGIN_FIXTURE': 'support_tests/plugin_document_fixture/main.py',
            'AXYNDRA_DATA_ONLY_PLUGIN_FIXTURE': 'support_tests/plugin_data_only_fixture/main.py',
            'AXYNDRA_WORKFLOW_MIXED_FIXTURE': 'support_tests/plugin_document_fixture/mixed_provider.py',
        }
        stale = {name: 'stale-' + name for name in fixtures}
        for absent in fixtures:
            with self.subTest(missing=absent), tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, stale):
                root = Path(temporary)
                for name, relative in fixtures.items():
                    if name != absent:
                        path = root / relative
                        path.parent.mkdir(parents=True, exist_ok=True)
                        path.write_bytes(name.encode())
                with self.assertRaisesRegex(ValueError, absent + ' fixture is missing'):
                    configure_business_fixture_environment(root)
                for name, value in stale.items():
                    self.assertEqual(os.environ[name], value)
    def test_installed_model_fixture_requires_origin_and_actual_adapter_goldens(self):
        with tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, {}, clear=False):
            root = Path(temporary).resolve()
            origin = root / 'plugins/model_providers/tests/origin.py'
            origin.parent.mkdir(parents=True)
            with self.assertRaises(ValueError):
                configure_installed_model_fixture_environment(root)
            origin.write_bytes(b'controlled-origin')
            with self.assertRaises(ValueError):
                configure_installed_model_fixture_environment(root)
            adapter = root / 'plugins/model_providers/check.py'
            adapter.write_bytes(b'actual-adapter-goldens')
            result = configure_installed_model_fixture_environment(root)
            self.assertEqual(os.environ['AXYNDRA_MODEL_PROVIDER_ORIGIN'], str(origin))
            self.assertEqual(result['installed_model_fixture_sha256'], {
                'plugins/model_providers/tests/origin.py': hashlib.sha256(origin.read_bytes()).hexdigest(),
                'plugins/model_providers/check.py': hashlib.sha256(adapter.read_bytes()).hexdigest()})

    def test_model_provider_fixture_is_required_and_hash_bound(self):
        with tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ):
            root = Path(temporary)
            with self.assertRaisesRegex(ValueError, 'model provider'):
                configure_model_provider_fixture_environment(root)
            peer = root / 'support_tests/model_provider_peer/main.py'
            peer.parent.mkdir(parents=True)
            peer.write_bytes(b'# fixed offline process peer\n')
            observed = configure_model_provider_fixture_environment(root)
            self.assertEqual(os.environ['AXYNDRA_MODEL_PROVIDER_PEER'], str(peer.resolve()))
            self.assertEqual(observed['model_provider_peer_sha256'], hashlib.sha256(peer.read_bytes()).hexdigest())

    def service_fixture_files(self, root, missing=None):
        names = ['support_tests/plugin_mcp_service_peer/main.py',
                 'support_tests/plugin_mcp_service_peer/environment.py',
                 'support_tests/plugin_mcp_service_peer/host_network.py',
                 'plugins/mcp/tests/capacity_server.py',
                 'plugins/mcp/tests/payload_server.py']
        for name in names:
            if name != missing:
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(name.encode())
        return names

    def test_service_fixture_environment_replaces_stale_paths_and_seals_siblings(self):
        with tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, {
                'AXYNDRA_MCP_TEST_SERVER': 'old-main', 'AXYNDRA_MCP_CAPACITY_SERVER': 'old-capacity', 'AXYNDRA_MCP_PAYLOAD_SERVER': 'old-payload'}):
            root = Path(temporary).resolve()
            names = self.service_fixture_files(root)
            record = configure_service_fixture_environment(root)
            self.assertEqual(os.environ['AXYNDRA_MCP_TEST_SERVER'], str(root / names[0]))
            self.assertEqual(os.environ['AXYNDRA_MCP_CAPACITY_SERVER'], str(root / names[3]))
            self.assertEqual(os.environ['AXYNDRA_MCP_PAYLOAD_SERVER'], str(root / names[4]))
            self.assertEqual(record['mcp_service_fixture_sha256'], {
                name: hashlib.sha256(name.encode()).hexdigest() for name in names})

    def test_missing_service_fixture_cannot_partially_replace_environment(self):
        with tempfile.TemporaryDirectory() as inventory_root:
            names = self.service_fixture_files(Path(inventory_root))
        for missing in names:
            with self.subTest(missing=missing), tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, {
                    'AXYNDRA_MCP_TEST_SERVER': 'old-main', 'AXYNDRA_MCP_CAPACITY_SERVER': 'old-capacity', 'AXYNDRA_MCP_PAYLOAD_SERVER': 'old-payload'}):
                root = Path(temporary)
                self.service_fixture_files(root, missing)
                with self.assertRaisesRegex(ValueError, 'fixture is missing'):
                    configure_service_fixture_environment(root)
                self.assertEqual(os.environ['AXYNDRA_MCP_TEST_SERVER'], 'old-main')
                self.assertEqual(os.environ['AXYNDRA_MCP_CAPACITY_SERVER'], 'old-capacity')
                self.assertEqual(os.environ['AXYNDRA_MCP_PAYLOAD_SERVER'], 'old-payload')

    def test_http_fixture_paths_override_inherited_environment_and_record_exact_bytes(self):
        with tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, {'AXYNDRA_MCP_HTTP_TEST_SERVER': 'stale'}):
            root = Path(temporary).resolve()
            fixture = root / 'support_tests/native_plugin_fixture'
            fixture.mkdir(parents=True)
            (fixture / 'http_stream_origin.py').write_bytes(b'actual-origin')
            (fixture / 'mcp_http_peer.py').write_bytes(b'actual-peer')
            record = configure_http_fixture_environment(root)
            self.assertEqual(os.environ['AXYNDRA_MCP_HTTP_TEST_SERVER'], str(fixture / 'mcp_http_peer.py'))
            self.assertEqual(record, {
                'http_stream_origin_sha256': hashlib.sha256(b'actual-origin').hexdigest(),
                'mcp_http_product_peer_sha256': hashlib.sha256(b'actual-peer').hexdigest(),
            })

    def test_missing_http_fixture_fails_before_replacing_environment(self):
        for missing in ['http_stream_origin.py', 'mcp_http_peer.py']:
            with self.subTest(missing=missing), tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, {'AXYNDRA_MCP_HTTP_TEST_SERVER': 'stale'}):
                root = Path(temporary)
                fixture = root / 'support_tests/native_plugin_fixture'
                fixture.mkdir(parents=True)
                for name in ['http_stream_origin.py', 'mcp_http_peer.py']:
                    if name != missing:
                        (fixture / name).write_bytes(b'present')
                with self.assertRaisesRegex(ValueError, 'fixture is missing'):
                    configure_http_fixture_environment(root)
                self.assertEqual(os.environ['AXYNDRA_MCP_HTTP_TEST_SERVER'], 'stale')

    def test_real_installed_web_case_has_a_bounded_timeout_exception(self):
        name = 'PluginHttpServiceTests.separatelyPackagedWebSearchUsesRealProductGatewayAndSearxOrigin'
        self.assertEqual(isolated_case_timeouts(name), (90, 120))
        self.assertEqual(isolated_case_timeouts('PluginHttpServiceTests.other'), (60, 90))
        self.assertEqual(isolated_case_timeouts(name + 'Other'), (60, 90))
        payload_case = 'PluginServicePayloadTests.realThreeMibInputAndSixMibResultRemainCompleteCanonicalFacts'
        self.assertEqual(isolated_case_timeouts(payload_case), (120, 150))
        self.assertEqual(isolated_case_timeouts('PluginServicePayloadTests.other'), (60, 90))
        for case_exit in [0, 124]:
            with self.subTest(case_exit=case_exit), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                def invoke(command, log, cwd, timeout=900):
                    if '--dry-run' in command:
                        log.write_text('TCS: PluginHttpServiceTests, RESULT:\n[NORUN] CASE: ' + name.split('.')[1])
                        return 0
                    self.assertIn('--timeout-each=90s', command)
                    self.assertEqual(timeout, 120)
                    log.write_text('Summary: TOTAL: 1\nPASSED: 1, SKIPPED: 0, ERROR: 0\nFAILED: 0')
                    return case_exit
                with patch('product_unit_gate.run_logged', side_effect=invoke):
                    result = run_isolated_agent_product(root, root, root / 'combined.log')
                self.assertEqual(result['status'], 'PASS' if case_exit == 0 else 'FAIL')
                self.assertEqual(result['case_timeouts'][name], {'case_seconds': 90, 'process_seconds': 120})

    def test_exact_capacity_cases_preserve_bounded_outer_timeouts_and_failure(self):
        names = [
            'ModelWireEnvelopeTests.installedMessagesMatchesObservedOldNearEightMiBSemanticSuccess',
            'PluginTransportBudgetTests.realShellSixteenMibAsciiAndEscapedNulKeepExactArtifactsAndReceipts',
        ]
        for name in names:
            self.assertEqual(isolated_case_timeouts(name), (150, 180))
            for other in [name + 'Other', name[:-1], name.split('.')[0] + '.other']:
                self.assertEqual(isolated_case_timeouts(other), (60, 90))
            for case_exit in [0, 124]:
                with self.subTest(name=name, case_exit=case_exit), tempfile.TemporaryDirectory() as temporary:
                    root = Path(temporary)
                    def invoke(command, log, cwd, timeout=900):
                        if '--dry-run' in command:
                            suite, case = name.split('.')
                            log.write_text('TCS: ' + suite + ', RESULT:\n[NORUN] CASE: ' + case)
                            return 0
                        self.assertIn('--timeout-each=150s', command)
                        self.assertEqual(timeout, 180)
                        log.write_text('Summary: TOTAL: 1\nPASSED: 1, SKIPPED: 0, ERROR: 0\nFAILED: 0')
                        return case_exit
                    with patch('product_unit_gate.run_logged', side_effect=invoke):
                        result = run_isolated_agent_product(root, root, root / 'combined.log')
                    self.assertEqual(result['status'], 'PASS' if case_exit == 0 else 'FAIL')
                    self.assertEqual(result['case_timeouts'][name], {'case_seconds': 150, 'process_seconds': 180})

    def test_targeted_scope_does_not_hide_inventory_drift(self):
        found = {'agent_product': ['agent_product/src/http_test.cj'], 'other': ['other/src/one_test.cj']}
        expected = {key: list(value) for key, value in found.items()}
        default = requested_scope(found, expected)
        self.assertEqual(default['kind'], 'full')
        self.assertEqual(default['selected_packages'], list(found))
        scope = requested_scope(found, expected, 'agent_product', 'PluginHttp')
        self.assertEqual(scope['requested'], {'package': 'agent_product', 'case_prefix': 'PluginHttp'})
        self.assertEqual(scope['enumerated_packages'], ['agent_product', 'other'])
        self.assertEqual(scope['selected_packages'], ['agent_product'])
        found['other'].append('other/src/new_test.cj')
        with self.assertRaisesRegex(ValueError, 'inventory differs for other'):
            requested_scope(found, expected, 'agent_product', 'PluginHttp')

    def test_invalid_scope_fails_before_execution(self):
        found = {'agent_product': ['product_test.cj'], 'other': ['other_test.cj']}
        for package, prefix, inventory_only, message in [
            ('missing', None, False, 'unknown unit-test package'),
            (None, 'PluginHttp', False, '--case-prefix requires'),
            ('other', 'PluginHttp', False, '--case-prefix requires'),
            ('agent_product', '', False, '--case-prefix requires'),
            ('agent_product', 'PluginHttp', True, 'cannot be combined'),
        ]:
            with self.subTest(package=package, prefix=prefix), self.assertRaisesRegex(ValueError, message):
                requested_scope(found, found, package, prefix, inventory_only)

    def run_isolated_fixture(self, root, prefix, total=3, passed=1, skipped=2):
        commands = []
        def invoke(command, log, cwd, timeout=900):
            commands.append(command)
            if '--dry-run' in command:
                log.write_text('TCS: PluginHttpServiceTests, RESULT:\n'
                               '[ NORUN ] CASE: request\n[ NORUN ] CASE: cancel\n'
                               'TCS: OtherTests, RESULT:\n[ NORUN ] CASE: unrelated\n')
            else:
                log.write_text(f'Summary: TOTAL: {total}\nPASSED: {passed}, SKIPPED: {skipped}, ERROR: 0\nFAILED: 0')
            return 0
        with patch('product_unit_gate.run_logged', side_effect=invoke):
            result = run_isolated_agent_product(root, root, root / 'combined.log', prefix)
        return result, commands

    def test_focused_runner_records_all_cases_but_executes_only_exact_selected_names(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            result, commands = self.run_isolated_fixture(root, 'PluginHttp')
            self.assertEqual(result['status'], 'PASS')
            self.assertEqual((result['enumerated_case_count'], result['selected_case_count'], result['excluded']), (3, 2, 1))
            self.assertEqual((result['total'], result['passed'], result['skipped']), (2, 2, 0))
            self.assertEqual(result['scope']['enumerated'], [
                'PluginHttpServiceTests.request', 'PluginHttpServiceTests.cancel', 'OtherTests.unrelated'])
            self.assertEqual(result['scope']['selected'], result['scope']['enumerated'][:2])
            self.assertEqual([command[command.index('--filter') + 1] for command in commands[1:]],
                             result['scope']['selected'])
            self.assertEqual(len(result['case_logs']), 2)

    def test_pr_matrix_runs_each_case_once_across_different_enumeration_orders(self):
        import yaml
        from product_unit_gate import OTHER_SHARDS, PRODUCT_SHARDS, ROOT, shard_members
        workflow = yaml.safe_load((ROOT / '.github/workflows/pr-gate.yml').read_text())
        contract_groups = workflow['jobs']['contracts']['strategy']['matrix']['group']
        other_groups = workflow['jobs']['unit-other']['strategy']['matrix']['group']
        product_groups = workflow['jobs']['product']['strategy']['matrix']['group']
        self.assertCountEqual(contract_groups, ['contracts-0', 'contracts-1', 'contracts-2'])
        self.assertCountEqual(other_groups, list(OTHER_SHARDS))
        self.assertCountEqual(product_groups, list(PRODUCT_SHARDS))
        self.assertNotIn('needs', workflow['jobs']['unit-other'])
        found = inventory(ROOT)
        other_parts = [shard_members(found, shard) for shard in OTHER_SHARDS]
        for part in other_parts:
            self.assertTrue(part)
        combined_other = [m for part in other_parts for m in part]
        self.assertEqual(len(combined_other), len(set(combined_other)))
        self.assertCountEqual(combined_other, [m for m in found if m != 'agent_product'])
        names = [f'fixture{i}' for i in range(19)]
        executed = []
        for index, shard in enumerate(product_groups):
            def invoke(command, log, cwd, timeout=900):
                if '--dry-run' in command:
                    order = names[index:] + names[:index]
                    log.write_text('TCS: Tests, RESULT:\n' + ''.join(f'[ NORUN ] CASE: {name}\n' for name in order))
                else:
                    executed.append(command[command.index('--filter') + 1])
                    log.write_text('Summary: TOTAL: 19\nPASSED: 1, SKIPPED: 18, ERROR: 0\nFAILED: 0')
                return 0
            with tempfile.TemporaryDirectory() as temporary, patch('product_unit_gate.run_logged', side_effect=invoke):
                root = Path(temporary)
                result = run_isolated_agent_product(root, root, root / 'combined.log', shard=shard)
                self.assertEqual(result['status'], 'PASS')
        self.assertCountEqual(executed, ['Tests.' + name for name in names])

    def test_prebuilt_case_workers_and_gc_sigsegv_bounded_retry(self):
        from product_unit_gate import is_runtime_gc_sigsegv
        gc_log = (
            'REASON: Crashed with exit code 11.\n'
            'Thread "gc-pool-t1" catched unhandled SIGSEGV from native frame.\n'
            '#0 0x623610 in _ZNK12MapleRuntime5GCTib17ForEachBitmapWordEm from libcangjie-runtime.so\n'
        )
        gc_abort_log = (
            'EOFError: plugin exited (rc=-6): Check failed: toRegion2Idx != INVALID_VALUE\n'
            '11598 E CJNative Handle signal: 6.\n'
            '11598 E Thread "gc-main-thread" catched unhandled SIGABRT (Aborted) from native frame.\n'
        )
        self.assertTrue(is_runtime_gc_sigsegv(1, gc_log))
        self.assertTrue(is_runtime_gc_sigsegv(1, gc_abort_log))
        self.assertFalse(is_runtime_gc_sigsegv(0, gc_log))
        self.assertFalse(is_runtime_gc_sigsegv(124, gc_log))
        self.assertFalse(is_runtime_gc_sigsegv(1, 'Expect Failed: left: 0 right: 1\n'))
        attempts = {'Tests.flaky_gc': 0, 'Tests.ok': 0}
        dry_commands = []
        def invoke(command, log, cwd, timeout=900):
            if '--dry-run' in command:
                dry_commands.append(command)
                log.write_text('TCS: Tests, RESULT:\n[ NORUN ] CASE: flaky_gc\n[ NORUN ] CASE: ok\n')
                return 0
            case = command[command.index('--filter') + 1]
            attempts[case] += 1
            if case == 'Tests.flaky_gc' and attempts[case] == 1:
                log.write_text(gc_log)
                return 1
            log.write_text('Summary: TOTAL: 2\nPASSED: 1, SKIPPED: 1, ERROR: 0\nFAILED: 0')
            return 0
        with tempfile.TemporaryDirectory() as temporary, patch('product_unit_gate.run_logged', side_effect=invoke):
            root = Path(temporary)
            result = run_isolated_agent_product(
                root, root, root / 'combined.log', prebuilt=True, case_workers=2, gc_retries=1
            )
            self.assertEqual(result['status'], 'PASS')
            self.assertIn('--skip-build', dry_commands[0])
            self.assertEqual(attempts['Tests.flaky_gc'], 2)
            self.assertEqual(len(result['gc_retries']), 1)
            self.assertTrue((root / result['gc_retries'][0]['log']).is_file())
        # Non-GC failure must never be retried even when gc_retries=1.
        non_gc_attempts = {'count': 0}
        def invoke_fail(command, log, cwd, timeout=900):
            if '--dry-run' in command:
                log.write_text('TCS: Tests, RESULT:\n[ NORUN ] CASE: real_bug\n')
                return 0
            non_gc_attempts['count'] += 1
            log.write_text('Expect Failed: real assertion\nSummary: TOTAL: 1\nPASSED: 0, SKIPPED: 0, ERROR: 0\nFAILED: 1')
            return 1
        with tempfile.TemporaryDirectory() as temporary, patch('product_unit_gate.run_logged', side_effect=invoke_fail):
            root = Path(temporary)
            result = run_isolated_agent_product(root, root, root / 'combined.log', gc_retries=1)
            self.assertEqual(result['status'], 'FAIL')
            self.assertEqual(non_gc_attempts['count'], 1)
            self.assertEqual(result['gc_retries'], [])

    def test_shard_dependency_and_plugin_fixture_trimming(self):
        from product_unit_gate import dependency_preparation_members, required_bundled_plugins, ROOT
        product_deps = dependency_preparation_members(['agent_product'])
        self.assertIn('agent_product', product_deps)
        self.assertNotIn('agent_rpc', product_deps)
        self.assertNotIn('agent_app', product_deps)
        other_deps = dependency_preparation_members(['agent_core', 'agent_rpc', 'agent_app'])
        self.assertNotIn('agent_product', other_deps)
        self.assertIn('agent_rpc', other_deps)
        self.assertIn('agent_app', other_deps)
        other_plugins = [spec[0] for spec in required_bundled_plugins(ROOT, ['agent_core', 'agent_rpc', 'agent_app'])]
        self.assertEqual(other_plugins, ['workflow'])
        product_plugins = [spec[0] for spec in required_bundled_plugins(ROOT, ['agent_product'])]
        self.assertEqual(len(product_plugins), 17)

    def test_reused_plugin_fixture_manifest_verifies_source_and_digest(self):
        from product_unit_gate import load_bundled_plugin_fixtures
        with tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, {'GATE_PLUGIN_FIXTURE': 'stale'}):
            root = Path(temporary).resolve()
            package = self.fixture_package(root)
            digest = hashlib.sha256(b'fixture-binary').hexdigest()
            manifest = root / 'plugin-fixtures-manifest.json'
            manifest.write_text(json.dumps({
                'schema_version': 1,
                'fixtures': {
                    'example': {
                        'package_relpath': package.relative_to(root).as_posix(),
                        'environment': 'GATE_PLUGIN_FIXTURE',
                        'entrypoint_sha256': digest,
                    }
                }
            }))
            specs = [('example', ['true'], 'GATE_PLUGIN_FIXTURE', None)]
            rows = load_bundled_plugin_fixtures(root, manifest, specs)
            self.assertEqual(os.environ['GATE_PLUGIN_FIXTURE'], str(package))
            self.assertEqual(rows[0]['entrypoint_sha256'], digest)
            (package / 'bin/worker').write_bytes(b'tampered')
            with self.assertRaisesRegex(ValueError, 'provenance'):
                load_bundled_plugin_fixtures(root, manifest, specs)

    def test_zero_match_or_wrong_filtered_counts_cannot_pass(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            result, commands = self.run_isolated_fixture(root, 'PluginHttp*')
            self.assertEqual(result['status'], 'FAIL')
            self.assertEqual(result['scope']['selected'], [])
            self.assertEqual(len(commands), 1)
            self.assertIn('no unit-test cases match literal prefix', result['error'])
            result, _ = self.run_isolated_fixture(root, 'PluginHttp', total=2, skipped=1)
            self.assertEqual(result['status'], 'FAIL')
            result, _ = self.run_isolated_fixture(root, 'PluginHttp', passed=0, skipped=3)
            self.assertEqual(result['status'], 'FAIL')

    def test_default_isolated_runner_executes_every_enumerated_case(self):
        with tempfile.TemporaryDirectory() as temporary:
            result, commands = self.run_isolated_fixture(Path(temporary), None)
            self.assertEqual(result['status'], 'PASS')
            self.assertEqual(result['scope']['selected'], result['scope']['enumerated'])
            self.assertEqual((result['total'], result['passed'], result['excluded']), (3, 3, 0))
            self.assertEqual(len(commands), 4)

    def fixture_package(self, root):
        package = root / 'target/plugin-contract-fixtures/candidate/package'
        (package / 'bin').mkdir(parents=True)
        source = root / 'plugins/example'
        source.mkdir(parents=True)
        manifest = dict(id='example', version='1.0.0', entry_kind='native-executable', entrypoint='bin/worker')
        for target in [source, package]:
            (target / 'axyndra.plugin.json').write_text(json.dumps(manifest))
        (package / 'bin/worker').write_bytes(b'fixture-binary')
        (package / 'package-provenance.json').write_text(json.dumps(dict(
            plugin_sha256=hashlib.sha256(b'fixture-binary').hexdigest())))
        return package

    def test_prepared_plugin_path_and_provenance_are_recorded_after_success(self):
        with tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, {'GATE_PLUGIN_FIXTURE': 'stale'}):
            root = Path(temporary).resolve()
            package = self.fixture_package(root)
            command = [sys.executable, '-c', 'print("build and checks passed"); print(' + repr(str(package)) + ')']
            record = prepare_bundled_plugin(root, root, 'example', command, 'GATE_PLUGIN_FIXTURE')
            self.assertEqual(os.environ['GATE_PLUGIN_FIXTURE'], str(package))
            self.assertEqual(record['status'], 'PASS')
            self.assertEqual(record['entrypoint_sha256'], hashlib.sha256(b'fixture-binary').hexdigest())
            self.assertIn('build and checks passed', (root / record['log']).read_text())

    def test_plugin_preparation_fails_closed_without_reusing_inherited_path(self):
        with tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, {'GATE_PLUGIN_FIXTURE': 'stale'}):
            root = Path(temporary).resolve()
            package = self.fixture_package(root)
            commands = [
                [sys.executable, '-c', 'raise SystemExit(7)'],
                [sys.executable, '-c', 'pass'],
                [sys.executable, '-c', 'print("relative/package")'],
                [sys.executable, '-c', 'print(' + repr(str(root)) + ')'],
            ]
            for command in commands:
                with self.subTest(command=command), self.assertRaises(ValueError):
                    prepare_bundled_plugin(root, root, 'example', command, 'GATE_PLUGIN_FIXTURE')
                self.assertEqual(os.environ['GATE_PLUGIN_FIXTURE'], 'stale')
            command = [sys.executable, '-c', 'print(' + repr(str(package)) + ')']
            (package / 'bin/worker').write_bytes(b'changed-after-packaging')
            with self.assertRaisesRegex(ValueError, 'provenance'):
                prepare_bundled_plugin(root, root, 'example', command, 'GATE_PLUGIN_FIXTURE')
            (package / 'axyndra.plugin.json').write_text('{}')
            with self.assertRaisesRegex(ValueError, 'manifest'):
                prepare_bundled_plugin(root, root, 'example', command, 'GATE_PLUGIN_FIXTURE')
            self.assertEqual(os.environ['GATE_PLUGIN_FIXTURE'], 'stale')

    def test_inventory_detects_added_tests_and_removed_members(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'pkg/src').mkdir(parents=True)
            manifest = root / 'cjpm.toml'
            manifest.write_text('[workspace]\nmembers=["pkg"]\ntest-members=["pkg"]\n')
            (root / 'pkg/src/one_test.cj').write_text('test')
            before = inventory(root)
            (root / 'pkg/src/two_test.cj').write_text('test')
            self.assertNotEqual(before, inventory(root))
            manifest.write_text('[workspace]\nmembers=["pkg"]\ntest-members=[]\n')
            with self.assertRaises(ValueError): inventory(root)
            manifest.write_text('[workspace]\nmembers=[]\ntest-members=[]\n')
            with self.assertRaises(ValueError): inventory(root)

    def test_dry_run_cases_preserve_suite_qualified_identity(self):
        report = '''
            TCS: FirstSuite, RESULT:
            [ NORUN  ] CASE: first
            [ NORUN  ] CASE: second
            TCS: SecondSuite, RESULT:
            [ NORUN  ] CASE: first
        '''
        self.assertEqual(dry_run_cases(report), [
            'FirstSuite.first', 'FirstSuite.second', 'SecondSuite.first'
        ])
        with self.assertRaises(ValueError):
            dry_run_cases('[ NORUN  ] CASE: orphan')
        with self.assertRaises(ValueError):
            dry_run_cases('TCS: EmptySuite, RESULT:')

    def test_timeout_terminates_descendants(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            child = root / 'child.py'
            child.write_text("import time\nfrom pathlib import Path\ntime.sleep(0.5)\nPath('survived').touch()\n")
            parent = root / 'parent.py'
            parent.write_text("import subprocess,sys,time\nsubprocess.Popen([sys.executable, 'child.py'])\ntime.sleep(30)\n")
            self.assertEqual(run_logged([sys.executable, str(parent)], root / 'log', root, 0.2), 124)
            subprocess.run([sys.executable, '-c', 'import time; time.sleep(0.6)'], check=True)
            self.assertFalse((root / 'survived').exists())

    def test_real_summary(self):
        self.assertEqual(summary('Summary: TOTAL: 3\n    PASSED: 2, SKIPPED: 0, ERROR: 0\n    FAILED: 1')['failed'], 1)
    def test_fail_closed(self):
        for text in ['build success', 'Summary: TOTAL: 0\n    PASSED: 0, SKIPPED: 0, ERROR: 0\n    FAILED: 0', 'Summary: TOTAL: 2\n    PASSED: 1, SKIPPED: 0, ERROR: 0\n    FAILED: 0']:
            with self.assertRaises(ValueError): summary(text)

class HostIsolationGateTest(unittest.TestCase):
    def test_host_physical_role_preserves_rpc_cap_and_original_host_budget(self):
        from rpc_case_process_watch import run_case, run_host_case, process_custody_closed
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            command = [sys.executable, '-c', 'pass']
            with self.assertRaises(ValueError):
                run_case(command, root / 'rpc.log', 61, cwd=root)
            with self.assertRaises(ValueError):
                run_host_case(command, root / 'over-host.log', 901, cwd=root)
            result = run_host_case(command, root / 'host.log', 61, cwd=root)
            self.assertEqual(result['custody_role'], 'host-case')
            self.assertEqual(result['case_process_seconds'], 61)
            self.assertEqual(result['exit_code'], 0)
            self.assertTrue(process_custody_closed(result))
            self.assertFalse(result['physical_exit_is_data_consumption_ACK'])



class DependencyPreparationTests(unittest.TestCase):
    def test_dependency_preparation_has_no_test_credit_and_commits_bounded_stages(self):
        from product_unit_gate import prepare_workspace_dependencies
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            with patch('product_unit_gate.subprocess.run', return_value=type('Resolved', (), {'stdout': str(root / 'target')})()), patch('rpc_case_process_watch.run_compilation', return_value={'exit_code': 0}) as run:
                rows = prepare_workspace_dependencies(root, root)
            self.assertEqual(len(rows), 8)
            self.assertTrue(all(row['unit_test_credit'] == 0 for row in rows))
            self.assertTrue(all(call.kwargs['seconds'] == 900 for call in run.call_args_list))
            self.assertTrue(all('--incremental' in call.args[0] and '--no-run' in call.args[0] for call in run.call_args_list))

    def test_failed_dependency_stage_stops_without_claiming_following_work(self):
        from product_unit_gate import prepare_workspace_dependencies
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            with patch('product_unit_gate.subprocess.run', return_value=type('Resolved', (), {'stdout': str(root / 'target')})()), patch('rpc_case_process_watch.run_compilation', return_value={'exit_code': 124}) as run:
                with self.assertRaises(ValueError):
                    prepare_workspace_dependencies(root, root)
            self.assertEqual(run.call_count, 1)
            rows = json.loads((root / 'dependency-preparation.json').read_text())
            self.assertEqual(rows[0]['status'], 'FAIL')
            self.assertEqual(rows[0]['unit_test_credit'], 0)

    def test_nested_workspace_member_uses_manifest_package_identity(self):
        from product_unit_gate import preserve_member_unit_artifacts
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            member = root / 'libs/example'; member.mkdir(parents=True)
            (member / 'cjpm.toml').write_text('[package]\nname = "example_package"\n')
            unit = root / 'target/release/unittest_bin'; unit.mkdir(parents=True)
            (unit / 'example_package').write_bytes(b'old-unit')
            rows = preserve_member_unit_artifacts(root, root / 'target', root / 'evidence', 'libs/example')
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]['name'], 'example_package')
            self.assertFalse((unit / 'example_package').exists())

    def test_old_unit_binary_is_preserved_and_test_metadata_cannot_remain_stale(self):
        from product_unit_gate import preserve_previous_unit_artifacts
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); target = root / 'target'; output = root / 'evidence'
            unit = target / 'release/unittest_bin'; unit.mkdir(parents=True)
            (unit / 'agent_product').write_bytes(b'old-unit')
            (unit / 'agent_product$test.cjo').write_bytes(b'old-test-metadata')
            rows = preserve_previous_unit_artifacts(target, output, 'agent_product')
            self.assertEqual(len(rows), 2)
            self.assertFalse((unit / 'agent_product').exists())
            self.assertFalse((unit / 'agent_product$test.cjo').exists())
            self.assertEqual((output / rows[0]['saved']).read_bytes(), b'old-unit')
            self.assertFalse((target / 'release/agent_product').exists())

    def test_cross_filesystem_evidence_retains_verified_old_artifact(self):
        import errno
        from product_unit_gate import preserve_previous_unit_artifacts
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); unit = root / 'target/release/unittest_bin'
            unit.mkdir(parents=True); old = unit / 'agent_product'; old.write_bytes(b'old-unit')
            with patch.object(Path, 'rename', side_effect=OSError(errno.EXDEV, 'different filesystem')):
                rows = preserve_previous_unit_artifacts(root / 'target', root / 'evidence', 'agent_product')
            self.assertFalse(old.exists())
            self.assertEqual((root / 'evidence' / rows[0]['saved']).read_bytes(), b'old-unit')
            self.assertEqual(rows[0]['sha256'], hashlib.sha256(b'old-unit').hexdigest())

    def test_failed_cross_filesystem_copy_cannot_remove_old_artifact(self):
        import errno
        from product_unit_gate import preserve_previous_unit_artifacts
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); unit = root / 'target/release/unittest_bin'
            unit.mkdir(parents=True); old = unit / 'agent_product'; old.write_bytes(b'old-unit')
            with patch.object(Path, 'rename', side_effect=OSError(errno.EXDEV, 'different filesystem')), \
                    patch('product_unit_gate.shutil.copyfileobj', side_effect=OSError('copy failed')):
                with self.assertRaisesRegex(OSError, 'copy failed'):
                    preserve_previous_unit_artifacts(root / 'target', root / 'evidence', 'agent_product')
            self.assertEqual(old.read_bytes(), b'old-unit')


if __name__ == '__main__':
    unittest.main()
