#!/usr/bin/env python3
"""Execute every inventoried workspace unit-test package and retain summaries."""
import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import errno
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import shutil
import subprocess
import sys
import tomllib
import time

ROOT = Path(__file__).resolve().parents[1]

def inventory(root):
    workspace = tomllib.loads((root / 'cjpm.toml').read_text())['workspace']
    found = {}
    for member in workspace['members']:
        files = sorted(p.relative_to(root).as_posix() for p in (root / member / 'src').rglob('*_test.cj'))
        if files:
            if member not in workspace['test-members']:
                raise ValueError(f'test member omitted: {member}')
            found[member] = files
    if not found:
        raise ValueError("empty unit-test inventory")
    return found

def has_compiler_error(text):
    # Compiler diagnostics start a line. Warning source excerpts can contain
    # parameter declarations such as error:AgentError without a diagnostic.
    plain = re.sub(r'\[[0-?]*[ -/]*[@-~]', '', text)
    return re.search(r'^\s*(?:error|fatal error):', plain, re.I | re.M) is not None


def summary(text):
    text = re.sub(r'\x1b\[[0-9;]*m', '', text)
    matches = re.findall(r'Summary: TOTAL:\s*(\d+)\s+PASSED:\s*(\d+),\s*SKIPPED:\s*(\d+),\s*ERROR:\s*(\d+)\s+FAILED:\s*(\d+)', text, re.I)
    if not matches:
        raise ValueError('missing unittest result summary')
    total, passed, skipped, errors, failed = map(int, matches[-1])
    if total == 0 or total != passed + skipped + errors + failed:
        raise ValueError('invalid unittest totals')
    return dict(total=total, passed=passed, failed=failed, skipped=skipped, errors=errors)

def run_logged(command, log, cwd, timeout=900):
    with log.open('w') as output:
        process = subprocess.Popen(command, cwd=cwd, stdout=output, stderr=subprocess.STDOUT,
                                   start_new_session=True)
        try:
            return process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            # Terminate the entire compiler/test tree before starting another package.
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
            return 124


def preserve_previous_unit_artifacts(target, output_dir, member):
    """Keep old evidence, but require a genuinely fresh target unit binary.

    CJPM incremental mode can otherwise retain an existing unit executable
    after a test-only source change. Dependency artifacts are untouched.
    """
    if not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', member):
        raise ValueError('invalid workspace package identity')
    directory = target / 'release/unittest_bin'
    if directory.is_symlink():
        raise ValueError('unit artifact directory must not be a symlink')
    destination = output_dir / 'previous-unit-artifacts' / member
    moved = []
    for name in (member, member + '$test.cjo'):
        path = directory / name
        if path.is_symlink():
            raise ValueError('unit artifact must not be a symlink')
        if path.exists():
            if not path.is_file():
                raise ValueError('unit artifact must be a regular file')
            destination.mkdir(parents=True, exist_ok=True)
            saved = destination / name
            if saved.exists():
                raise ValueError('fresh evidence directory required before preserving old unit artifacts')
            digest = hashlib.sha256(path.read_bytes()).hexdigest()
            try:
                path.rename(saved)
            except OSError as error:
                if error.errno != errno.EXDEV:
                    raise
                # Evidence may live on another filesystem or bind mount.
                # Keep the original until both complete byte sets are verified.
                with path.open('rb') as source, saved.open('xb') as copy:
                    shutil.copyfileobj(source, copy)
                if (hashlib.sha256(saved.read_bytes()).hexdigest() != digest or
                        hashlib.sha256(path.read_bytes()).hexdigest() != digest):
                    raise ValueError('old unit artifact changed during evidence preservation')
                path.unlink()
            moved.append(dict(name=name, sha256=digest, saved=saved.relative_to(output_dir).as_posix()))
    return moved


def resolve_compilation_target(root):
    resolved = subprocess.run([str(root / 'scripts/pinned_cangjie'), '--print-cjpm-target'], cwd=root,
                              check=True, capture_output=True, text=True)
    target = Path(resolved.stdout.strip())
    if not target.is_absolute() or target.is_symlink():
        raise ValueError('wrapper must resolve the exact absolute compilation target')
    return target


def preserve_member_unit_artifacts(root, target, output_dir, member):
    name = tomllib.loads((root / member / 'cjpm.toml').read_text())['package']['name']
    return preserve_previous_unit_artifacts(target, output_dir, name)


WORKSPACE_DEPENDENCY_STAGES = (
    'agent_runtime', 'tool_runtime', 'agent_store', 'agent_core',
    'agent_host_runtime', 'agent_product', 'agent_rpc', 'agent_app',
)


def dependency_preparation_members(selected_packages=None):
    if selected_packages is None:
        return WORKSPACE_DEPENDENCY_STAGES
    selected = set(selected_packages)
    excluded = set()
    if 'agent_product' not in selected:
        excluded.add('agent_product')
    if 'agent_rpc' not in selected and 'agent_app' not in selected:
        excluded.add('agent_rpc')
    if 'agent_app' not in selected:
        excluded.add('agent_app')
    return tuple(m for m in WORKSPACE_DEPENDENCY_STAGES if m not in excluded)


def prepare_workspace_dependencies(root, output_dir, selected_packages=None):
    """Prepare the existing DAG in bounded stages, with no unit-test credit.

    CJPM test defaults to rebuilding dependencies. A killed monolithic build
    does not commit its incremental index, so repeating it cannot advance.
    Test dependencies use --export-for-test, so ordinary production builds
    cannot prime this cache. Existing layer boundaries commit successful
    test-profile cache steps, without executing or crediting any test case.
    The later inventory and cases still validate all current sources at -O2.
    """
    from rpc_case_process_watch import run_compilation
    target = resolve_compilation_target(root)
    records = []
    for member in dependency_preparation_members(selected_packages):
        preserved = preserve_previous_unit_artifacts(target, output_dir, member)
        log = output_dir / (member + '.dependency-build.log')
        command = [str(root / 'scripts/pinned_cangjie'), 'cjpm', 'test', '--incremental', '--no-run', '-m', member]
        process = run_compilation(command, log, seconds=900, cwd=root)
        record = dict(member=member, command=command, log=log.name, process=process,
                      unit_test_credit=0, previous_unit_artifacts=preserved, status='PASS' if process['exit_code'] == 0 else 'FAIL')
        records.append(record)
        (output_dir / 'dependency-preparation.json').write_text(json.dumps(records, indent=2) + '\n')
        if process['exit_code'] != 0:
            raise ValueError(f'{member} dependency preparation failed; see {log.name}')
    return records


