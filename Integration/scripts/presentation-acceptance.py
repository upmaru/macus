#!/usr/bin/env python3
"""Signed CLI presentation acceptance. Fixture sockets and a fixture HTTPS server only; never starts a VM."""
import argparse
import hashlib
import errno
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import unicodedata
import select
import signal
import socket
import ssl
import struct
import subprocess
import tempfile
import termios
import threading
import time


class TerminalScreen:
    """Interpret the controls used by Macus so assertions check displayed rows."""
    def __init__(self, columns=120):
        self.columns = columns
        self.lines = [[]]
        self.row = self.column = 0
        self.cursor_visible = True

    def current(self):
        while len(self.lines) <= self.row:
            self.lines.append([])
        return self.lines[self.row]

    def feed(self, text):
        index = 0
        while index < len(text):
            if text.startswith('\x1b[', index):
                control = re.match(r'\x1b\[([0-9;?]*)([@-~])', text[index:])
                assert control, repr(text[index:index + 30])
                arguments, command = control.groups()
                count = int(arguments or '1') if arguments.isdigit() else 1
                if command == 'K':
                    line = self.current()
                    if arguments == '2':
                        line.clear()
                    else:
                        del line[self.column:]
                elif command == 'G':
                    self.column = max(0, count - 1)
                elif command == 'A':
                    self.row = max(0, self.row - count)
                elif command == 'B':
                    self.row += count
                elif arguments == '?25' and command in ('h', 'l'):
                    self.cursor_visible = command == 'h'
                else:
                    assert command == 'm', (arguments, command)
                index += len(control.group(0))
                continue
            character = text[index]
            index += 1
            if character == '\r':
                self.column = 0
            elif character == '\n':
                self.row += 1
            elif unicodedata.combining(character) or unicodedata.category(character) in ('Mn', 'Me'):
                line = self.current()
                if self.column and self.column <= len(line):
                    line[self.column - 1] += character
            else:
                cells = 2 if unicodedata.east_asian_width(character) in ('W', 'F') else 1
                if self.column + cells > self.columns:
                    self.row += 1
                    self.column = 0
                line = self.current()
                while len(line) < self.column + cells:
                    line.append(' ')
                line[self.column] = character
                for offset in range(1, cells):
                    line[self.column + offset] = ''
                self.column += cells
        return self

    @property
    def rows(self):
        return [''.join(line).rstrip() for line in self.lines]


def check_finished_screen(text, columns=120):
    screen = TerminalScreen(columns).feed(text)
    assert screen.cursor_visible
    assert not any(row.startswith(('⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏')) for row in screen.rows), screen.rows
    return screen


def check_native_startup_screen(text, columns=120):
    screen = check_finished_screen(text, columns)
    for label in [
        'Host checked',
        'Skipped download (using existing appliance)',
        'Skipped verification (using existing appliance)',
        'Skipped preparation (using existing appliance)',
        'Skipped creation (using existing runtime)',
        'Service activated',
        'Skipped provisioning (Linux already ready)',
        'Incus is ready',
        'Client connected',
    ]:
        pattern = re.escape('✔︎ ' + label) + r' \[[0-9]+(?:\.[0-9]+)?s\]'
        matching = [row for row in screen.rows if re.fullmatch(pattern, row)]
        assert len(matching) == 1, (label, screen.rows)
    assert sum(row == 'Macus is ready' for row in screen.rows) == 1, screen.rows
    assert 'Startup: 9/9 stages resolved' in screen.rows, screen.rows
    assert not any('[complete]' in row or '[skipped]' in row for row in screen.rows), screen.rows
    return screen.rows


