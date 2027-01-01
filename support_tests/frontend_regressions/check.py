#!/usr/bin/env python3
"""Public CLI, PTY and JSONL cancellation regression contracts (fixture only)."""
import json
import os
import queue
import sqlite3
from contextlib import closing
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'support_tests'))
from shell_operator import BASH_TOOL, SHELL_START, configure_shell
from minimal_host_contract.check import stored_value

BINARY = Path(os.environ.get('AXYNDRA_BINARY', ROOT / 'target/release/bin/agent_app'))

class Transport:
    def __init__(self, root, mode, home):
        self.frames = []
        self.queue = queue.Queue()
        env = environment(root)
        env['AXYNDRA_HOME'] = str(home)
        self.process = subprocess.Popen([str(BINARY), '--fixture', '--approval-mode', 'manual',
            '--mode', mode, '--cwd', str(root)], cwd=root, env=env,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        def read():
            for line in self.process.stdout:
                self.queue.put(json.loads(line))
        self.reader = threading.Thread(target=read, daemon=True)
        self.reader.start()
    def send(self, *frames):
        self.process.stdin.write(''.join(json.dumps(frame) + '\n' for frame in frames))
        self.process.stdin.flush()
    def wait(self, predicate, timeout=10):
        deadline = time.monotonic() + timeout
        while True:
            frame = self.queue.get(timeout=max(0, deadline-time.monotonic()))
            self.frames.append(frame)
            if predicate(frame): return frame
    def close(self, *, recovery=False):
        self.process.stdin.close()
        try:
            status = self.process.wait(timeout=10)
            error = self.process.stderr.read()
            if recovery:
                assert status == 1 and '(command.cleanup_not_acknowledged)' in error, (status, error)
            else:
                assert status == 0, error
        finally:
            if self.process.poll() is None:
                self.process.kill()
                self.process.wait()
        self.reader.join(timeout=5)
        assert not self.reader.is_alive()
        while not self.queue.empty(): self.frames.append(self.queue.get_nowait())

def environment(root):
    env = {key: value for key, value in os.environ.items() if key in
        ('PATH', 'LD_LIBRARY_PATH', 'CANGJIE_HOME', 'CANGJIE_SDK_ROOT', 'CJ_SDK_LIBPATH')}
    env['AXYNDRA_HOME'] = str(root / 'settings')
    return env

def request(id, method, params):
    return dict(jsonrpc='2.0', id=id, method=method, params=params)

def acp(root):
    root, home = configure_shell(BINARY, root)
    transport = Transport(root, 'acp', home)
    try:
        transport.send(request(1, 'initialize', {'protocolVersion': 1}))
        assert 'result' in transport.wait(lambda f: f.get('id') == 1)
        transport.send(request(2, 'session/new', {'cwd': str(root), 'mcpServers': []}))
        sid = transport.wait(lambda f: f.get('id') == 2)['result']['sessionId']
        def prompt(id, text):
            return request(id, 'session/prompt', {'sessionId': sid, 'prompt': [{'type': 'text', 'text': text}]})
        transport.send(prompt(20, '/' + SHELL_START))
        assert transport.wait(lambda f: f.get('id') == 20)['result']['stopReason'] == 'end_turn'
        transport.send(prompt(3, 'fixture approval ask'))
        while True:
            permission = transport.wait(lambda f: f.get('method') == 'session/request_permission')
            assert permission['params']['sessionId'] == sid
            if permission['params']['toolCall']['title'] == 'host.context.read':
                transport.send(dict(jsonrpc='2.0', id=permission['id'], result={'outcome': {
                    'outcome': 'selected', 'optionId': 'allow_once'}}))
                continue
            break
        assert permission['params']['toolCall']['title'] == BASH_TOOL
        transport.send(request(4, 'session/cancel', {'sessionId': sid}))
        assert transport.wait(lambda f: f.get('id') == 4)['result'] == {}
        cancelled = [f for f in transport.frames if f.get('id') == 3 and 'method' not in f]
        assert len(cancelled) == 1 and cancelled[0]['result']['stopReason'] == 'cancelled', cancelled
        # Old approval responses cannot approve or settle the next prompt.
        transport.send(dict(jsonrpc='2.0', id=permission['id'], result={'outcome': {
            'outcome': 'selected', 'optionId': 'allow_once'}}), prompt(5, 'hello after cancel'))
        while True:
            reply = transport.wait(lambda f: (f.get('id') == 5 and 'method' not in f) or f.get('method') == 'session/request_permission')
            if reply.get('method') == 'session/request_permission':
                assert reply['params']['toolCall']['title'] == 'host.context.read', reply
                transport.send(dict(jsonrpc='2.0', id=reply['id'], result={'outcome': {
                    'outcome': 'selected', 'optionId': 'allow_once'}}))
                continue
            assert reply['result']['stopReason'] == 'end_turn', reply
            break
        transport.send(request(6, 'session/cancel', {'sessionId': sid}))
        assert transport.wait(lambda f: f.get('id') == 6 and 'method' not in f)['result'] == {}
        transport.send(request(7, 'session/close', {'sessionId': sid}))
        assert transport.wait(lambda f: f.get('id') == 7 and 'method' not in f)['result'] == {}
        transport.send(request(8, 'session/set_mode', {'sessionId': sid, 'modeId': 'agent'}))
        assert transport.wait(lambda f: f.get('id') == 8 and 'method' not in f)['error']['data']['code'] == 'acp.session_not_found'
    finally:
        transport.close()
    assert len([f for f in transport.frames if f.get('id') == 3 and 'method' not in f]) == 1
    assert len([f for f in transport.frames if f.get('id') == 5 and 'method' not in f]) == 1
    print('PASS I2 ACP approval cancellation, late response, next prompt, exactly once')

def start_shell(transport):
    transport.wait(lambda f: f.get('type') == 'ready')
    transport.send(dict(id='service', type='prompt', message='/' + SHELL_START))
    service = transport.wait(lambda f: f.get('id') == 'service' and f.get('type') == 'command_output')
    assert 'Service started in this live session' in service['output'], service
    transport.wait(lambda f: f.get('id') == 'service' and f.get('type') == 'prompt_result')


def shell_receipts(home):
    path = home / 'sessions/fixture/state.db'
    with closing(sqlite3.connect(path.as_uri() + '?mode=ro', uri=True)) as db:
        return db.execute("""
            SELECT e.tool_id, o.id, o.state, r.outcome, a.parent_operation_id, r.detail
            FROM operation_effect_records e JOIN operations o ON e.operation_id=o.id
            LEFT JOIN derived_operation_admissions a ON a.operation_id=o.id
            LEFT JOIN operation_receipts r ON r.operation_id=o.id AND r.id=e.reserved_receipt_id
            WHERE e.tool_id IN (?, 'host.process.channel.write') ORDER BY o.rowid
        """, (BASH_TOOL,)).fetchall()


def rpc_running(case):
    case.mkdir()
    root, home = configure_shell(BINARY, case)
    marker = root / 'started'
    transport = Transport(root, 'rpc', home)
    try:
        start_shell(transport)
        # A filesystem handshake proves the long process started in the real transport.
        transport.send(dict(id='bash', type='bash', command='printf started >> started; sleep 30; printf too-late'))
        permission = transport.wait(lambda f: f.get('type') == 'approval_request')
        assert permission['tool'] == BASH_TOOL and not marker.exists(), permission
        transport.send(dict(id='allow', type='approve', operationId=permission['operationId']))
        decision = transport.wait(lambda f: f.get('id') == 'allow')
        assert decision['success'], decision
        deadline = time.monotonic() + 10
        while not marker.exists() or not any(row[3:5] == ('completed', permission['operationId'])
                                             for row in shell_receipts(home)):
            if time.monotonic() > deadline:
                raise AssertionError('bash did not start: ' + str(list(transport.queue.queue)))
            time.sleep(.02)
        begin = time.monotonic()
        transport.send(dict(id='state', type='get_state'), dict(id='abort', type='abort_bash'))
        abort = transport.wait(lambda f: f.get('id') == 'abort', timeout=5)
        assert abort['success'] and time.monotonic()-begin < 5, abort
        if not any(f.get('id') == 'bash' for f in transport.frames):
            transport.wait(lambda f: f.get('id') == 'bash', timeout=5)
        response = [f for f in transport.frames if f.get('id') == 'bash']
        assert len(response) == 1 and 'too-late' not in json.dumps(response), response
        assert any(f.get('id') == 'state' for f in transport.frames)
        assert response[0]['success'] is False and response[0]['code'] == 'command.cleanup_not_acknowledged', response
    finally:
        transport.close(recovery=marker.exists())
    assert sum(f.get('id') == 'bash' for f in transport.frames) == 1
    assert marker.read_text() == 'started'
    parent, child = shell_receipts(home)
    assert parent[:5] == (BASH_TOOL, permission['operationId'], 'recovery_required', 'unknown', None)
    detail = stored_value(parent[5])
    assert detail['code'] == 'extension.cancelled' and detail['failure_class'] == 'cancelled'
    assert child[0] == 'host.process.channel.write' and child[2:5] == ('committed', 'completed', parent[1])


def rpc_before_write(case):
    case.mkdir()
    for name in ('pending', 'early', 'closing'):
        directory = case / name
        directory.mkdir()
        root, home = configure_shell(BINARY, directory)
        transport = Transport(root, 'rpc', home)
        command = dict(id=name, type='bash', command='printf forbidden >> started; printf too-late')
        try:
            start_shell(transport)
            if name == 'early':
                # Both lines in one write exercise cancellation during admission.
                transport.send(command, dict(id='abort', type='abort_bash'))
            else:
                transport.send(command)
                approval = transport.wait(lambda f: f.get('type') == 'approval_request' or f.get('id') == name)
                assert approval.get('tool') == BASH_TOOL, approval
                if name == 'pending':
                    transport.send(dict(id='abort', type='abort_bash'))
            if name != 'closing':
                assert transport.wait(lambda f: f.get('id') == 'abort', timeout=5)['success']
                if not any(f.get('id') == name for f in transport.frames):
                    transport.wait(lambda f: f.get('id') == name, timeout=5)
        finally:
            transport.close()
        frames = [f for f in transport.frames if f.get('id') == name]
        assert len(frames) == 1 and not frames[0]['success'] and 'too-late' not in json.dumps(frames), frames
        assert not (root / 'started').exists()
        rows = shell_receipts(home)
        if name == 'early':
            assert 'cancel' in (frames[0].get('code', '') + frames[0].get('error', '')).lower(), frames
            assert len(rows) <= 1 and all(row[0] == BASH_TOOL and row[3] in ('cancelled', 'rejected') for row in rows)
        else:
            [parent] = rows
            assert parent[:5] == (BASH_TOOL, approval['operationId'], 'committed', 'cancelled', None)
            assert stored_value(parent[5])['code'] == 'command.cancelled'


def rpc(root):
    rpc_before_write(root / 'before')
    rpc_running(root / 'after')
    print('PASS I5 live stdin dispatch, running/early abort, EOF join, exactly once')

def cli(root):
    for token in ('--help', '--version', '--mode=json', '--cwd=/no-such-prompt-path',
                  '--approval-mode=trusted', '--model=not-a-model'):
        result = subprocess.run([str(BINARY), '--fixture', '--approval-mode', 'trusted', '--print', '--', token],
            cwd=root, env=environment(root), text=True, capture_output=True, timeout=30)
        assert result.returncode == 0 and 'fixture response for ' + token in result.stdout, result
    for option, value in (('--model-attempt-recovery', 'disabled'),
                          ('--model-stream-idle-timeout-ms', '1000'),
                          ('--model-stream-fault-profile', 'incomplete-text-attempt-1-v1')):
        result = subprocess.run([str(BINARY), '--fixture', option, value, 'completions', 'bash'],
            cwd=root, env=environment(root), text=True, capture_output=True, timeout=10)
        assert result.returncode == 0 and 'fixture response for' not in result.stdout, result
    missing = subprocess.run([str(BINARY), '--fixture', '--model', '--', 'setup'],
        cwd=root, env=environment(root), input='', text=True, capture_output=True, timeout=10)
    assert missing.returncode == 2 and 'missing value' in missing.stdout.lower(), missing
    settings = root / 'settings'
    settings.mkdir(exist_ok=True)
    tail = '# preserve comment\ntheme: light\nasync:\n  enabled: false\napproval:\n  mode: never\ncompaction:\n  enabled: false\nmodel_roles:\n  approval: old/reviewer\nfuture_setting: keep-me\n'
    config = settings / 'config.yml'
    config.write_text('schema_version: 1\ndefault_model: old/model\n' + tail)
    result = subprocess.run([str(BINARY), 'setup'], cwd=root, env=environment(root),
        input='1\n1\nregression-profile\n1\nREGRESSION_UNSET_KEY\n3\n',
        capture_output=True, text=True, timeout=10)
    assert result.returncode == 0 and tail in config.read_text(), (result, config.read_text())
    assert 'regression-profile/gpt-5' in config.read_text()
    before_failure = config.read_text()
    catalog = settings / 'models.yml'
    catalog.unlink()
    catalog.mkdir()
    failed = subprocess.run([str(BINARY), 'setup'], cwd=root, env=environment(root),
        input='1\n1\nfailed-profile\n1\nREGRESSION_UNSET_KEY\n3\n',
        capture_output=True, text=True, timeout=10)
    assert failed.returncode != 0 and config.read_text() == before_failure, failed
    print('PASS I3 literal flag boundary and separated value flags; I4 setup preserves config on success and failure')

def tui_once(root, letter):
    import fcntl
    import pty
    import select
    import struct
    import termios
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 30, 100, 0, 0))
    env = environment(root)
    env.update(TERM='xterm-256color', AXYNDRA_ASCII='1')
    process = subprocess.Popen([str(BINARY), '--fixture', '--approval-mode', 'trusted', '--cwd', str(root)],
        cwd=root, env=env, stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
    os.close(slave)
    output = bytearray()
    def wait(needle):
        deadline = time.monotonic() + 10
        while needle not in output:
            ready, _, _ = select.select([master], [], [], max(0, deadline-time.monotonic()))
            assert ready, output[-4000:]
            output.extend(os.read(master, 65536))
    try:
        wait(b'fixture')
        wait(b'ready')
        output.clear()
        prompt = letter + 'ello'
        os.write(master, (prompt + '\r').encode())
        wait(('fixture response for ' + prompt).encode())
        os.write(master, b'\x04')
        assert process.wait(timeout=5) == 0
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()
        os.close(master)
def tui(root):
    for letter in 'hjklyHJKLY':
        workspace = root / letter
        workspace.mkdir()
        tui_once(workspace, letter)
    print('PASS I1 real PTY preserves all formerly reserved lowercase/uppercase initials')


def main():
    scope = sys.argv[1] if len(sys.argv) > 1 else 'all'
    with tempfile.TemporaryDirectory(prefix='fe-') as directory:
        root = Path(directory)
        for name, check in [('cli', cli), ('acp', acp), ('rpc', rpc), ('tui', tui)]:
            if scope in ('all', name):
                workspace = root / name
                workspace.mkdir()
                check(workspace)

if __name__ == '__main__': main()