def dry_run_cases(text):
    suite = None
    cases = []
    for line in text.splitlines():
        suite_match = re.match(r'\s*TCS:\s+([A-Za-z_][A-Za-z0-9_]*)', line)
        if suite_match:
            suite = suite_match.group(1)
            continue
        case_match = re.match(r'\s*\[\s*NORUN\s*\]\s+CASE:\s+([A-Za-z_][A-Za-z0-9_]*)', line)
        if case_match:
            if suite is None:
                raise ValueError('dry-run case appeared before its test suite')
            cases.append(f'{suite}.{case_match.group(1)}')
    if not cases:
        raise ValueError('dry run returned no unit-test cases')
    if len(cases) != len(set(cases)):
        raise ValueError('dry run returned duplicate unit-test cases')
    return cases


def validate_bundled_plugin_package(root, directory, package, environment_name, manifest_directory=None):
    package = Path(package).resolve(strict=True)
    artifacts = (root / 'target/plugin-contract-fixtures').resolve()
    if not package.is_dir() or not package.is_relative_to(artifacts):
        raise ValueError(f'{directory} plugin fixture is outside its generated artifact directory')
    manifest_path = package / 'axyndra.plugin.json'
    manifest = json.loads(manifest_path.read_text())
    expected = json.loads((root / 'plugins' / (manifest_directory or directory) /
                           'axyndra.plugin.json').read_text())
    if manifest != expected or manifest.get('entry_kind') != 'native-executable':
        raise ValueError(f'{directory} plugin fixture manifest differs from the current source')
    entrypoint = Path(manifest['entrypoint'])
    binary = (package / entrypoint).resolve(strict=True)
    if entrypoint.is_absolute() or not binary.is_relative_to(package) or not binary.is_file():
        raise ValueError(f'{directory} plugin fixture entrypoint escapes its package')
    digest = hashlib.sha256(binary.read_bytes()).hexdigest()
    provenance = json.loads((package / 'package-provenance.json').read_text())
    if provenance.get('plugin_sha256') != digest:
        raise ValueError(f'{directory} plugin fixture binary differs from its package provenance')
    os.environ[environment_name] = str(package)
    return package, digest, provenance


def prepare_bundled_plugin(root, output_dir, directory, command, environment_name,
                           manifest_directory=None, gc_retries=0):
    """Build and check a fresh package; inherited fixture paths are not reused."""
    log = output_dir / f'{directory}-plugin-fixture.log'
    process_evidence = None
    retries = []
    max_retries = max(0, int(gc_retries))
    exit_code = 1
    for attempt in range(max_retries + 1):
        if directory in ('memory', 'memory_latest_context'):
            from fixture_budget import MEMORY_FIXTURE_SECONDS
            from rpc_case_process_watch import run_fixture
            process_evidence = run_fixture(command, log, MEMORY_FIXTURE_SECONDS, cwd=root)
            exit_code = process_evidence['exit_code']
        else:
            exit_code = run_logged(command, log, root)
        if exit_code == 0:
            break
        log_text = log.read_text(errors='replace') if log.is_file() else ''
        if attempt < max_retries and is_runtime_gc_sigsegv(exit_code, log_text):
            retry_log = output_dir / f'{directory}-plugin-fixture.gc-attempt-{attempt + 1}.log'
            shutil.copyfile(log, retry_log)
            retries.append({
                'plugin': directory,
                'attempt': attempt + 1,
                'exit_code': exit_code,
                'log': retry_log.name,
            })
            continue
        break
    if exit_code != 0:
        raise ValueError(f'{directory} plugin fixture preparation failed: {exit_code}; see {log.name}')
    lines = [line.strip() for line in log.read_text(errors='replace').splitlines() if line.strip()]
    if not lines:
        raise ValueError(f'{directory} plugin fixture omitted its package path')
    package = Path(lines[-1])
    if not package.is_absolute():
        raise ValueError(f'{directory} plugin fixture returned a relative package path')
    package, digest, provenance = validate_bundled_plugin_package(
        root, directory, package, environment_name, manifest_directory=manifest_directory
    )
    return dict(plugin=directory, command=command, log=log.name, status='PASS',
                package=str(package),
                package_relpath=package.relative_to(root.resolve()).as_posix(),
                environment=environment_name,
                entrypoint_sha256=digest, package_provenance=provenance,
                process_evidence=process_evidence, gc_retries=retries)


def bundled_plugin_specs(root):
    return [
        ('ast', [sys.executable, str(root / 'scripts/prepare_ast_plugin.py')], 'AXYNDRA_AST_PLUGIN_PACKAGE', None),
        ('web_search', ['bash', str(root / 'scripts/prepare_web_search_plugin.sh')], 'AXYNDRA_WEB_SEARCH_PLUGIN_PACKAGE', None),
        ('mcp', [sys.executable, str(root / 'scripts/prepare_mcp_plugin.py')], 'AXYNDRA_MCP_CLIENT_PLUGIN_PACKAGE', None),
        ('github', [sys.executable, str(root / 'scripts/prepare_github_plugin.py')], 'AXYNDRA_GITHUB_PLUGIN_PACKAGE', None),
        ('workspace', [sys.executable, str(root / 'scripts/prepare_workspace_plugin.py')], 'AXYNDRA_WORKSPACE_PLUGIN_PACKAGE', None),
        ('program', [sys.executable, str(root / 'scripts/prepare_program_plugin.py')], 'AXYNDRA_PROGRAM_PLUGIN_PACKAGE', None),
        ('eval', [sys.executable, str(root / 'scripts/prepare_eval_plugin.py')], 'AXYNDRA_EVAL_PLUGIN_PACKAGE', None),
        ('shell', [sys.executable, str(root / 'scripts/prepare_shell_plugin.py')], 'AXYNDRA_SHELL_PLUGIN_PACKAGE', None),
        ('shell_readonly', [sys.executable, str(root / 'scripts/prepare_shell_readonly_plugin.py')], 'AXYNDRA_SHELL_READONLY_PLUGIN_PACKAGE', None),
        ('lsp', [sys.executable, str(root / 'scripts/prepare_language_plugin.py'), '--plugin', 'lsp'], 'AXYNDRA_LSP_PLUGIN_PACKAGE', None),
        ('dap', [sys.executable, str(root / 'scripts/prepare_language_plugin.py'), '--plugin', 'dap'], 'AXYNDRA_DAP_PLUGIN_PACKAGE', None),
        ('skills', [sys.executable, str(root / 'scripts/prepare_skills_plugin.py')], 'AXYNDRA_SKILLS_PLUGIN_PACKAGE', None),
        ('compaction', [sys.executable, str(root / 'scripts/prepare_compaction_plugin.py')], 'AXYNDRA_COMPACTION_PLUGIN_PACKAGE', None),
        ('memory', [sys.executable, str(root / 'scripts/prepare_memory_plugin.py')], 'AXYNDRA_MEMORY_PLUGIN_PACKAGE', None),
        # The latest-journal application cases require a freshly built
        # latest-context package; without this variable they cannot even
        # construct their fixture (E703/E704).
        ('memory_latest_context', [sys.executable, str(root / 'scripts/prepare_memory_latest_context_plugin.py')],
         'AXYNDRA_MEMORY_LATEST_CONTEXT_PLUGIN_PACKAGE', 'memory'),
        ('workflow', [sys.executable, str(root / 'scripts/prepare_workflow_plugin.py')], 'AXYNDRA_WORKFLOW_PLUGIN_PACKAGE', None),
        ('model_providers', ['bash', str(root / 'scripts/prepare_model_provider_plugin.sh')], 'AXYNDRA_MODEL_PROVIDER_PLUGIN_PACKAGE', None),
    ]