class RuntimeFixture:
    def __init__(self, root):
        self.root = root
        self.state = 'ready'
        self.mode = 'success'
        self.calls = []
        self.dispatched = threading.Event()
        self.stop = threading.Event()
        self.listener = socket.socket(socket.AF_UNIX)
        self.listener.bind(str(root / 'runtime.sock'))
        os.chmod(root / 'runtime.sock', 0o600)
        self.listener.listen(16)
        self.listener.settimeout(0.1)
        self.incus = socket.socket(socket.AF_UNIX)
        self.incus.bind(str(root / 'incus.sock'))
        os.chmod(root / 'incus.sock', 0o600)
        self.thread = threading.Thread(target=self.accept, args=(self.listener, None), daemon=True)
        self.thread.start()
        self.publish_gateway()

    def publish_gateway(self):
        """Stand in for the Macus server: TLS 1.3 on loopback, the public /runtime API behind the
        local CLI credential, and the owner-private endpoint metadata the CLI pins."""
        server = self.root / 'server'
        server.mkdir(mode=0o700)
        key, cert = server / 'fixture.key', server / 'fixture.crt'
        subprocess.run(['/usr/bin/openssl', 'req', '-x509', '-newkey', 'rsa:2048',
                        '-nodes', '-keyout', str(key), '-out', str(cert), '-days', '2', '-subj', '/CN=127.0.0.1',
                        '-addext', 'subjectAltName=IP:127.0.0.1'], check=True, capture_output=True)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = ssl.TLSVersion.TLSv1_3
        context.load_cert_chain(cert, key)
        self.tls = context
        self.gateway = socket.socket(socket.AF_INET)
        self.gateway.bind(('127.0.0.1', 0))
        self.gateway.listen(16)
        self.gateway.settimeout(0.1)
        self.url = f'https://127.0.0.1:{self.gateway.getsockname()[1]}'
        pem = cert.read_text()
        self.fingerprint = hashlib.sha256(ssl.PEM_cert_to_DER_cert(pem)).hexdigest()
        metadata = {'schema_version': 1, 'url': self.url, 'addresses': ['127.0.0.1'], 'listen': '127.0.0.1',
                    'certificate': pem, 'certificate_fingerprint': self.fingerprint, 'pid': str(os.getpid()),
                    'started_at': '2026-11-19T00:00:00Z', 'build': {'version': 'fixture', 'revision': '0' * 40}}
        for name, content in [('endpoint.json', json.dumps(metadata)),
                              ('local-cli.token', 'macus.0123456789abcdef.' + 'A' * 43 + '\n')]:
            descriptor = os.open(server / name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(descriptor, 'w') as handle:
                handle.write(content)
        self.gateway_thread = threading.Thread(target=self.accept, args=(self.gateway, context), daemon=True)
        self.gateway_thread.start()
        # The server's owner-only control socket, for the store records start and client setup
        # change: the local credential (kept), Docker enablement (never) and enrollment tokens.
        self.trust_tokens = {}
        self.control = socket.socket(socket.AF_UNIX)
        self.control.bind(str(server / 'control.sock'))
        os.chmod(server / 'control.sock', 0o600)
        self.control.listen(16)
        self.control.settimeout(0.1)
        threading.Thread(target=self.accept_control, daemon=True).start()

    def accept_control(self):
        while not self.stop.is_set():
            try:
                client, _ = self.control.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            threading.Thread(target=self.respond_control, args=(client,), daemon=True).start()

    def respond_control(self, client):
        with client:
            client.settimeout(3)
            data = b''
            while b'\r\n\r\n' not in data:
                chunk = client.recv(4096)
                if not chunk:
                    return
                data += chunk
            head, body = data.split(b'\r\n\r\n', 1)
            method, path, _ = head.split(b'\r\n', 1)[0].decode().split()
            length = next((int(line.split(b':', 1)[1]) for line in head.split(b'\r\n')
                           if line.lower().startswith(b'content-length:')), 0)
            while len(body) < length:
                body += client.recv(4096)
            self.calls.append([method, path])
            request = json.loads(body) if body else {}
            if (method, path) == ('POST', '/control/tokens/local'):
                self.send(client, 200, {'issued': False})
            elif (method, path) == ('GET', '/control/docker'):
                self.send(client, 200, {'engine': None})
            elif (method, path) == ('GET', '/control/trust-tokens'):
                self.send(client, 200, {'tokens': list(self.trust_tokens.values())})
            elif (method, path) == ('POST', '/control/trust-tokens'):
                token_id = os.urandom(8).hex()
                record = {'id': token_id, 'name': request.get('name', ''), 'scope': request.get('scope', 'incus'),
                          'state': 'issued', 'created_at': '2026-11-19T00:00:00Z',
                          'expires_at': request.get('expires_at', '2026-11-19T00:05:00Z'),
                          'revoked_at': None, 'redeemed_at': None, 'redeemed_by': None}
                self.trust_tokens[token_id] = record
                self.send(client, 201, {'token': 'fixture-enrollment-token', 'record': record})
            elif method == 'POST' and path.startswith('/control/trust-tokens/') and path.endswith('/revoke'):
                record = self.trust_tokens.get(path.split('/')[3])
                if record is None:
                    self.send(client, 404, {'error': {'code': 'not_found', 'message': 'no such token'}})
                else:
                    already = record['state'] == 'revoked'
                    record.update(state='revoked', revoked_at=record['revoked_at'] or '2026-11-19T00:01:00Z')
                    self.send(client, 200, {'record': record, 'already_revoked': already})
            else:
                self.send(client, 404, {'error': {'code': 'not_found', 'message': f'{method} {path}'}})

    def accept(self, listener, tls):
        while not self.stop.is_set():
            try:
                client, _ = listener.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            threading.Thread(target=self.respond, args=(client, tls), daemon=True).start()

    def respond(self, client, tls=None):
        if tls is not None:
            try:
                client.settimeout(3)
                client = tls.wrap_socket(client, server_side=True)
            except (ssl.SSLError, OSError):
                client.close()
                return
        with client:
            client.settimeout(3)
            data = b''
            while b'\r\n\r\n' not in data:
                chunk = client.recv(4096)
                if not chunk:
                    return
                data += chunk
            head, body = data.split(b'\r\n\r\n', 1)
            method, path, _ = head.split(b'\r\n', 1)[0].decode().split()
            length = next((int(line.split(b':', 1)[1]) for line in head.split(b'\r\n')
                           if line.lower().startswith(b'content-length:')), 0)
            while len(body) < length:
                body += client.recv(4096)
            self.calls.append([method, path])
            public = tls is not None
            if public:
                # The public API: /runtime/* only, behind the credential macus start keeps.
                token = (self.root / 'server' / 'local-cli.token').read_text().strip()
                headers = {line.split(b':', 1)[0].strip().lower(): line.split(b':', 1)[1].strip()
                           for line in head.split(b'\r\n')[1:] if b':' in line}
                assert path.startswith('/runtime/'), (method, path)
                if headers.get(b'authorization', b'').decode() != f'Bearer {token}':
                    self.send(client, 401, {'error': {'code': 'unauthorized', 'message': 'invalid token'}})
                    return
            status = 200
            if method == 'POST':
                assert path == ('/runtime/start' if public else '/v1/runtime/start'), (method, path)
                self.dispatched.set()
                mode = self.mode
                if mode in ('timeout', 'cancellation'):
                    self.stop.wait(10 if mode == 'timeout' else 3)
                else:
                    time.sleep(0.4)
                if mode == 'error':
                    status, obj = 500, {'error': {'code': 'io', 'message': 'Fixture boot failed; disks preserved'}}
                elif mode == 'timeout':
                    status, obj = 504, {'error': {'code': 'timeout', 'message': 'Fixture runtime wait exceeded deadline'}}
                else:
                    self.state = 'ready'
                    obj = self.status(public)
            elif path.endswith('/capabilities'):
                obj = {'platform': 'darwin', 'architecture': 'arm64', 'virtualization': 'apple-vz',
                       'supported': True, 'incus': {'available': True, 'version': 'fixture'},
                       'capabilities': {'system_containers': True, 'oci': True, 'vm': False,
                                        'nested_virtualization': True, 'virtiofs': True}}
            elif path.endswith('/health'):
                obj = {'protocol_version': 1, 'incus_version': 'fixture', 'kvm': False, 'api_extensions': ['instance_oci']}
            elif path.endswith('/progress'):
                obj = {'api_version': 1, 'state': self.state, 'ready': self.state == 'ready',
                       'phase': 'packages', 'expected_reboot': True, 'elapsed_seconds': 2}
            else:
                obj = self.status(public)
            self.send(client, status, obj)

    @staticmethod
    def send(client, status, obj):
        payload = json.dumps(obj).encode()
        reply = f'HTTP/1.1 {status} OK\r\nContent-Length: {len(payload)}\r\nConnection: close\r\n\r\n'.encode() + payload
        try:
            client.sendall(reply)
        except (BrokenPipeError, ConnectionResetError, ssl.SSLError):
            pass

    def status(self, public=False):
        if public:
            # As the server projects it: no private socket path.
            endpoint = {'url': self.url, 'certificate_fingerprint': self.fingerprint}
            return {'api_version': 1, 'state': self.state, 'uptime_seconds': 72, 'last_error': None,
                    'server_endpoint': endpoint, 'incus_endpoint': endpoint, 'server_ready': True,
                    'runtime_ready': self.state == 'ready'}
        return {'api_version': 1, 'state': self.state, 'incus_socket': str(self.root / 'incus.sock'),
                'uptime_seconds': 72, 'last_error': None}

    def close(self):
        self.stop.set()
        self.listener.close()
        self.gateway.close()
        self.control.close()
        self.incus.close()
        self.thread.join(2)
        self.gateway_thread.join(2)


def invoke(binary, arguments, env, interactive=False, interrupt=None, translate_newlines=True):
    if not interactive:
        result = subprocess.run([str(binary), *arguments], env=env, capture_output=True, text=True, timeout=15)
        return result.returncode, result.stdout, result.stderr
    master, slave = pty.openpty()
    if not translate_newlines:
        attributes = termios.tcgetattr(slave)
        attributes[1] &= ~termios.ONLCR
        termios.tcsetattr(slave, termios.TCSANOW, attributes)
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 120, 0, 0))
    process = subprocess.Popen([str(binary), *arguments], env=env, stdout=slave, stderr=slave)
    os.close(slave)
    capture = bytearray()
    deadline = time.monotonic() + 15
    sent = False
    try:
        while time.monotonic() < deadline:
            if interrupt and interrupt.is_set() and not sent:
                process.send_signal(signal.SIGINT)
                sent = True
            if select.select([master], [], [], 0.05)[0]:
                try:
                    chunk = os.read(master, 65536)
                except OSError as error:
                    if error.errno == errno.EIO:
                        break
                    raise
                if not chunk:
                    break
                capture.extend(chunk)
            elif process.poll() is not None:
                break
        code = process.wait(timeout=3)
        return code, capture.decode(), ''
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()
        os.close(master)


