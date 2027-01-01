"""Restart through the original CLI Thread, using ACP and a local Responses server."""

from contextlib import closing, contextmanager
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import time

from support_tests.acp_blackbox.check import send, wait_for, write_frame
from support_tests.minimal_host_contract.check import stored_value
from support_tests.provider_operator import install_provider, write_provider_grants

TOOL = 'plugin.axyndra:workflow.hub_process'
FIXTURE = Path(__file__).resolve().parents[1] / 'tui_path_coverage/fixture_server.py'


@contextmanager
def local_restart_provider(scope, name):
    request = dict(op='restart', name=name, network=dict(mode='denied'))
    with local_process_provider(scope, request, 'Restart request handled.') as log:
        yield request
        assert len(log.read_text().splitlines()) >= 2


@contextmanager
def local_process_provider(scope, request, reply):
    work = scope.evidence
    home = scope.home
    wire = hashlib.sha256(TOOL.encode()).hexdigest()
    behavior = work / 'behavior.json'
    behavior.write_text(json.dumps(dict(responses=[
        dict(kind='tool', force_tool=True, tool_name=wire, tool_arguments=request),
        dict(kind='text', response_text=reply)])))
    port = work / 'port'
    log = work / 'requests.jsonl'
    with (work / 'provider.log').open('w') as output, subprocess.Popen([
        sys.executable, str(FIXTURE), '--mode', 'provider', '--behavior-file', str(behavior),
        '--port-file', str(port), '--request-log', str(log)], stdout=output, stderr=output) as server:
        try:
            deadline = time.monotonic() + 15
            while not port.exists() and server.poll() is None and time.monotonic() < deadline:
                time.sleep(.02)
            base = 'http://127.0.0.1:' + str(int(port.read_text()))
            (home / 'credentials').mkdir(exist_ok=True)
            with os.fdopen(os.open(home / 'credentials/coverage.key', os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'w') as key:
                key.write('local-coverage-key')
            providers = home / 'providers.yml'
            models = home / 'models.yml'
            providers.write_text('providers:\n  - id: coverage\n    provider: fixture\n    protocol: responses\n'
                                 f'    dialect: openai_responses\n    base_url: {base}\n    api_key_env: AXYNDRA_N1_UNUSED\n    timeout_millis: 8000\n')
            models.write_text('models:\n  - id: coverage\n    provider: coverage\n    api: openai_responses\n'
                              '    dialect: openai_responses\n    context_window: 128000\n    max_output_tokens: 2048\n'
                              '    thinking:\n      mode: effort\n      levels: [medium]\n')
            (home / 'config.yml').write_text('schema_version: 1\ndefault_model: coverage/coverage\napproval:\n  mode: manual\n')
            record = install_provider(scope.candidate, home, scope.workspace)
            selection = work / 'selection.json'
            selection.write_text(json.dumps(dict(namespace=record['namespace'], package_digest=record['content_digest'],
                package_version=record['version'], providers=dict(coverage=dict(credential_source=dict(file='coverage.key'),
                private_addresses=['127.0.0.1'])))))
            convert = Path(record['locator']) / 'tools/migrate_configuration.py'
            converted = subprocess.run([sys.executable, str(convert), '--providers', str(providers), '--models', str(models),
                '--selection', str(selection)], capture_output=True, text=True, timeout=10, check=True)
            entry = json.loads(converted.stdout)['plugin_entry']
            [route] = entry['requests']
            assert route['url'] == base + '/v1/responses' and route['private_addresses'] == ['127.0.0.1']
            write_provider_grants(home, record, entry['configuration']['model_providers'], entry['requests'], entry['credentials'])
            yield log
            with log.open() as requests:
                assert wire in [tool['name'] for tool in json.loads(next(requests))['request']['tools']]
        finally:
            if server.poll() is None:
                server.terminate()
                try:
                    server.wait(timeout=6)
                except subprocess.TimeoutExpired:
                    server.kill()
                    server.wait(timeout=5)


def approved_restart(scope, daemon, request):
    session = daemon['owner']
    cwd = str(scope.workspace)
    with (scope.evidence / 'acp.stderr').open('w') as err, subprocess.Popen(
            [str(scope.candidate), 'acp', '--cwd', cwd], cwd=cwd, env=scope.environment,
            text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=err, bufsize=1) as proc:
        def result(number, timeout=20):
            frame, _ = wait_for(proc, lambda f: f.get('id') == number and 'method' not in f, timeout)
            assert 'result' in frame, frame
            return frame['result']

        try:
            send(proc, 1, 'initialize', dict(protocolVersion=1, clientCapabilities={}))
            assert result(1)['protocolVersion'] == 1
            send(proc, 2, 'session/resume', dict(cwd=cwd, mcpServers=[], sessionId=session))
            assert result(2) is not None
            send(proc, 3, 'session/prompt', dict(sessionId=session, prompt=[dict(type='text', text='Restart the process with networking denied.')]))
            while True:
                review, _ = wait_for(proc, lambda f: f.get('method') == 'session/request_permission' or
                                     (f.get('id') == 3 and 'method' not in f), 30)
                assert review.get('method') == 'session/request_permission', review
                params = review['params']
                tool = params['toolCall']
                if tool['title'] == 'host.context.read':
                    [ctx_once] = [option for option in params['options'] if option['kind'] == 'allow_once']
                    write_frame(proc, dict(jsonrpc='2.0', id=review['id'], result=dict(outcome=dict(outcome='selected', optionId=ctx_once['optionId']))))
                    continue
                break
            assert params['sessionId'] == session and tool['title'] == TOOL and tool['rawInput']['input'] == request
            assert tool['rawInput']['host_plan']['binding']['namespace'] == 'axyndra:workflow'
            [once] = [option for option in params['options'] if option['kind'] == 'allow_once']
            write_frame(proc, dict(jsonrpc='2.0', id=review['id'], result=dict(outcome=dict(outcome='selected', optionId=once['optionId']))))
            # Measure the operation itself separately from both model turns.
            update, _ = wait_for(proc, lambda f: f.get('id') == 3 and 'method' not in f or (
                f.get('method') == 'session/update' and f['params']['sessionId'] == session and
                f['params']['update'].get('toolCallId') == tool['toolCallId'] and
                f['params']['update'].get('rawOutput', {}).get('channel') == 'stdout'), 30)
            assert update.get('method') == 'session/update', update
            observed = json.loads(update['params']['update']['rawOutput']['delta'])
            assert observed['op'] == 'restart' and observed['daemon']['name'] == request['name']
            assert result(3)['stopReason'] == 'end_turn'
            send(proc, 4, 'session/close', dict(sessionId=session))
            assert result(4) == {}
            proc.stdin.close()
            assert proc.wait(timeout=8) == 0
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
    # A model's end_turn cannot establish a successful external effect.
    with closing(sqlite3.connect((scope.state / 'state.db').as_uri() + '?mode=ro', uri=True)) as db:
        rows = db.execute('''SELECT pr.outcome, cr.outcome, pr.detail FROM operation_effect_records p
            JOIN runs run ON run.id=p.run_id JOIN operation_receipts pr ON pr.operation_id=p.operation_id AND pr.id=p.reserved_receipt_id
            LEFT JOIN derived_operation_admissions a ON a.parent_operation_id=p.operation_id
            LEFT JOIN operation_effect_records c ON c.operation_id=a.operation_id AND c.run_id=p.run_id
            LEFT JOIN operation_receipts cr ON cr.operation_id=c.operation_id AND cr.id=c.reserved_receipt_id
            WHERE p.tool_id=? AND run.thread_id=?''', (TOOL, session)).fetchall()
    [restart] = [row for row in rows if stored_value(row[2]).get('op') == 'restart']
    assert restart[:2] == ('completed', 'completed'), restart[:2]
    value = stored_value(restart[2])
    assert value == observed and value['daemon']['owner'] == session
    return value