def required_bundled_plugins(root, selected_packages):
    specs = bundled_plugin_specs(root)
    if selected_packages is None or 'agent_product' in selected_packages:
        return specs
    if 'agent_app' in selected_packages:
        return [spec for spec in specs if spec[0] == 'workflow']
    return []


def prepare_bundled_plugins(root, output_dir, specs, max_workers=None, gc_retries=0):
    if not specs:
        return []
    workers = max(1, max_workers if max_workers is not None else min(3, os.cpu_count() or 3))
    if workers > 1 and len(specs) > 1:
        # Warm shared native deps, network bridge, and ~/.cjpm/git cache (yjson)
        # once before spawning parallel plugin builds so workers do not race on
        # prepare_native_deps.sh or cloning git dependencies into ~/.cjpm/git.
        pinned = root / 'scripts/pinned_cangjie'
        if pinned.is_file():
            warmup_log = output_dir / 'plugin-fixtures-warmup.log'
            warmup_rc = run_logged([str(pinned), 'cjpm', 'build', '-m', 'libs/yjson_support'], warmup_log, root)
            if warmup_rc != 0:
                raise ValueError(f'plugin fixture warmup failed: {warmup_rc}; see {warmup_log.name}')
    # Plugins sharing one source directory (memory / memory_latest_context)
    # must build sequentially with respect to each other, while independent
    # plugins build in parallel.
    groups = {}
    order = []
    for spec in specs:
        key = spec[3] or spec[0]
        if key not in groups:
            groups[key] = []
            order.append(key)
        groups[key].append(spec)

    def run_group(group_specs):
        out = []
        for directory, command, environment_name, manifest_directory in group_specs:
            out.append(prepare_bundled_plugin(
                root, output_dir, directory, command, environment_name,
                manifest_directory=manifest_directory, gc_retries=gc_retries
            ))
        return out

    records_by_plugin = {}
    if workers == 1 or len(order) <= 1:
        for key in order:
            for record in run_group(groups[key]):
                records_by_plugin[record['plugin']] = record
    else:
        with ThreadPoolExecutor(max_workers=min(workers, len(order))) as pool:
            futures = {pool.submit(run_group, groups[key]): key for key in order}
            for future in as_completed(futures):
                for record in future.result():
                    records_by_plugin[record['plugin']] = record
    return [records_by_plugin[spec[0]] for spec in specs]


def load_bundled_plugin_fixtures(root, manifest_path, specs):
    data = json.loads(Path(manifest_path).read_text(encoding='utf-8'))
    if data.get('schema_version') != 1 or not isinstance(data.get('fixtures'), dict):
        raise ValueError('invalid plugin fixtures manifest')
    fixtures = data['fixtures']
    records = []
    for directory, _command, environment_name, manifest_directory in specs:
        entry = fixtures.get(directory)
        if not isinstance(entry, dict) or not entry.get('package_relpath'):
            raise ValueError(f'{directory} plugin fixture missing from manifest')
        package, digest, provenance = validate_bundled_plugin_package(
            root, directory, root.resolve() / entry['package_relpath'], environment_name,
            manifest_directory=manifest_directory
        )
        if entry.get('entrypoint_sha256') and entry['entrypoint_sha256'] != digest:
            raise ValueError(f'{directory} plugin fixture digest differs from manifest')
        records.append(dict(
            plugin=directory, status='PASS', reused=True,
            package=str(package), package_relpath=entry['package_relpath'],
            environment=environment_name, entrypoint_sha256=digest,
            package_provenance=provenance
        ))
    return records


def requested_scope(found, expected, package=None, case_prefix=None, inventory_only=False):
    # Validate the complete inventory before narrowing execution. A focused
    # run must not conceal newly added tests in an unselected package.
    if found != expected:
        changed = sorted(member for member in found.keys() | expected.keys() if found.get(member) != expected.get(member))
        raise ValueError('unit-test inventory differs for ' + ', '.join(changed) + '; review scripts/product_unit_inventory.json against manifest inventory')
    if package is not None and package not in found:
        raise ValueError(f'unknown unit-test package: {package}')
    if case_prefix is not None:
        if not case_prefix or package != 'agent_product':
            raise ValueError('--case-prefix requires a nonempty literal prefix and --package agent_product')
        if inventory_only:
            raise ValueError('--case-prefix requires execution and cannot be combined with --inventory-only')
    return {
        'kind': 'targeted' if package is not None else 'full',
        'requested': {'package': package, 'case_prefix': case_prefix},
        'enumerated_packages': list(found),
        'selected_packages': [package] if package is not None else list(found),
        'enumerated_cases': {},
        'selected_cases': {},
    }


def isolated_case_timeouts(name):
    # This case imports and hashes the separately packaged native search
    # artifact on the mounted workspace. Actual runs reached 54 seconds;
    # leave a bounded margin without extending HTTP deadlines or other cases.
    if name == 'PluginHttpServiceTests.separatelyPackagedWebSearchUsesRealProductGatewayAndSearxOrigin':
        return 90, 120
    # Observed at 58.8s passing / 60.0s timeout on CI runners; keep a bounded margin.
    if name == 'PluginServicePayloadTests.realThreeMibInputAndSixMibResultRemainCompleteCanonicalFacts':
        return 120, 150

    # These exact fixtures already own longer bounded work: one 120-second
    # Model request, or two sequential 60-second Shell calls plus cleanup.
    # Match the previously authorized isolated diagnostic runner bounds only;
    # provider/service deadlines, payload limits and assertions stay unchanged.
    if name in (
        'ModelWireEnvelopeTests.installedMessagesMatchesObservedOldNearEightMiBSemanticSuccess',
        'PluginTransportBudgetTests.realShellSixteenMibAsciiAndEscapedNulKeepExactArtifactsAndReceipts',
    ):
        return 150, 180
    if name == 'InstalledNativeLatestJournalApplicationTests.genuineRecord3001AndEveryOriginalHistoricalFactReachOneRoot':
        return 180, 210
    if name == 'InstalledNativeLatestJournalApplicationTests.genuine63MiBRecordCannotBeReducedToOldSevenBodyWindows':
        return 540, 600
    return 60, 90