def verify_startup(binary, client, env, fixture, report, host_supported):
    if not host_supported:
        report['startup_fixture_mode'] = 'unsupported-host rejection'
        for interactive in [False, True]:
            code, out, err = invoke(binary, ['start', '--incus', str(client)], env, interactive)
            assert code == 1, (code, out, err)
            assert 'Apple virtualization is unavailable' in out + err, (out, err)
            assert 'Macus is ready' not in out + err, (out, err)
            if interactive:
                failure = out.index('Macus failed')
                assert '\x1b' not in out[failure:]
                check_finished_screen(out)
            else:
                assert not out and '\x1b' not in err, (out, err)
            report['transcripts'][('pty ' if interactive else 'redirected ') + 'start unsupported host'] = out + err
        code, out, err = invoke(binary, ['start', '--incus', str(client), '--json', '--progress', 'none'], env)
        assert code == 1 and not out and json.loads(err)['error']['code'] == 'unavailable', (code, out, err)
        assert all(method == 'GET' for method, _ in fixture.calls), fixture.calls
        assert not (fixture.root / 'bootstrap.lock').exists()
        report['transcripts']['redirected start unsupported host --json'] = err
        return
    report['startup_fixture_mode'] = 'supported-host runtime fixtures'
    for interactive in [False, True]:
        fixture.state, fixture.mode = 'ready', 'success'
        code, out, err = invoke(binary, ['start', '--incus', str(client)], env, interactive)
        assert code == 0, (out, err)
        if interactive:
            heading = out.index('Macus is ready')
            assert out.rindex('\x1b[?25h') < heading and '\x1b' not in out[heading:]
            report.setdefault('screens', {})['pty start'] = check_native_startup_screen(out)
        else:
            assert '\x1b' not in out + err and out.startswith('Macus is ready\n')
        report['transcripts'][('pty ' if interactive else 'redirected ') + 'start'] = out + err
    for color in [False, True]:
        fixture.state, fixture.mode = 'ready', 'success'
        profile_env = dict(env)
        if color:
            profile_env.pop('NO_COLOR', None)
        code, out, err = invoke(binary, ['start', '--incus', str(client)], profile_env, True, translate_newlines=False)
        assert code == 0, (out, err)
        key = 'pty start ONLCR disabled' + (' color' if color else '')
        report['transcripts'][key] = out
        report.setdefault('screens', {})[key] = check_native_startup_screen(out)
    code, out, err = invoke(binary, ['start', '--incus', str(client), '--json', '--progress', 'none'], env)
    assert code == 0 and json.loads(out)['ready'] and json.loads(out)['connected'] and not err
    report['transcripts']['redirected start --json --progress none'] = out
    for mode, expected in [('error', 1), ('timeout', 1), ('cancellation', 130)]:
        fixture.state, fixture.mode = 'stopped', mode
        fixture.dispatched.clear()
        command = ['start', '--incus', str(client), '--timeout', '5' if mode == 'timeout' else '10']
        code, out, err = invoke(binary, command, env, True,
                                fixture.dispatched if mode == 'cancellation' else None, translate_newlines=False)
        assert code == expected, (mode, code, out, err)
        assert fixture.dispatched.is_set(), (mode, 'runtime start was never dispatched', out, err)
        if mode == 'timeout':
            assert 'Macus failed (timeout)' in out, out
        report.setdefault('runtime_wait_cases', []).append({'mode': mode, 'dispatched': True, 'exit_status': code})
        failure = out.index('Macus failed')
        assert out.rindex('\x1b[?25h') < failure and '\x1b' not in out[failure:]
        assert 'runtime status' in out and 'runtime stop' in out
        screen = check_finished_screen(out)
        failed_rows = [row for row in screen.rows if row.startswith('⨯ ') and re.search(r' failed \[[0-9]+(?:\.[0-9]+)?s\]$', row)]
        assert failed_rows, screen.rows
        if mode != 'cancellation':
            assert any(row.startswith('⨯ Waiting for Incus failed') for row in failed_rows), screen.rows
        assert any(row.startswith('  Macus failed') for row in screen.rows), screen.rows
        assert sum('Macus failed' in row for row in screen.rows) == 1, screen.rows
        report.setdefault('screens', {})['pty start ' + mode] = screen.rows
        report['transcripts']['pty start ' + mode] = out


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', required=True, type=Path)
    parser.add_argument('--output', type=Path)
    args = parser.parse_args()
    binary = args.binary.resolve()
    subprocess.run(['codesign', '--verify', '--strict', str(binary)], check=True)
    report = {'kind': 'presentation-fixtures', 'hardware_acceptance': False, 'vm_booted': False, 'transcripts': {}}
    with tempfile.TemporaryDirectory(prefix='macus-present-', dir='/private/tmp') as temporary:
        root = Path(temporary)
        state = root / 'state'
        state.mkdir(mode=0o700)
        (state / 'runtime').mkdir()
        for name in ['root.raw', 'data.raw']:
            (state / 'runtime' / name).write_text('disk-sentinel')
        (state / 'config.json').write_text(json.dumps({'appliance_manifest_path': str(root / 'manifest.json')}))
        client = root / 'incus fixture'
        client_cert = root / 'client.crt'
        subprocess.run(['/usr/bin/openssl', 'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1',
                        '-nodes', '-keyout', str(root / 'client.key'), '-out', str(client_cert), '-days', '2',
                        '-subj', '/CN=incus-fixture'], check=True, capture_output=True)
        # The standard client's side of setup: its certificate, token enrollment, and a trusted /1.0
        # presenting the fixture gateway's certificate.
        server_info = ('import json, sys; print(json.dumps({"auth": "trusted", '
                       '"environment": {"certificate": open(sys.argv[1]).read()}}))')
        client.write_text('#!/bin/sh\ncase "$*" in\n'
                          '"remote list --format json") echo "{}";;\n'
                          '"remote get-default") echo local;;\n'
                          f'"remote get-client-certificate") cat "{client_cert}";;\n'
                          f'"query "*":/1.0") /usr/bin/python3 -c \'{server_info}\' "$MACUS_STATE_DIR/server/fixture.crt";;\n'
                          '*) exit 0;;\nesac\n')
        client.chmod(0o700)
        config_before = (state / 'config.json').read_bytes()
        env = dict(os.environ, TERM='xterm-256color', NO_COLOR='', MACUS_STATE_DIR=str(state), MACUS_BREW_FALLBACK='0')
        env.pop('TIM_STATE_DIR', None)
        fixture = RuntimeFixture(state)
        try:
            host_supported = None
            for interactive in [False, True]:
                for command in [['--help'], ['capabilities'], ['capabilities', '--json'], ['--json', 'capabilities'],
                                ['runtime', 'status'], ['doctor'], ['doctor', '--json']]:
                    code, out, err = invoke(binary, command, env, interactive)
                    assert code == 0, (command, code, out, err)
                    assert '\x1b' not in out + err, (command, out, err)
                    if '--json' in command:
                        obj = json.loads(out)
                        if 'capabilities' in command:
                            assert type(obj['supported']) is bool
                            host_supported = obj['supported']
                            assert set(obj) == {'platform', 'architecture', 'virtualization', 'supported', 'nested_virtualization', 'virtiofs'}
                    report['transcripts'][('pty ' if interactive else 'redirected ') + ' '.join(command)] = out + err
            assert all(method == 'GET' for method, _ in fixture.calls)
            assert not (state / 'bootstrap.lock').exists()
            for flag in [['--timeout', '1'], ['--remote', 'demo'], ['--force']]:
                assert invoke(binary, ['capabilities', *flag], env)[0] == 2
            verify_startup(binary, client, env, fixture, report, host_supported)
            assert (state / 'config.json').read_bytes() == config_before
            assert all((state / 'runtime' / name).read_text() == 'disk-sentinel' for name in ['root.raw', 'data.raw'])
            assert not (state / 'appliance-cache').exists()
            report['requests'] = fixture.calls
        finally:
            fixture.close()
        # Foreground notice after actual socket bind; an absent runtime is never booted.
        serve_state = root / 'serve'
        log = root / 'serve-output'
        with log.open('w') as output:
            process = subprocess.Popen([str(binary), 'serve', '--state-dir', str(serve_state)], env=env, stdout=output, stderr=output)
            try:
                for _ in range(100):
                    if 'Macus is listening' in log.read_text():
                        break
                    time.sleep(0.02)
                assert (serve_state / 'runtime.sock').exists()
                assert 'foreground daemon' in log.read_text()
                process.send_signal(signal.SIGTERM)
                assert process.wait(timeout=5) == 0
                assert not (serve_state / 'runtime').exists()
                report['transcripts']['redirected serve'] = log.read_text()
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait()
        serialized = json.dumps(report)
        # Swift canonicalizes /private/tmp to /tmp and JSON may escape path separators.
        for prefix in [temporary, str(Path('/tmp') / Path(temporary).name)]:
            for escaped in [False, True]:
                source = prefix.replace('/', r'\/') if escaped else prefix
                target = '/tmp/macus-presentation-fixture'
                if escaped:
                    target = target.replace('/', r'\/')
                serialized = serialized.replace(json.dumps(source)[1:-1], json.dumps(target)[1:-1])
        report = json.loads(serialized)
    if args.output:
        args.output.write_text(json.dumps(report, indent=2) + '\n')
    print(f"Presentation acceptance passed: {len(report['transcripts'])} signed CLI transcripts; {report['startup_fixture_mode']}; no VM booted")


if __name__ == '__main__':
    main()