OTHER_SHARD_0_PACKAGES = frozenset({
    'agent_host_runtime',
    'agent_store',
    'agent_core',
    'agent_domain',
    'agent_runtime',
    'tool_runtime',
    'persistence_runtime',
    'agent_extension_runtime',
    'agent_plugin_registry',
})
OTHER_SHARD_2_PACKAGES = frozenset({'agent_rpc'})
OTHER_SHARDS = ('other-0', 'other-1', 'other-2')
PRODUCT_SHARDS = tuple(f'product-{index}' for index in range(8))
ALL_CI_SHARDS = ('other', *OTHER_SHARDS, *PRODUCT_SHARDS)


def shard_members(found, shard):
    if shard == 'other':
        return [member for member in found if member != 'agent_product']
    if shard == 'other-0':
        return [member for member in found if member != 'agent_product' and member in OTHER_SHARD_0_PACKAGES]
    if shard == 'other-1':
        return [
            member for member in found
            if member != 'agent_product'
            and member not in OTHER_SHARD_0_PACKAGES
            and member not in OTHER_SHARD_2_PACKAGES
        ]
    if shard == 'other-2':
        return [member for member in found if member != 'agent_product' and member in OTHER_SHARD_2_PACKAGES]
    if shard in PRODUCT_SHARDS:
        return ['agent_product']
    raise ValueError(f'unknown CI shard: {shard}')


def is_runtime_gc_sigsegv(exit_code, text):
    """Match only upstream Cangjie runtime GC crashes, never test/assertion failures."""
    if exit_code in (0, 124):
        return False
    has_segv = ('SIGSEGV' in text) or ('Crashed with exit code 11' in text)
    has_maple = ('MapleRuntime' in text) and (
        'libcangjie-runtime.so' in text or 'gc-pool-' in text or 'gc-main-thread' in text
    )
    if has_segv and has_maple:
        return True
    has_gc_abort = (('SIGABRT' in text) or ('CJNative Handle signal: 6' in text)) and (
        'gc-main-thread' in text and 'Check failed: toRegion2Idx != INVALID_VALUE' in text
    )
    return has_gc_abort


def run_isolated_agent_product(root, output_dir, log, case_prefix=None, shard=None,
                               prebuilt=False, case_workers=1, gc_retries=0):
    base = [str(root / 'scripts/pinned_cangjie'), 'cjpm', 'test', '-m', 'agent_product']
    dry_log = output_dir / 'agent_product.dry-run.log'
    dry_flag = '--skip-build' if prebuilt else '--incremental'
    dry_command = base + [dry_flag, '--dry-run', '--no-color', '--no-progress']
    dry_exit = run_logged(dry_command, dry_log, root)
    record = {
        'member': 'agent_product',
        'command': dry_command,
        'log': log.name,
        'dry_run_log': dry_log.name,
        'exit_code': dry_exit,
        'status': 'FAIL',
        'prebuilt': prebuilt,
        'case_workers': max(1, int(case_workers)),
        'gc_retries': [],
    }
    dry_text = dry_log.read_text(errors='replace')
    log.write_text(dry_text)
    if dry_exit != 0:
        record['error'] = 'agent_product dry run failed'
        return record
    try:
        enumerated = dry_run_cases(dry_text)
        if shard is not None:
            # Compiler enumeration order may differ across clean runners.
            cases = sorted(enumerated)[PRODUCT_SHARDS.index(shard)::len(PRODUCT_SHARDS)]
        else:
            cases = [name for name in enumerated if case_prefix is None or name.startswith(case_prefix)]
        record['scope'] = {
            'requested': {'case_prefix': case_prefix},
            'enumerated': enumerated,
            'selected': cases,
        }
        record['enumerated_case_count'] = len(enumerated)
        record['selected_case_count'] = len(cases)
        record['excluded'] = len(enumerated) - len(cases)
        if not cases:
            raise ValueError(f'no unit-test cases match literal prefix: {case_prefix}')
    except ValueError as error:
        record['error'] = str(error)
        return record
    case_dir = output_dir / 'agent_product-cases'
    case_dir.mkdir(exist_ok=True)
    record['case_count'] = len(cases)
    record['case_logs'] = []
    record['case_timeouts'] = {}
    max_retries = max(0, int(gc_retries))
    workers = max(1, int(case_workers))
    for name in cases:
        case_seconds, process_seconds = isolated_case_timeouts(name)
        record['case_timeouts'][name] = {'case_seconds': case_seconds, 'process_seconds': process_seconds}

    def execute_one(index, name):
        case_log = case_dir / f'{index + 1:03d}-{name}.log'
        case_seconds = record['case_timeouts'][name]['case_seconds']
        process_seconds = record['case_timeouts'][name]['process_seconds']
        command = base + [
            '--skip-build', '--filter', name, '--parallel', '1',
            f'--timeout-each={case_seconds}s', '--no-color', '--no-progress'
        ]
        retries = []
        for attempt in range(max_retries + 1):
            exit_code = run_logged(command, case_log, root, timeout=process_seconds)
            case_text = case_log.read_text(errors='replace')
            try:
                observed = summary(case_text)
                valid = (
                    exit_code == 0 and observed['total'] == len(enumerated) and
                    observed['passed'] == 1 and observed['skipped'] == len(enumerated) - 1 and
                    observed['failed'] == 0 and observed['errors'] == 0
                )
            except ValueError:
                valid = False
            if valid:
                return index, name, True, 0, case_log.relative_to(output_dir).as_posix(), case_text, retries
            if attempt < max_retries and is_runtime_gc_sigsegv(exit_code, case_text):
                retry_log = case_dir / f'{index + 1:03d}-{name}.gc-attempt-{attempt + 1}.log'
                shutil.copyfile(case_log, retry_log)
                retries.append({
                    'case': name,
                    'attempt': attempt + 1,
                    'exit_code': exit_code,
                    'log': retry_log.relative_to(output_dir).as_posix(),
                })
                continue
            return index, name, False, exit_code, case_log.relative_to(output_dir).as_posix(), case_text, retries
        return index, name, False, 1, case_log.relative_to(output_dir).as_posix(), '', retries

    def record_outcome(name, relative_log, case_text, retries):
        record['case_logs'].append(relative_log)
        if retries:
            record['gc_retries'].extend(retries)
        with log.open('a') as combined:
            combined.write(f'\n===== {name} =====\n')
            combined.write(case_text)

    passed = 0
    if workers == 1:
        for index, name in enumerate(cases):
            _idx, _name, valid, exit_code, relative_log, case_text, retries = execute_one(index, name)
            record_outcome(name, relative_log, case_text, retries)
            if not valid:
                record.update(
                    exit_code=exit_code if exit_code != 0 else 1,
                    total=len(cases), passed=passed,
                    failed=1, errors=0, skipped=len(cases) - passed - 1,
                    error=f'isolated unit-test case failed: {name}'
                )
                return record
            passed += 1
    else:
        pending = {}
        next_submit = 0
        failed_result = None
        completed_results = {}
        with ThreadPoolExecutor(max_workers=workers) as pool:
            while next_submit < len(cases) and len(pending) < workers:
                fut = pool.submit(execute_one, next_submit, cases[next_submit])
                pending[fut] = next_submit
                next_submit += 1
            while pending:
                done = next(as_completed(pending))
                pending.pop(done)
                res = done.result()
                completed_results[res[0]] = res
                if not res[2] and failed_result is None:
                    failed_result = res
                while failed_result is None and next_submit < len(cases) and len(pending) < workers:
                    fut = pool.submit(execute_one, next_submit, cases[next_submit])
                    pending[fut] = next_submit
                    next_submit += 1
        for idx in sorted(completed_results):
            _idx, name, valid, exit_code, relative_log, case_text, retries = completed_results[idx]
            record_outcome(name, relative_log, case_text, retries)
            if valid:
                passed += 1
        if failed_result is not None:
            _idx, name, _valid, exit_code, _rel, _txt, _ret = failed_result
            failed_count = sum(1 for r in completed_results.values() if not r[2])
            record.update(
                exit_code=exit_code if exit_code != 0 else 1,
                total=len(cases), passed=passed,
                failed=failed_count, errors=0, skipped=len(cases) - passed - failed_count,
                error=f'isolated unit-test case failed: {name}'
            )
            return record
    record.update(
        exit_code=0, total=len(cases), passed=passed,
        failed=0, errors=0, skipped=0, status='PASS'
    )
    return record


def run_isolated_agent_host_runtime(root, output_dir, log):
    """Execute every Host case without sharing intentional PaidHeld debt."""
    from rpc_unit_isolation import qualified_filtered_result, _rpc_source_inputs, _rpc_compiled_inputs
    from rpc_case_process_watch import run_host_case, process_custody_closed

    member = 'agent_host_runtime'
    base = [str(root / 'scripts/pinned_cangjie'), 'cjpm', 'test', '-m', member]
    dry_log = output_dir / (member + '.dry-run.log')
    command = base + ['--incremental', '--dry-run', '--no-color', '--no-progress']
    record = dict(member=member, command=command, log=log.name, dry_run_log=dry_log.name,
                  exit_code=1, status='FAIL', case_logs=[], runtime_total_seconds=900,
                  case_timeout_seconds=60, case_process_seconds=90,
                  physical_exit_is_data_consumption_ACK=False)
    deadline = time.monotonic() + 900
    try:
        # Prepare the original launcher once. Re-running all Native/SDK
        # preparation for every --skip-build case wastes the module budget.
        runtime_names = ('CANGJIE_HOME', 'CANGJIE_ROOT', 'CANGJIE_PATH', 'CANGJIE_STDX_PATH',
                         'CANGJIE_SDK_ROOT', 'AXYNDRA_SDK_ROOT', 'AXYNDRA_STDX_ROOT',
                         'AXYNDRA_NATIVE_ROOT', 'AXYNDRA_NETWORK_BRIDGE',
                         'LD_LIBRARY_PATH', 'PATH', 'DISABLE_ZOXIDE')
        optional_names = ('AXYNDRA_CLANG_RUNTIME_PATH',)
        runtime_log = output_dir / (member + '.runtime.log')
        capture = ('import json,os; print(json.dumps({key:os.environ[key] for key in ' +
                   repr(runtime_names + optional_names) + ' if key in os.environ}))')
        prepare_command = [base[0], sys.executable, '-c', capture]
        prepare_exit = run_logged(prepare_command, runtime_log, root)
        record['runtime_preparation'] = dict(command=prepare_command, log=runtime_log.name,
                                           exit_code=prepare_exit,
                                           log_sha256=hashlib.sha256(runtime_log.read_bytes()).hexdigest())
        if prepare_exit:
            raise ValueError('Host original runtime preparation failed')
        runtime = json.loads(runtime_log.read_text(errors='strict').splitlines()[-1])
        if (not set(runtime_names).issubset(runtime) or
                not set(runtime).issubset(runtime_names + optional_names) or
                not all(isinstance(value, str) and value for value in runtime.values())):
            raise ValueError('Host original launcher runtime is incomplete')
        os.environ.update(runtime)
        base = [str(Path(runtime['CANGJIE_HOME']) / 'tools/bin/cjpm'), 'test', '-m', member, '--timeout-each=60s']
        command = base + ['--incremental', '--dry-run', '--no-color', '--no-progress']
        record['command'] = command
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise ValueError('Host original whole-module deadline expired')
        code = run_logged(command, dry_log, root, timeout=remaining)
        text = dry_log.read_text(errors='strict')
        log.write_text(text)
        if code or has_compiler_error(text):
            raise ValueError('Host complete compilation/enumeration failed')
        cases = dry_run_cases(text)
        totals = re.findall(r'Summary: TOTAL:\s*(\d+),\s*SKIPPED:\s*(\d+)', text)
        if not totals or any(int(total) != len(cases) or int(skipped) != 0 for total, skipped in totals):
            raise ValueError('Host enumeration omitted or skipped compiled identities')
        record.update(scope=dict(enumerated=cases, selected=list(cases)),
                      enumerated_case_count=len(cases), selected_case_count=len(cases),
                      case_count=len(cases), total=len(cases), passed=0, failed=0, errors=0, skipped=0)
        source = _rpc_source_inputs(root)
        compiled = _rpc_compiled_inputs(root)
        record.update(source_inputs=source, compiled_inputs=compiled)
        directory = output_dir / (member + '-cases')
        directory.mkdir(exist_ok=False)
        for index, name in enumerate(cases):
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise ValueError('Host original whole-module deadline expired')
            case_log = directory / f'{index + 1:03d}-{name}.log'
            # Keep the original SDK case deadline and whole-module budget.
            command = base + ['--skip-build', '--filter', name, '--parallel', '1', '--no-color', '--no-progress']
            observation = dict(qualified_case=name, command=command,
                               log=case_log.relative_to(output_dir).as_posix(),
                               remaining_module_seconds=remaining, process={}, status='FAIL')
            record['case_logs'].append(observation)
            process = run_host_case(command, case_log, min(remaining, 90), cwd=root)
            observation['process'] = process
            observation['log_sha256'] = hashlib.sha256(case_log.read_bytes()).hexdigest()
            with log.open('ab') as combined:
                combined.write(('\nHost case: ' + name + '\n').encode())
                combined.write(case_log.read_bytes())
            try:
                observed = qualified_filtered_result(case_log.read_bytes(), member, name, cases)
                observation['result'] = observed
                valid = (process['exit_code'] == 0 and not process['timed_out'] and
                         process_custody_closed(process) and observed['summary']['passed'] == 1 and
                         not has_compiler_error(case_log.read_text(errors='strict')))
            except (AssertionError, UnicodeError, ValueError) as error:
                observation['error'] = str(error)
                valid = False
            if valid:
                observation['status'] = 'PASS'
                record['passed'] += 1
            elif observation.get('result', {}).get('summary', {}).get('failed') == 1:
                record['failed'] += 1
            else:
                record['errors'] += 1
            (output_dir / (member + '.isolation.json')).write_text(json.dumps(record, indent=2) + '\n')
        record['source_inputs_unchanged'] = _rpc_source_inputs(root) == source
        record['compiled_inputs_unchanged'] = _rpc_compiled_inputs(root) == compiled
        if not record['source_inputs_unchanged'] or not record['compiled_inputs_unchanged']:
            raise ValueError('Host source or compiled inputs changed during isolated execution')
        if time.monotonic() > deadline:
            raise ValueError('Host original whole-module deadline expired')
        if record['passed'] == len(cases):
            record.update(status='PASS', exit_code=0)
    except (OSError, ValueError, KeyError, UnicodeError) as error:
        record['error'] = str(error)
    (output_dir / (member + '.isolation.json')).write_text(json.dumps(record, indent=2) + '\n')
    return record


def configure_http_fixture_environment(root):
    fixture = root.resolve() / 'support_tests/native_plugin_fixture'
    origin = fixture / 'http_stream_origin.py'
    peer = fixture / 'mcp_http_peer.py'
    if not origin.is_file():
        raise ValueError('native HTTP stream origin fixture is missing')
    if not peer.is_file():
        raise ValueError('real MCP HTTP Product peer fixture is missing')
    os.environ['AXYNDRA_MCP_HTTP_TEST_SERVER'] = str(peer)
    return {
        'http_stream_origin_sha256': hashlib.sha256(origin.read_bytes()).hexdigest(),
        'mcp_http_product_peer_sha256': hashlib.sha256(peer.read_bytes()).hexdigest(),
    }


def configure_ordinary_request_fixture_environment(root):
    selected_root = root.resolve()
    fixture = selected_root / "support_tests/ordinary_request_payload_host_fixture/peer.py"
    if not fixture.is_file():
        raise ValueError("ordinary service-request peer fixture is missing")
    # Bind to this selected source, not a possibly inherited different snapshot.
    os.environ["AXYNDRA_REPO_ROOT"] = str(selected_root)
    return {"ordinary_request_payload_peer_sha256": hashlib.sha256(fixture.read_bytes()).hexdigest()}



def configure_service_fixture_environment(root):
    root = root.resolve()
    fixtures = {
        'main': root / 'support_tests/plugin_mcp_service_peer/main.py',
        'environment': root / 'support_tests/plugin_mcp_service_peer/environment.py',
        'host_network': root / 'support_tests/plugin_mcp_service_peer/host_network.py',
        'capacity': root / 'plugins/mcp/tests/capacity_server.py',
        'payload': root / 'plugins/mcp/tests/payload_server.py',
    }
    for name, path in fixtures.items():
        if not path.is_file():
            raise ValueError(f'real MCP service {name} fixture is missing')
    hashes = {path.relative_to(root).as_posix(): hashlib.sha256(path.read_bytes()).hexdigest()
              for path in fixtures.values()}
    os.environ['AXYNDRA_MCP_TEST_SERVER'] = str(fixtures['main'])
    os.environ['AXYNDRA_MCP_CAPACITY_SERVER'] = str(fixtures['capacity'])
    os.environ['AXYNDRA_MCP_PAYLOAD_SERVER'] = str(fixtures['payload'])
    return {'mcp_service_fixture_sha256': hashes}


def configure_business_fixture_environment(root):
    root = root.resolve()
    fixtures = {
        'AXYNDRA_GITHUB_TEST_COMMAND': root / 'support_tests/plugin_github_service_peer/command.py',
        'AXYNDRA_READ_VIEW_PLUGIN_FIXTURE': root / 'support_tests/read_view_fixture/main.py',
        'AXYNDRA_DOCUMENT_PLUGIN_FIXTURE': root / 'support_tests/plugin_document_fixture/main.py',
        'AXYNDRA_DATA_ONLY_PLUGIN_FIXTURE': root / 'support_tests/plugin_data_only_fixture/main.py',
        'AXYNDRA_WORKFLOW_MIXED_FIXTURE': root / 'support_tests/plugin_document_fixture/mixed_provider.py',
    }
    for name, path in fixtures.items():
        if not path.is_file():
            raise ValueError(f'real Product {name} fixture is missing')
    hashes = {path.relative_to(root).as_posix(): hashlib.sha256(path.read_bytes()).hexdigest()
              for path in fixtures.values()}
    for name, path in fixtures.items():
        os.environ[name] = str(path)
    return {'business_fixture_sha256': hashes}
def configure_language_fixture_environment(root):
    root = root.resolve()
    fixtures = {
        'AXYNDRA_LSP_TEST_SERVER': root / 'plugins/lsp/tests/lsp_peer.py',
        'AXYNDRA_DAP_TEST_SERVER': root / 'plugins/dap/tests/dap_peer.py',
        'AXYNDRA_DAP_OWNED_TEST_SERVER': root / 'plugins/dap/tests/dap_owned_peer.py',
    }
    for name, path in fixtures.items():
        if not path.is_file():
            raise ValueError(f'real language {name} fixture is missing')
    hashes = {path.relative_to(root).as_posix(): hashlib.sha256(path.read_bytes()).hexdigest()
              for path in fixtures.values()}
    for name, path in fixtures.items():
        os.environ[name] = str(path)
    return {'language_fixture_sha256': hashes}


def configure_installed_model_fixture_environment(root):
    origin = root.resolve() / 'plugins/model_providers/tests/origin.py'
    adapter_fixture = root.resolve() / 'plugins/model_providers/check.py'
    paths = [origin, adapter_fixture]
    if any(not path.is_file() for path in paths):
        raise ValueError('real installed model HTTP origin fixture is missing')
    os.environ['AXYNDRA_MODEL_PROVIDER_ORIGIN'] = str(origin)
    return {'installed_model_fixture_sha256': {
        path.relative_to(root.resolve()).as_posix(): hashlib.sha256(path.read_bytes()).hexdigest()
        for path in paths}}


def configure_model_provider_fixture_environment(root):
    peer = root.resolve() / 'support_tests/model_provider_peer/main.py'
    if not peer.is_file():
        raise ValueError('real model provider process fixture is missing')
    os.environ['AXYNDRA_MODEL_PROVIDER_PEER'] = str(peer)
    return {'model_provider_peer_sha256': hashlib.sha256(peer.read_bytes()).hexdigest()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output-dir', type=Path, default=Path(os.environ.get('AXYNDRA_EVIDENCE_DIR', 'target/gate-evidence')) / 'unit-tests')
    parser.add_argument('--inventory-only', action='store_true')
    parser.add_argument('--package', help='execute only this inventoried package after validating the entire inventory')
    parser.add_argument('--case-prefix', help='literal suite-qualified prefix; requires --package agent_product')
    parser.add_argument('--ci-shard', choices=ALL_CI_SHARDS)
    parser.add_argument('--prepare-plugin-fixtures-only', action='store_true',
                        help='build and validate all bundled plugin fixtures in parallel and write a reusable manifest')
    parser.add_argument('--reuse-cached-manifest', type=Path,
                        help='with --prepare-plugin-fixtures-only, verify and reuse cached fixtures if valid')
    parser.add_argument('--build-product-tests-only', action='store_true',
                        help='compile agent_product test binary and dependencies without executing test cases')
    parser.add_argument('--prebuilt-product-tests', action='store_true',
                        help='reuse prebuilt agent_product test binary (--skip-build) instead of recompiling')
    parser.add_argument('--case-workers', type=int, default=1,
                        help='bounded parallel isolated case workers for agent_product (default: 1)')
    parser.add_argument('--gc-retries', type=int, default=0,
                        help='max single-case retries exclusively on upstream MapleRuntime GC SIGSEGV (default: 0)')
    parser.add_argument('--plugin-fixtures-manifest', type=Path,
                        help='reuse and verify prebuilt bundled plugin fixtures from this manifest')
    parser.add_argument('--fixture-workers', type=int, default=None,
                        help='parallel worker count when preparing bundled plugin fixtures')
    args = parser.parse_args()
    if args.case_workers < 1:
        parser.error('--case-workers must be >= 1')
    if args.gc_retries < 0:
        parser.error('--gc-retries must be >= 0')
    if args.prepare_plugin_fixtures_only and (args.build_product_tests_only or args.prebuilt_product_tests or args.ci_shard or args.package is not None or args.case_prefix is not None or args.inventory_only or args.plugin_fixtures_manifest is not None):
        parser.error('--prepare-plugin-fixtures-only cannot be combined with execution or manifest reuse flags')
    if args.build_product_tests_only and (args.prebuilt_product_tests or args.ci_shard or args.package is not None or args.case_prefix is not None or args.inventory_only or args.plugin_fixtures_manifest is not None):
        parser.error('--build-product-tests-only cannot be combined with execution flags')
    if args.ci_shard and (args.package is not None or args.case_prefix is not None or args.inventory_only):
        parser.error('--ci-shard requires execution without package or prefix filters')
    args.output_dir.mkdir(parents=True, exist_ok=True)
    if args.prepare_plugin_fixtures_only:
        os.environ.setdefault('cjHeapSize', '1024MB')
        fixture_result = {'schema_version': 1, 'mode': 'prepare-plugin-fixtures', 'status': 'FAIL', 'fixtures': {}, 'reused_from_cache': False}
        try:
            specs = bundled_plugin_specs(ROOT)
            records = None
            if args.reuse_cached_manifest is not None and args.reuse_cached_manifest.is_file():
                try:
                    records = load_bundled_plugin_fixtures(ROOT, args.reuse_cached_manifest, specs)
                    fixture_result['reused_from_cache'] = True
                    print('reused verified cached plugin fixtures', flush=True)
                except (OSError, ValueError, KeyError) as cache_error:
                    print(f'cached plugin fixtures invalid ({cache_error}); rebuilding', file=sys.stderr, flush=True)
                    fixtures_dir = ROOT / 'target/plugin-contract-fixtures'
                    if fixtures_dir.exists():
                        shutil.rmtree(fixtures_dir)
            if records is None:
                records = prepare_bundled_plugins(
                    ROOT, args.output_dir, specs,
                    max_workers=args.fixture_workers, gc_retries=args.gc_retries
                )
            fixture_result['fixtures'] = {
                row['plugin']: {
                    'package_relpath': row['package_relpath'],
                    'environment': row['environment'],
                    'entrypoint_sha256': row['entrypoint_sha256'],
                } for row in records
            }
            fixture_result['plugin_fixtures'] = records
            fixture_result['status'] = 'PASS'
        except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
            fixture_result['error'] = str(error)
            print(f'plugin fixture preparation failed: {error}', file=sys.stderr, flush=True)
            for log_file in sorted(args.output_dir.glob('*-plugin-fixture.log')):
                tail = '\n'.join(log_file.read_text(errors='replace').splitlines()[-25:])
                if 'failed' in tail.lower() or 'error:' in tail.lower():
                    print(f'=== {log_file.name} ===\n{tail}', file=sys.stderr, flush=True)
        (args.output_dir / 'plugin-fixtures-manifest.json').write_text(json.dumps(fixture_result, indent=2) + '\n')
        return 0 if fixture_result['status'] == 'PASS' else 1
    if args.build_product_tests_only:
        os.environ.setdefault('cjHeapSize', '1024MB')
        build_result = {'schema_version': 1, 'mode': 'build-product-tests', 'status': 'FAIL'}
        try:
            found = inventory(ROOT)
            expected = json.loads((ROOT / 'scripts/product_unit_inventory.json').read_text())
            requested_scope(found, expected, 'agent_product', None, False)
            build_result['dependency_preparation'] = prepare_workspace_dependencies(
                ROOT, args.output_dir, selected_packages=['agent_product']
            )
            dry_log = args.output_dir / 'agent_product.dry-run.log'
            dry_command = [str(ROOT / 'scripts/pinned_cangjie'), 'cjpm', 'test', '-m', 'agent_product',
                           '--incremental', '--dry-run', '--no-color', '--no-progress']
            dry_exit = run_logged(dry_command, dry_log, ROOT)
            if dry_exit != 0:
                raise ValueError('agent_product dry-run verification failed')
            enumerated = dry_run_cases(dry_log.read_text(errors='replace'))
            target = resolve_compilation_target(ROOT)
            binary = target / 'release/unittest_bin/agent_product'
            if not binary.is_file():
                raise ValueError('compiled agent_product unittest binary is missing')
            build_result.update(
                status='PASS',
                enumerated_case_count=len(enumerated),
                binary_sha256=hashlib.sha256(binary.read_bytes()).hexdigest(),
            )
        except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
            build_result['error'] = str(error)
            print(f'product test build failed: {error}', file=sys.stderr, flush=True)
        (args.output_dir / 'product-tests-manifest.json').write_text(json.dumps(build_result, indent=2) + '\n')
        return 0 if build_result['status'] == 'PASS' else 1
    result = {'schema_version': 1, 'mode': 'inventory' if args.inventory_only else 'execute', 'status': 'FAIL', 'packages': [],
              'scope': {'requested': {'package': args.package, 'case_prefix': args.case_prefix}}}
    try:
        found = inventory(ROOT)
        result['inventory'] = found
        expected = json.loads((ROOT / 'scripts/product_unit_inventory.json').read_text())
        result['scope'] = requested_scope(found, expected, args.package, args.case_prefix, args.inventory_only)
        if args.ci_shard:
            members = shard_members(found, args.ci_shard)
            result['scope'].update(kind='shard', shard=args.ci_shard, selected_packages=members)
        if args.prebuilt_product_tests and result['scope']['selected_packages'] != ['agent_product']:
            raise ValueError('--prebuilt-product-tests requires agent_product-only execution')
        result['sources'] = {p: hashlib.sha256((ROOT / p).read_bytes()).hexdigest() for files in found.values() for p in files}
        if not args.inventory_only:
            if args.prebuilt_product_tests:
                result['dependency_preparation'] = []
            else:
                result['dependency_preparation'] = prepare_workspace_dependencies(
                    ROOT, args.output_dir, selected_packages=result['scope']['selected_packages']
                )
            read_view_exit = run_logged([
                sys.executable, str(ROOT / 'libs/process4cj/native/test_read_view_native.py'),
                '--source', str(ROOT / 'libs/process4cj/native/process4cj_native.c'),
                '--output', str(args.output_dir / 'read-view-native.json')
            ], args.output_dir / 'read-view-native.log', ROOT)
            if read_view_exit != 0:
                raise ValueError('real native read-view handle regression failed')
            fixture = ROOT / 'support_tests/native_plugin_fixture'
            fixture_exit = run_logged([sys.executable, str(fixture / 'check.py')],
                                      args.output_dir / 'native-plugin-fixture.log', ROOT)
            if fixture_exit != 0:
                raise ValueError('native plugin fixture failed to build or validate')
            os.environ.setdefault('cjHeapSize', '1024MB')
            os.environ['AXYNDRA_NATIVE_PLUGIN_FIXTURE'] = str(fixture / 'target/native-plugin')
            os.environ['AXYNDRA_NATIVE_TOOL_PLUGIN_FIXTURE'] = str(fixture / 'target/tool/native-plugin-tool')
            os.environ['AXYNDRA_NATIVE_SERVICE_PLUGIN_FIXTURE'] = str(fixture / 'target/service/native-plugin-service')
            if not (fixture / 'http_origin.py').is_file():
                raise ValueError('native HTTP origin fixture is missing')
            result.update(configure_http_fixture_environment(ROOT))
            result.update(configure_service_fixture_environment(ROOT))
            result.update(configure_business_fixture_environment(ROOT))
            result.update(configure_model_provider_fixture_environment(ROOT))
            result.update(configure_language_fixture_environment(ROOT))
            result.update(configure_installed_model_fixture_environment(ROOT))
            result.update(configure_ordinary_request_fixture_environment(ROOT))
            specs = required_bundled_plugins(ROOT, result['scope']['selected_packages'])
            if args.plugin_fixtures_manifest is not None:
                result['plugin_fixtures'] = load_bundled_plugin_fixtures(ROOT, args.plugin_fixtures_manifest, specs)
            else:
                result['plugin_fixtures'] = prepare_bundled_plugins(ROOT, args.output_dir, specs, max_workers=args.fixture_workers)
            (args.output_dir / 'summary.json').write_text(json.dumps(result, indent=2) + '\n')
            prepared_members = {row['member'] for row in result['dependency_preparation']}
            compilation_target = resolve_compilation_target(ROOT)
            for member in result['scope']['selected_packages']:
                if member not in prepared_members and not (args.prebuilt_product_tests and member == 'agent_product'):
                    result.setdefault('previous_unit_artifacts', {})[member] = preserve_member_unit_artifacts(
                        ROOT, compilation_target, args.output_dir, member)
                log = args.output_dir / (member.replace('/', '__') + '.log')
                print(f'unit tests: {member}', flush=True)
                if member == 'agent_product':
                    # Process-backed host lifecycle cases must not share a test process:
                    # a crashed or force-killed child can retain runner-owned resources
                    # until that process exits, contaminating the following case.
                    record = run_isolated_agent_product(
                        ROOT, args.output_dir, log, args.case_prefix, args.ci_shard,
                        prebuilt=args.prebuilt_product_tests,
                        case_workers=args.case_workers,
                        gc_retries=args.gc_retries,
                    )
                    if 'scope' in record:
                        result['scope']['enumerated_cases'][member] = record['scope']['enumerated']
                        result['scope']['selected_cases'][member] = record['scope']['selected']
                elif member == 'agent_host_runtime':
                    record = run_isolated_agent_host_runtime(ROOT, args.output_dir, log)
                    if 'scope' in record:
                        result['scope']['enumerated_cases'][member] = record['scope']['enumerated']
                        result['scope']['selected_cases'][member] = record['scope']['selected']
                elif member == 'agent_rpc':
                    from rpc_unit_isolation import run_isolated_agent_rpc
                    record = run_isolated_agent_rpc(ROOT, args.output_dir, log)
                    if 'scope' in record:
                        result['scope']['enumerated_cases'][member] = record['scope']['enumerated']
                        result['scope']['selected_cases'][member] = record['scope']['selected']
                else:
                    command = [str(ROOT / 'scripts/pinned_cangjie'), 'cjpm', 'test', '--incremental', '-m', member, '--no-color']
                    record = {'member': member, 'command': command, 'log': log.name}
                    record['exit_code'] = run_logged(command, log, ROOT)
                    try:
                        record.update(summary(log.read_text(errors='replace')))
                        record['status'] = 'PASS' if record['exit_code'] == 0 and record['failed'] == 0 and record['errors'] == 0 and record['skipped'] == 0 else 'FAIL'
                    except ValueError as error:
                        record.update(status='FAIL', error=str(error))
                result['packages'].append(record)
                (args.output_dir / 'summary.json').write_text(json.dumps(result, indent=2) + '\n')
                print(f"{member}: {record['status']}", flush=True)
        result['status'] = 'PASS' if all(p['status'] == 'PASS' for p in result['packages']) else 'FAIL'
    except (OSError, ValueError, KeyError) as error:
        result['error'] = str(error)
    (args.output_dir / 'summary.json').write_text(json.dumps(result, indent=2) + '\n')
    return 0 if result['status'] == 'PASS' else 1

if __name__ == '__main__':
    raise SystemExit(main())
