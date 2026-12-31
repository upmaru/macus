"""The guest helper's exOS side: relay, health, inventory and the seed.

exos-router does not exist yet. A plain Unix socket stands in for it, and socket pairs stand
in for vsock, so nothing here is evidence about a real router or a guest.
"""
import base64
import contextlib
import copy
import errno
import hashlib
import http.server
import io
import json
import os
from pathlib import Path
import shutil
import socket
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from unittest import mock

import test_bridge

bridge = test_bridge.bridge


class ExosCase(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.router_path = str(self.root / 'router.sock')
        self.patch('EXOS_ROUTER_SOCKET', self.router_path)
        self.patch('INCUS_SOCKET', str(self.root / 'incus.sock'))

    def patch(self, name, value):
        patch = mock.patch.object(bridge, name, value)
        patch.start()
        self.addCleanup(patch.stop)

    def router(self):
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(listener.close)
        listener.bind(self.router_path)
        listener.listen(8)
        listener.settimeout(5)
        return listener

    def accept(self, listener):
        stream, _ = listener.accept()
        self.addCleanup(stream.close)
        stream.settimeout(5)
        return stream

    def pair(self):
        host, vsock = socket.socketpair()
        self.addCleanup(host.close)
        self.addCleanup(vsock.close)
        host.settimeout(5)
        return host, vsock

    def handled(self, handler):
        """A host stream served by `handler` as `serve` runs it."""
        host, vsock = self.pair()

        def run():
            with vsock, contextlib.suppress(OSError, ValueError):
                handler(vsock)
        worker = threading.Thread(target=run, daemon=True)
        worker.start()
        return host, worker

    def request(self, handler, data):
        host, worker = self.handled(handler)
        host.sendall(data)
        # It may have answered and closed already.
        with contextlib.suppress(OSError):
            host.shutdown(socket.SHUT_WR)
        response = test_bridge.read_all(host)
        worker.join(5)
        self.assertFalse(worker.is_alive())
        if not response:
            return None, None
        head, body = response.split(b'\r\n\r\n', 1)
        return int(head.split(b' ')[1]), json.loads(body)

    @contextlib.contextmanager
    def serve(self, port, handler, accepted):
        """Runs the real accept loop over these (stream, peer) pairs until a fatal error."""
        listener = mock.MagicMock()
        listener.__enter__.return_value = listener
        listener.accept.side_effect = [*accepted, OSError(errno.EINVAL, 'fatal')]
        real = socket.socket

        def create(family=socket.AF_INET, *args, **kwargs):
            return listener if family == 40 else real(family, *args, **kwargs)
        with mock.patch.object(bridge.socket, 'AF_VSOCK', 40, create=True), \
                mock.patch.object(bridge.socket, 'VMADDR_CID_ANY', -1, create=True), \
                mock.patch.object(bridge.socket, 'socket', side_effect=create):
            with self.assertRaises(OSError):
                bridge.serve(port, handler)
            listener.bind.assert_called_once_with((-1, port))
            # The admitted stream runs on after the listener is gone, still under the patch.
            yield


class ExosRelayTests(ExosCase):
    def test_only_the_host_reaches_the_router(self):
        listener = self.router()
        guests = [self.pair() for _ in range(4)]
        host, vsock = self.pair()
        host.sendall(bridge.frame(bridge.DATA, b'from-host') + bridge.frame(bridge.END))
        for (guest, _), number in zip(guests, range(4)):
            guest.sendall(bridge.frame(bridge.DATA, b'from-guest-%d' % number))
        # A nested instance, the hypervisor, the guest itself and a wildcard.
        accepted = [(end, (cid, 9)) for (_, end), cid in zip(guests, (3, 0, 1, 0xffffffff))]
        with self.serve(bridge.EXOS_RELAY_PORT, bridge.exos_relay, [*accepted, (vsock, (2, 9))]):
            self.assertEqual(test_bridge.read_all(self.accept(listener)), b'from-host')
        for guest, _ in guests:
            with contextlib.suppress(ConnectionResetError):
                self.assertEqual(guest.recv(1), b'')
        listener.settimeout(0.2)
        with self.assertRaises(TimeoutError):
            listener.accept()

    def test_uses_the_agreed_port_and_socket(self):
        source = test_bridge.BRIDGE.read_text()
        self.assertEqual(bridge.EXOS_RELAY_PORT, 8446)
        self.assertIn("EXOS_ROUTER_SOCKET = '/run/exos-router/router.sock'\n", source)

    def test_half_close_leaves_the_other_direction_open(self):
        listener = self.router()
        host, worker = self.handled(bridge.exos_relay)
        peer = test_bridge.HostPeer(host)
        router = self.accept(listener)
        request = b'GET / HTTP/1.1\r\n\r\n' + bytes(range(256))
        peer.send(bridge.DATA, request)
        peer.send(bridge.END)
        self.assertEqual(test_bridge.read_all(router), request)
        # The host has ended its side; the answer still arrives whole.
        for part in (b'first\0', b'second\xff'):
            router.sendall(part)
            self.assertEqual(self.data(peer), part)
        router.shutdown(socket.SHUT_WR)
        self.assertEqual(peer.read_frame(), (bridge.END, b''))
        host.shutdown(socket.SHUT_RDWR)
        worker.join(5)
        self.assertFalse(worker.is_alive())

    def data(self, peer):
        while True:
            kind, payload = peer.read_frame()
            if kind != bridge.CREDIT:
                self.assertEqual(kind, bridge.DATA)
                return payload

    def test_a_stalled_reader_holds_one_window_and_nobody_else(self):
        listener = self.router()
        stalled, _ = self.handled(bridge.exos_relay)
        slow = test_bridge.HostPeer(stalled)
        source = self.accept(listener)
        payload = bytes(range(256)) * (4 * bridge.WINDOW // 256)

        def write():
            with contextlib.suppress(OSError):
                source.settimeout(30)
                source.sendall(payload)
                source.shutdown(socket.SHUT_WR)
        threading.Thread(target=write, daemon=True).start()
        received = bytearray()
        while len(received) < bridge.WINDOW:
            received += self.data(slow)
        # No credit is granted, so nothing more may come.
        stalled.settimeout(0.3)
        with self.assertRaises(TimeoutError):
            slow.read_frame()
        self.assertEqual(len(received), bridge.WINDOW)
        stalled.settimeout(5)

        other, _ = self.handled(bridge.exos_relay)
        quick = test_bridge.HostPeer(other)
        echo = self.accept(listener)
        quick.send(bridge.DATA, b'ping')
        self.assertEqual(echo.recv(4), b'ping')
        echo.sendall(b'pong')
        self.assertEqual(self.data(quick), b'pong')

        slow.credit(bridge.WINDOW)
        while (item := slow.read_frame())[0] != bridge.END:
            self.assertEqual(item[0], bridge.DATA)
            received += item[1]
            slow.credit(len(item[1]))
        self.assertEqual(bytes(received), payload)

    def test_an_absent_router_closes_the_stream_and_a_later_one_is_used(self):
        def refused():
            host, worker = self.handled(bridge.exos_relay)
            self.assertEqual(host.recv(1), b'')
            worker.join(5)
            self.assertFalse(worker.is_alive())
        refused()
        # A socket file nobody listens on is just as absent.
        self.router().close()
        refused()
        Path(self.router_path).unlink()

        listener = self.router()
        host, _ = self.handled(bridge.exos_relay)
        test_bridge.HostPeer(host).send(bridge.DATA, b'hello')
        self.assertEqual(self.accept(listener).recv(5), b'hello')


class ExosHealthTests(ExosCase):
    def setUp(self):
        super().setUp()
        for event in (bridge.relay_ready, bridge.exos_ready):
            event.set()
            self.addCleanup(event.clear)
        self.patch('incus_health', lambda: {'protocol_version': 1})
        self.patch('guest_identity', lambda: {'guest_contract': 1})

    def health(self):
        return self.request(bridge.health, b'GET /health HTTP/1.1\r\nHost: guest\r\n\r\n')

    def test_a_guest_without_a_router_is_as_healthy_as_before(self):
        with mock.patch.dict(bridge.exos_seed_state, {'value': {'state': 'absent'}}):
            code, body = self.health()
        self.assertEqual(code, 200)
        self.assertEqual(body.pop('exos'), {'relay_version': 1, 'router': 'unavailable',
                                            'seed': {'state': 'absent'}, 'state': 'absent',
                                            'incus_access': {'state': 'unknown'}})
        self.assertEqual(body, {'protocol_version': 1, 'flow_relay_version': 1,
                                'guest_contract': 1})

    def test_the_router_is_reported_when_it_appears_and_when_it_goes(self):
        listener = self.router()
        self.assertEqual(self.health()[1]['exos']['router'], 'available')
        # Its file stays behind, as after a crash.
        listener.close()
        self.assertEqual(self.health()[1]['exos']['router'], 'unavailable')


class ListenerFailureTests(unittest.TestCase):
    """The real `main` in a process of its own, with listeners that are not vsock."""

    def run_main(self, port, failure):
        script = f'''
import errno, importlib.util, threading, time
from unittest import mock
spec = importlib.util.spec_from_file_location("bridge", {str(test_bridge.BRIDGE)!r})
b = importlib.util.module_from_spec(spec)
spec.loader.exec_module(b)
b.EXOS_SEED = "/nonexistent/seed.json"
b.watch_incus_package = lambda: None
b.host_peer = lambda peer: True
busy = threading.Event()
class Listener:
    def __enter__(self): return self
    def __exit__(self, *_): pass
    def bind(self, address):
        self.port = address[1]
        if self.port == {port} and {failure!r} == "bind":
            raise OSError(errno.EADDRINUSE, "bind refused")
    def listen(self, _): pass
    def accept(self):
        if self.port == 8443 and not busy.is_set():
            busy.set()
            return mock.MagicMock(), (2, 1)
        busy.wait()
        if self.port == {port}:
            raise OSError(errno.EINVAL, "accept failed")
        time.sleep(60)
b.flow_relay = lambda _: time.sleep(60)
with mock.patch.object(b.socket, "AF_VSOCK", 40, create=True), mock.patch.object(b.socket, "VMADDR_CID_ANY", -1, create=True), mock.patch.object(b.socket, "socket", lambda *_: Listener()):
    b.main()
'''
        return subprocess.run([sys.executable, '-c', script], capture_output=True, timeout=10)

    def test_a_failed_listener_ends_the_helper_even_with_an_active_stream(self):
        for port in (bridge.EXOS_RELAY_PORT, bridge.INVENTORY_PORT, bridge.EXOS_SEED_PORT, 8444):
            for failure, message in (('bind', b'bind refused'), ('accept', b'accept failed')):
                with self.subTest(port=port, failure=failure):
                    result = self.run_main(port, failure)
                    self.assertEqual(result.returncode, 1, result.stderr.decode())
                    self.assertIn(message, result.stderr)


class FakeIncus(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


INCUS = {
    '/1.0/projects': ['/1.0/projects/default', '/1.0/projects/caf%C3%A9%20%26co'],
    '/1.0/instances?project=default': ['/1.0/instances/web', '/1.0/instances/api'],
    '/1.0/storage-pools/default/volumes?project=default': [
        '/1.0/storage-pools/default/volumes/custom/data%2Fset',
        '/1.0/storage-pools/default/volumes/image/0123abcd',
        '/1.0/storage-pools/default/volumes/container/web'],
    '/1.0/networks?project=default&recursion=1': [
        {'name': 'incusbr0', 'managed': True, 'config': {'secret': 'hunter2'}},
        {'name': 'eth0', 'managed': False, 'config': {}}],
    '/1.0/profiles?project=default': ['/1.0/profiles/default'],
    '/1.0/instances?project=caf%C3%A9%20%26co': [
        '/1.0/instances/db?project=caf%C3%A9+%26co'],
    '/1.0/storage-pools/default/volumes?project=caf%C3%A9%20%26co': [],
    '/1.0/networks?project=caf%C3%A9%20%26co&recursion=1': [],
    '/1.0/profiles?project=caf%C3%A9%20%26co': [],
}


class InventoryTests(ExosCase):
    READ = b'GET /inventory HTTP/1.1\r\nHost: guest\r\nConnection: close\r\n\r\n'

    def setUp(self):
        super().setUp()
        self.requests = []
        self.connections = 0
        self.dripping = None
        self.answers = copy.deepcopy(INCUS)
        case = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = 'HTTP/1.1'

            def setup(self):
                case.connections += 1
                super().setup()

            def do_GET(self):
                case.requests.append((self.command, self.path))
                answer = case.answers.get(self.path)
                body = answer if isinstance(answer, bytes) else json.dumps(
                    {'type': 'sync', 'metadata': answer}).encode()
                self.send_response(200 if answer is not None else 404)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                if self.path == case.dripping:
                    # Always another byte, well within any timeout of a single read.
                    with contextlib.suppress(OSError):
                        for _ in range(200):
                            self.wfile.write(b' ')
                            time.sleep(0.02)
                    return
                self.wfile.write(body)

            def address_string(self):
                return 'unix'

            def log_message(self, *_):
                pass
        self.server = FakeIncus(bridge.INCUS_SOCKET, Handler)
        threading.Thread(target=self.server.serve_forever, args=(0.01,), daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def test_returns_names_only(self):
        code, body = self.request(bridge.inventory, self.READ)
        self.assertEqual(code, 200)
        self.assertEqual(body, {'schema_version': 1, 'projects': [
            {'name': 'café &co', 'instances': ['db'], 'volumes': [], 'networks': [],
             'profiles': []},
            {'name': 'default', 'instances': ['api', 'web'],
             'volumes': ['container/web', 'custom/data/set'], 'networks': ['incusbr0'],
             'profiles': ['default']},
        ]})
        self.assertEqual({method for method, _ in self.requests}, {'GET'})
        self.assertEqual({path for _, path in self.requests}, set(INCUS))

    def test_refuses_every_other_request_without_contacting_incus(self):
        for request in (
            b'POST /inventory HTTP/1.1\r\n\r\n',
            b'DELETE /inventory HTTP/1.1\r\n\r\n',
            b'HEAD /inventory HTTP/1.1\r\n\r\n',
            b'PUT /1.0/instances/web/state HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}',
            b'GET /1.0/instances HTTP/1.1\r\n\r\n',
            b'GET / HTTP/1.1\r\n\r\n',
            b'GET /health HTTP/1.1\r\n\r\n',
            b'GET /inventory?project=default HTTP/1.1\r\n\r\n',
            b'GET /inventory/ HTTP/1.1\r\n\r\n',
            b'GET http://guest/inventory HTTP/1.1\r\n\r\n',
            b'GET /inventory HTTP/1.0\r\n\r\n',
            b'GET /inventory HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}',
            b'GET /inventory HTTP/1.1\r\ncontent-length : 0\r\n\r\n',
            b'GET /inventory HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n',
            b'GET /inventory HTTP/1.1\r\nUpgrade: websocket\r\n\r\n',
            b'GET /inventory HTTP/1.1\r\n\r\nDELETE /1.0/instances/web HTTP/1.1\r\n\r\n',
        ):
            with self.subTest(request=request):
                self.assertEqual(self.request(bridge.inventory, request),
                                 (404, {'error': 'unknown inventory route'}))
        # An unfinished or oversized head gets no answer at all.
        for request in (b'GET /inventory HTTP/1.1\r\n', b'GET /inventory HTTP/1.1\r\nX: ' + b'x' * 20000):
            self.assertEqual(self.answer_or_reset(request), (None, None))
        self.assertEqual((self.connections, self.requests), (0, []))

    def answer_or_reset(self, request):
        try:
            return self.request(bridge.inventory, request)
        except (BrokenPipeError, ConnectionResetError):
            return None, None

    def test_only_the_host_reads_it(self):
        guest, end = self.pair()
        host, vsock = self.pair()
        guest.sendall(self.READ)
        host.sendall(self.READ)
        with self.serve(bridge.INVENTORY_PORT, bridge.inventory, [(end, (3, 9)), (vsock, (2, 9))]):
            self.assertTrue(test_bridge.read_all(host).startswith(b'HTTP/1.1 200'))
        with contextlib.suppress(ConnectionResetError):
            self.assertEqual(guest.recv(1), b'')
        self.assertEqual(self.connections, 1)

    def test_a_failed_read_is_never_a_shorter_list(self):
        instances = '/1.0/instances?project=default'
        for answer in (None, b'not json', b'{}', b'[]', b'{"metadata":{}}',
                       ['/1.0/elsewhere/web'], ['/1.0/instances/'], [7]):
            with self.subTest(answer=answer), contextlib.redirect_stdout(io.StringIO()) as log:
                self.answers[instances] = answer
                self.assertEqual(self.request(bridge.inventory, self.READ),
                                 (503, {'error': 'Incus inventory is unavailable'}))
                self.assertRegex(log.getvalue(), r'\AIncus inventory failed: [A-Za-z]+\n\Z')
        self.server.shutdown()
        self.server.server_close()
        Path(bridge.INCUS_SOCKET).unlink()
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(self.request(bridge.inventory, self.READ)[0], 503)

    def test_the_deadline_covers_every_read_together(self):
        self.patch('INVENTORY_TIMEOUT', 0.3)
        self.dripping = '/1.0/profiles?project=default'
        self.answers[self.dripping] = b' ' * 1000
        started = time.monotonic()
        with contextlib.redirect_stdout(io.StringIO()) as log:
            self.assertEqual(self.request(bridge.inventory, self.READ)[0], 503)
        self.assertLess(time.monotonic() - started, 2)
        self.assertEqual(log.getvalue(), 'Incus inventory failed: TimeoutError\n')

    def test_a_host_that_stops_reading_the_answer_is_dropped(self):
        self.patch('INVENTORY_ANSWER_TIMEOUT', 0.2)
        self.answers['/1.0/instances?project=default'] = [
            f'/1.0/instances/{number:063}' for number in range(20000)]
        host, worker = self.handled(bridge.inventory)
        host.sendall(self.READ)
        worker.join(5)
        self.assertFalse(worker.is_alive())

    def test_does_not_need_the_router(self):
        self.assertFalse(Path(self.router_path).exists())
        self.assertEqual(self.request(bridge.inventory, self.READ)[0], 200)


def encoded(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b'=').decode()


# The contract's public test vector.
VECTOR = Path(__file__).resolve().parents[2] / 'server/test/fixtures/gateway-assertion-v1.json'


class ExosSeedTests(ExosCase):
    """The seed port over a stand-in for systemctl that records its calls. No systemd and no
    exOS take part."""

    def setUp(self):
        super().setUp()
        self.installed = self.root / 'exos-seed' / 'seed.json'
        self.pending = self.root / 'restart-pending'
        self.patch('EXOS_SEED', str(self.installed))
        self.patch('EXOS_RESTART_PENDING', str(self.pending))
        self.patch('EXOS_STATE_LIST', str(self.root / 'state-list'))
        self.calls = []
        self.restart = lambda: 0
        self.patch('subprocess', types.SimpleNamespace(**{**vars(subprocess), 'run': self.systemctl}))
        state = mock.patch.dict(bridge.exos_seed_state, {'value': {'state': 'absent'}})
        state.start()
        self.addCleanup(state.stop)

    def systemctl(self, command, check, timeout, **_):
        self.calls.append(command)
        code = self.restart() if command[1] == 'restart' else 1
        if check and code:
            raise subprocess.CalledProcessError(code, command)

    @property
    def restarts(self):
        return self.calls.count(['systemctl', 'restart', 'exos.service'])

    def seed(self, reader=None):
        """Public values made for this test. The signing key is random bytes of its size."""
        gateway = {'id': 'macus', 'keys': [{'key_id': 'k1', 'public_key': encoded(os.urandom(1952))}]}
        seed = {'version': 1, 'host_id': 'host-1', 'domain': 'macus.internal',
                'targets': ['host-1'], 'gateways': [gateway]}
        if reader is not None:
            seed['reader'] = {'alg': 'X-Wing', 'public_key': encoded(reader)}
        return seed

    def reader(self):
        # Zeros are below the modulus, so this has the form of a key. Nobody has the private one.
        return bytes(1152) + os.urandom(32) + (9).to_bytes(32, 'little')

    def deliver(self, seed, head=b'PUT /seed HTTP/1.1\r\nHost: guest\r\n'):
        body = seed if isinstance(seed, bytes) else json.dumps(seed).encode()
        with contextlib.redirect_stdout(io.StringIO()) as log:
            answer = self.request(
                bridge.exos_delivery, head + b'Content-Length: %d\r\n\r\n' % len(body) + body)
        self.log = log.getvalue()
        return answer

    def reported(self):
        return bridge.exos_health()['seed']

    def reload(self):
        """What a helper that starts now reports."""
        with contextlib.redirect_stdout(io.StringIO()) as log:
            bridge.load_exos_seed()
        self.log = log.getvalue()
        return self.reported()

    def expected(self, seed, reader=None):
        result = {'state': 'installed',
                  'sha256': hashlib.sha256(json.dumps(seed).encode()).hexdigest()}
        if reader is not None:
            result['reader_key_id'] = hashlib.sha256(reader).hexdigest()
        return result

    def test_installs_a_seed_for_root_only_and_restarts_exos_once(self):
        reader = self.reader()
        seed = self.seed(reader)
        self.assertEqual(self.reload(), {'state': 'absent'})
        self.assertEqual(self.deliver(seed), (200, self.expected(seed, reader)))
        self.assertEqual(self.log, 'TAMA_EXOS_SEED_INSTALLED\n')
        self.assertEqual(self.installed.read_bytes(), json.dumps(seed).encode())
        self.assertEqual(stat.S_IMODE(self.installed.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(self.installed.parent.stat().st_mode), 0o700)
        self.assertEqual(os.listdir(self.installed.parent), ['seed.json'])
        # The unit may have failed too often to be started without the reset.
        self.assertEqual(self.calls, [['systemctl', 'reset-failed', 'exos.service'],
                                      ['systemctl', 'restart', 'exos.service']])
        self.assertFalse(self.pending.exists())
        self.assertEqual(self.reported(), self.expected(seed, reader))
        self.assertEqual(self.reload(), self.expected(seed, reader))

    def test_the_file_is_complete_and_its_restart_noted_before_exos_restarts(self):
        seed = self.seed()

        def restart():
            self.assertEqual(json.loads(self.installed.read_text()), seed)
            self.assertTrue(self.pending.exists())
            # Not reported as installed while exOS still has the earlier copy.
            self.assertEqual(self.reported(), dict(self.expected(seed), state='pending'))
            return 0
        self.restart = restart
        self.assertEqual(self.deliver(seed)[0], 200)
        self.assertEqual(self.restarts, 1)

    def test_an_equal_seed_changes_nothing(self):
        seed = self.seed(self.reader())
        self.deliver(seed)
        before = self.installed.stat()
        self.calls.clear()
        code, answer = self.deliver(seed)
        self.assertEqual((code, answer['state'], self.log), (200, 'unchanged', ''))
        self.assertEqual(answer['sha256'], self.reported()['sha256'])
        # Also after the helper itself has restarted.
        self.reload()
        self.assertEqual(self.deliver(seed)[1]['state'], 'unchanged')
        after = self.installed.stat()
        self.assertEqual((before.st_ino, before.st_mtime_ns), (after.st_ino, after.st_mtime_ns))
        self.assertEqual(self.calls, [])

    def test_a_changed_seed_replaces_the_file_with_one_restart_each(self):
        first, second = self.reader(), self.reader()
        seed = self.seed(first)
        self.deliver(seed)
        seed['reader']['public_key'] = encoded(second)
        self.assertEqual(self.deliver(seed), (200, self.expected(seed, second)))
        # A rotation holds two signing keys for a while.
        keys = seed['gateways'][0]['keys']
        keys.append({'key_id': 'k2', 'public_key': encoded(os.urandom(1952)),
                     'not_before': 1, 'not_after': 2})
        self.assertEqual(self.deliver(seed)[0], 200)
        self.assertEqual(json.loads(self.installed.read_text()), seed)
        self.assertEqual(self.restarts, 3)

    def test_the_same_change_sent_twice_at_once_restarts_exos_once(self):
        seed = self.seed()
        entered, leave = threading.Event(), threading.Event()

        def restart():
            entered.set()
            return 0 if leave.wait(5) else 1
        self.restart = restart
        results = []
        workers = [threading.Thread(target=lambda: results.append(
            bridge.install_exos_seed(json.dumps(seed).encode())['state'])) for _ in range(2)]
        for worker in workers:
            worker.start()
        self.assertTrue(entered.wait(5))
        time.sleep(0.1)
        leave.set()
        for worker in workers:
            worker.join(5)
        self.assertEqual(sorted(results), ['installed', 'unchanged'])
        self.assertEqual(self.restarts, 1)

    def test_a_new_root_has_no_seed_until_one_is_sent(self):
        seed = self.seed(self.reader())
        self.deliver(seed)
        # The upgrade's new root: neither the file nor the state of the earlier helper.
        self.installed.unlink()
        self.installed.parent.rmdir()
        self.assertEqual(self.reload(), {'state': 'absent'})
        self.assertEqual(self.deliver(seed)[1]['state'], 'installed')
        self.assertEqual(self.restarts, 2)

    def test_a_failed_restart_is_reported_and_tried_again_with_the_same_seed(self):
        first, seed = self.seed(), self.seed()
        self.deliver(first)

        def missing():
            raise FileNotFoundError('systemctl')

        def late():
            raise subprocess.TimeoutExpired('systemctl', 1)
        for restart in (lambda: 1, missing, late):
            self.restart = restart
            self.assertEqual(self.deliver(seed), (503, {'error': 'exos_not_restarted'}))
            self.assertRegex(self.log, r'\ATAMA_EXOS_SEED_REFUSED: exos_not_restarted [A-Za-z]+\n\Z')
            # The Mac sends it again for this state, also after the helper has restarted.
            pending = dict(self.expected(seed), state='pending')
            self.assertEqual(self.reported(), pending)
            self.assertEqual(self.reload(), pending)
        self.restart = lambda: 0
        self.assertEqual(self.deliver(seed), (200, self.expected(seed)))
        self.assertEqual(self.deliver(seed)[1]['state'], 'unchanged')

    def test_an_interrupted_write_keeps_the_installed_seed(self):
        first, seed = self.seed(), self.seed()
        self.deliver(first)
        self.calls.clear()
        for name in ('replace', 'fsync'):
            with self.subTest(name), \
                    mock.patch.object(bridge.os, name, side_effect=OSError(errno.ENOSPC, 'full')):
                self.assertEqual(self.deliver(seed), (503, {'error': 'seed_not_installed'}))
            self.assertEqual(self.installed.read_bytes(), json.dumps(first).encode())
            self.assertEqual(os.listdir(self.installed.parent), ['seed.json'])
            self.assertFalse(self.pending.exists())
            self.assertEqual(self.reported(), self.expected(first))
        self.assertEqual(self.calls, [])

    def test_a_helper_killed_at_any_step_leaves_a_whole_seed_and_sends_the_rest_again(self):
        """Each step is reached in a process of its own, which then ends without cleaning up."""
        first, seed = (json.dumps(self.seed()).encode() for _ in range(2))
        steps = {'write': (first, 1), 'rename': (first, 1), 'restart': (seed, 1), 'clear': (seed, 1)}
        for step, (left, restarts) in steps.items():
            with self.subTest(step):
                with contextlib.suppress(FileNotFoundError):
                    self.pending.unlink()
                self.deliver(first)
                script = f'''
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("bridge", {str(test_bridge.BRIDGE)!r})
b = importlib.util.module_from_spec(spec)
spec.loader.exec_module(b)
b.EXOS_SEED, b.EXOS_RESTART_PENDING = {str(self.installed)!r}, {str(self.pending)!r}
end = lambda *_: os._exit(7)
b.restart_exos = end if {step!r} == "restart" else lambda: None
if {step!r} == "write": b.os.fsync = end
if {step!r} == "rename": b.os.replace = end
if {step!r} == "clear": b.os.unlink = end
b.install_exos_seed(sys.stdin.buffer.read())
'''
                self.assertEqual(subprocess.run([sys.executable, '-c', script], input=seed,
                                                timeout=10).returncode, 7)
                self.assertEqual(self.installed.read_bytes(), left)
                self.assertEqual(self.reload(), dict(bridge.describe_exos_seed(left), state='pending'))
                # What the write left behind is gone.
                self.assertEqual(os.listdir(self.installed.parent), ['seed.json'])
                self.calls.clear()
                self.assertEqual(self.deliver(seed)[1]['state'], 'installed')
                self.assertEqual((self.installed.read_bytes(), self.restarts), (seed, restarts))

    def test_a_refused_seed_keeps_the_installed_one_and_is_not_logged(self):
        good = self.seed(self.reader())
        self.deliver(good)
        self.calls.clear()

        def changed(change):
            seed = copy.deepcopy(good)
            change(seed, seed['gateways'][0], seed['gateways'][0]['keys'][0])
            return seed
        key = good['gateways'][0]['keys'][0]['public_key']
        text = json.dumps(good)
        low = [(value + extra).to_bytes(32, 'little') for value in bridge.X25519_LOW_ORDER
               for extra in (0, 1 << 255)]
        seeds = {
            'empty': b'', 'not json': b'{"SECRET', 'not ascii': b'\xff\xfe\xfd', 'list': [],
            # Python would read this, and exOS would not.
            'utf-16': text.encode('utf-16'),
            'deep': b'[' * 60000,
            'version': changed(lambda s, g, k: s.update(version=2)),
            'boolean version': changed(lambda s, g, k: s.update(version=True)),
            'host': changed(lambda s, g, k: s.update(host_id='SECRET host')),
            'domain': changed(lambda s, g, k: s.update(domain='SECRET.internal')),
            'trailing newline': changed(lambda s, g, k: s.update(domain='macus.internal\n')),
            'targets': changed(lambda s, g, k: s.update(targets=[])),
            'no host in targets': changed(lambda s, g, k: s.update(targets=['local'])),
            'no gateways': changed(lambda s, g, k: s.update(gateways=[])),
            'same gateway twice': changed(lambda s, g, k: s['gateways'].append(g)),
            'no keys': changed(lambda s, g, k: g.update(keys=[])),
            'same key id twice': changed(lambda s, g, k: g['keys'].append(k)),
            'loose encoding': changed(lambda s, g, k: k.update(public_key=key[:-1] + '9')),
            'padded key': changed(lambda s, g, k: k.update(public_key=key + '=')),
            'key number': changed(lambda s, g, k: k.update(public_key=7)),
            'window': changed(lambda s, g, k: k.update(not_before=2, not_after=1)),
            'boolean window': changed(lambda s, g, k: k.update(not_before=True)),
            # Nothing but the documented public values, whatever it is called.
            'private key': changed(lambda s, g, k: k.update(private_key='SECRET')),
            'gateway field': changed(lambda s, g, k: g.update(seed='SECRET')),
            'seed field': changed(lambda s, g, k: s.update(note='SECRET')),
            'private reader key': changed(lambda s, g, k: s['reader'].update(x25519='SECRET')),
            # Hidden from a reader that keeps the last of two equal names.
            'repeated field': text.replace('"host_id"', '"host_id": "SECRET", "host_id"', 1).encode(),
            'reader null': changed(lambda s, g, k: s.update(reader=None)),
            'reader text': changed(lambda s, g, k: s.update(reader='SECRET')),
            'reader without algorithm': changed(lambda s, g, k: s['reader'].pop('alg')),
            'reader algorithm': changed(lambda s, g, k: s['reader'].update(alg='ML-KEM-768')),
        }
        # Well encoded, but the size of a private seed, of a private key, or off by one.
        for size in (32, 4032, 1951, 1953):
            seeds[f'{size} bytes'] = changed(
                lambda s, g, k: k.update(public_key=encoded(bytes(size))))
        readers = {f'low order {number}': bytes(1184) + point for number, point in enumerate(low)}
        for size in (32, 1184, 1215, 1217, 2432):
            readers[f'{size} reader bytes'] = bytes(size)
        point = (9).to_bytes(32, 'little')
        readers['first number too large'] = b'\x01\x0d' + bytes(1182) + point
        readers['last number too large'] = bytes(1150) + b'\x10\xd0' + bytes(32) + point
        for name, raw in readers.items():
            seeds[name] = changed(lambda s, g, k: s['reader'].update(public_key=encoded(raw)))
        for name, seed in seeds.items():
            with self.subTest(name):
                self.assertEqual(self.deliver(seed), (400, {'error': 'invalid_seed'}))
                self.assertRegex(self.log, r'\ATAMA_EXOS_SEED_REFUSED: invalid_seed [A-Za-z]+\n\Z')
        self.assertEqual(self.installed.read_bytes(), text.encode())
        self.assertEqual(self.reported()['state'], 'installed')
        self.assertEqual((self.calls, self.pending.exists()), ([], False))

    def test_the_seed_of_the_contract_is_accepted(self):
        self.assertEqual(self.deliver(json.loads(VECTOR.read_text())['seed'])[0], 200)

    def test_the_host_is_always_a_target(self):
        for targets in (['host-1'], ['host-1', 'local'], ['local', 'host-1']):
            with self.subTest(targets):
                self.assertEqual(self.deliver(dict(self.seed(), targets=targets))[0], 200)
        # exOS takes the host itself then.
        seed = self.seed()
        del seed['targets']
        self.assertEqual(self.deliver(seed)[0], 200)
        self.assertEqual(self.deliver(dict(self.seed(), targets=['host-2', 'local'])),
                         (400, {'error': 'invalid_seed'}))
        self.assertEqual(self.installed.read_bytes(), json.dumps(seed).encode())

    def test_the_largest_numbers_of_a_reader_key_are_accepted(self):
        reader = b'\x00\x0d\xd0' * 384 + bytes(32) + (9).to_bytes(32, 'little')
        self.assertEqual(self.deliver(self.seed(reader))[0], 200)

    def test_an_oversized_or_unfinished_seed_installs_nothing(self):
        head = b'PUT /seed HTTP/1.1\r\nContent-Length: %d\r\n\r\n'
        self.assertEqual(self.request(bridge.exos_delivery, head % (bridge.EXOS_SEED_LIMIT + 1)),
                         (413, {'error': 'seed_too_large'}))
        seed = json.dumps(self.seed()).encode()
        # A valid seed of exactly the limit is taken.
        self.assertEqual(self.deliver(seed.ljust(bridge.EXOS_SEED_LIMIT))[0], 200)
        self.installed.unlink()
        self.calls.clear()
        # The connection ends one byte early, so there is no answer either.
        self.assertEqual(self.request(bridge.exos_delivery, head % len(seed) + seed[:-1]), (None, None))
        self.assertFalse(self.installed.exists())
        self.assertEqual(self.calls, [])

    def test_every_other_request_is_refused(self):
        seed = json.dumps(self.seed()).encode()
        length = b'Content-Length: %d\r\n' % len(seed)
        for head in (
            b'GET /seed HTTP/1.1\r\n' + length, b'POST /seed HTTP/1.1\r\n' + length,
            b'PUT /seed HTTP/1.0\r\n' + length, b'PUT /seed/ HTTP/1.1\r\n' + length,
            b'PUT /seed?a=1 HTTP/1.1\r\n' + length, b'PUT /health HTTP/1.1\r\n' + length,
            b'PUT /seed HTTP/1.1\r\n', b'PUT /seed HTTP/1.1\r\n' + length + length,
            b'PUT /seed HTTP/1.1\r\nContent-Length: +%d\r\n' % len(seed),
            b'PUT /seed HTTP/1.1\r\nContent-Length: %d\r\n' % (len(seed) - 1),
            b'PUT /seed HTTP/1.1\r\nTransfer-Encoding: chunked\r\n' + length,
        ):
            with self.subTest(head[:60]):
                self.assertEqual(self.request(bridge.exos_delivery, head + b'\r\n' + seed),
                                 (404, {'error': 'unknown seed route'}))
        self.assertFalse(self.installed.parent.exists())
        self.assertEqual(self.calls, [])

    def test_only_the_host_can_send_one(self):
        self.assertEqual(bridge.EXOS_SEED_PORT, 8449)
        seed = json.dumps(self.seed()).encode()
        request = b'PUT /seed HTTP/1.1\r\nContent-Length: %d\r\n\r\n' % len(seed) + seed
        guests = [self.pair() for _ in range(4)]
        for guest, _ in guests:
            guest.sendall(request)
        # A nested instance, the hypervisor, the guest itself and a wildcard.
        accepted = [(end, (cid, 9)) for (_, end), cid in zip(guests, (3, 0, 1, 0xffffffff))]
        with self.serve(bridge.EXOS_SEED_PORT, bridge.exos_delivery, accepted):
            for guest, _ in guests:
                with contextlib.suppress(ConnectionResetError):
                    self.assertEqual(guest.recv(1), b'')
        self.assertFalse(self.installed.parent.exists())
        host, vsock = self.pair()
        host.sendall(request)
        with contextlib.redirect_stdout(io.StringIO()), \
                self.serve(bridge.EXOS_SEED_PORT, bridge.exos_delivery, [(vsock, (2, 9))]):
            self.assertTrue(test_bridge.read_all(host).startswith(b'HTTP/1.1 200'))
        self.assertEqual(self.installed.read_bytes(), seed)

    def test_a_damaged_installed_seed_is_reported_and_replaced(self):
        self.installed.parent.mkdir(mode=0o700)
        self.installed.write_bytes(b'{"SECRET')
        self.assertEqual(self.reload(), {'state': 'invalid'})
        self.assertRegex(self.log, r'\ATAMA_EXOS_SEED_INVALID: [A-Za-z]+\n\Z')
        self.assertEqual(self.deliver(self.seed())[1]['state'], 'installed')

    def test_nothing_installed_can_stop_the_helper(self):
        """`main` starts its listeners whatever the installed file holds."""
        for content in (None, b'\xff', json.dumps(self.seed()).encode()):
            with self.subTest(content=type(content)), \
                    mock.patch.object(bridge.threading, 'Thread') as threads, \
                    mock.patch.object(bridge, 'run_or_exit') as health, \
                    contextlib.redirect_stdout(io.StringIO()):
                if content is not None:
                    self.installed.parent.mkdir(mode=0o700, exist_ok=True)
                    self.installed.write_bytes(content)
                bridge.main()
                health.assert_called_once_with(8444, bridge.health)
                served = {call.kwargs['args'][0] for call in threads.call_args_list
                          if 'args' in call.kwargs}
                self.assertEqual(served, {8443, 8445, 8446, 8448, 8449})


class ExosStateTests(ExosSeedTests):
    """An image that keeps the state of exOS on the data disk. Files stand in for the results of
    the storage step and of the key step, and a function for systemd."""
    LIST = 'exos 900 2\nkeys 0 1\nexos-incus 901 3\n'
    IMAGE = {'exos': 2, 'keys': 1, 'exos-incus': 3}
    RECORD = 'record=exos=2,keys=1,exos-incus=3,exos-old=1\n'
    POOL = {**IMAGE, 'exos-old': 1}

    def setUp(self):
        super().setUp()
        self.list = self.root / 'state-list'
        self.list.write_text(self.LIST)
        self.result = self.root / 'state-result'
        self.patch('EXOS_STATE_RESULT', str(self.result))
        self.key = self.root / 'checkpoint.pub'
        self.patch('EXOS_CHECKPOINT_KEY', str(self.key))
        self.key_status, self.active = '0', True
        self.step = self.ready
        backend = self.root / 'storage-backend'
        backend.write_text('zfs\n')
        self.backend = backend
        self.patch('STORAGE_BACKEND', str(backend))
        # The properties of the pool.
        self.pool = {}
        host = mock.patch.dict(bridge.exos_host_state, {'value': {}, 'logged': False})
        host.start()
        self.addCleanup(host.stop)

    def reported(self):
        """The seed alone. The tests of the host look at all of it."""
        report = super().reported()
        report.pop('host_id', None)
        return report

    def ready(self):
        self.result.write_text('state=ready\n' + self.RECORD)
        self.key.write_bytes(bytes(1952))

    def zfs(self, command, timeout):
        self.assertLessEqual(timeout, 5)
        self.assertEqual((command[:5], command[6:]), (['zfs', 'get', '-H', '-o', 'value'], ['tama-data']))
        value = self.pool.get(command[5], '-')
        if value is None:
            raise subprocess.CalledProcessError(1, command)
        return types.SimpleNamespace(returncode=0, stdout=value.encode() + b'\n')

    def systemctl(self, command, check, timeout, **_):
        if command[0] == 'zfs':
            return self.zfs(command, timeout)
        self.calls.append(command)
        code, output = 0, b''
        if command[1] == 'restart':
            code = self.restart()
            self.step()
        elif command[1] == 'is-active':
            code = 0 if self.active else 3
        elif command[1] == 'show':
            # Health waits for this, and the Mac gives all of health two seconds.
            self.assertLessEqual(timeout, 0.5)
            output = self.key_status.encode() + b'\n'
        elif command[1] == 'reset-failed':
            code = 1
        if check and code:
            raise subprocess.CalledProcessError(code, command)
        return types.SimpleNamespace(returncode=code, stdout=output)

    @property
    def restarts(self):
        self.assertNotIn(['systemctl', 'restart', 'exos.service'], self.calls)
        return self.calls.count(['systemctl', 'restart', 'tama-exos.target'])

    def health(self):
        for event in (bridge.relay_ready, bridge.exos_ready):
            event.set()
            self.addCleanup(event.clear)
        with mock.patch.object(bridge, 'incus_health', lambda: {'protocol_version': 1}), \
                mock.patch.object(bridge, 'guest_identity', lambda: {}):
            code, body = self.request(bridge.health, b'GET /health HTTP/1.1\r\nHost: guest\r\n\r\n')
        # Whatever state exOS is in, the guest is healthy.
        self.assertEqual((code, body['protocol_version']), (200, 1))
        exos = body['exos']
        shown_elsewhere = ('relay_version', 'router', 'seed', 'incus_access')
        return {name: exos[name] for name in exos if name not in shown_elsewhere}

    # The one seed test that names the command: here it covers all of exOS.
    def test_installs_a_seed_for_root_only_and_restarts_exos_once(self):
        self.assertEqual(self.deliver(self.seed())[1]['state'], 'installed')
        self.assertEqual(self.calls, [
            ['systemctl', 'reset-failed', 'tama-exos-state.service', 'exos*.service'],
            ['systemctl', 'restart', 'tama-exos.target'],
            ['systemctl', 'is-active', '--quiet', 'exos.service']])
        self.assertFalse(self.pending.exists())

    # Health.

    def test_an_image_without_the_step_reports_only_that(self):
        self.list.unlink()
        # Left by nobody, and still not believed.
        self.step()
        self.assertEqual(self.health(), {'state': 'absent'})
        self.assertEqual(self.calls, [])

    def test_the_versions_of_the_image_are_there_before_the_first_seed(self):
        self.assertEqual(self.health(), {'state': 'absent', 'image_versions': self.IMAGE,
                                         'checkpoint_key': {'state': 'absent'}})
        self.assertEqual(self.calls, [])

    def test_ready_state_with_its_key(self):
        self.step()
        raw = os.urandom(1952)
        self.key.write_bytes(raw)
        self.assertEqual(self.health(), {
            'state': 'ready', 'image_versions': self.IMAGE, 'state_versions': self.POOL,
            'checkpoint_key': {'state': 'present', 'public_key': encoded(raw)}})
        self.assertEqual(self.calls, [])

    def test_each_refusal_is_reported_without_a_key(self):
        self.key.write_bytes(bytes(1952))
        for reason in sorted(bridge.EXOS_REFUSALS):
            with self.subTest(reason):
                self.result.write_text(f'state=refused\nreason={reason}\n')
                expected = {'state': 'refused', 'reason': reason, 'image_versions': self.IMAGE,
                            'checkpoint_key': {'state': 'absent'}}
                self.assertEqual(self.health(), expected)
                self.result.write_text(f'state=refused\nreason={reason}\n' + self.RECORD)
                self.assertEqual(self.health(), dict(expected, state_versions=self.POOL))

    def test_a_refused_provider_is_named_with_its_reason_while_exos_runs(self):
        self.list.write_text(self.LIST + 'exos-caddy 902 1\n')
        self.step()
        ready = self.health()
        self.assertNotIn('refused_providers', ready)
        for reason in sorted(bridge.EXOS_REFUSALS):
            with self.subTest(reason):
                self.result.write_text(f'state=ready\n{self.RECORD}refused=exos-incus:{reason}\n')
                self.assertEqual(self.health(), dict(ready, refused_providers={'exos-incus': reason}))
        self.result.write_text(
            f'state=ready\n{self.RECORD}refused=exos-incus:state_newer exos-caddy:no_space\n')
        self.assertEqual(self.health()['refused_providers'],
                         {'exos-incus': 'state_newer', 'exos-caddy': 'no_space'})
        # A retry would restart an exOS that works.
        self.deliver(self.seed())
        self.result.write_text(f'state=ready\n{self.RECORD}refused=exos-caddy:no_space\n')
        self.calls.clear()
        self.watch(3)
        self.assertEqual(self.calls, [])

    def test_unknown_providers_and_reasons_are_left_out(self):
        for line in ('', 'exos-incus', 'exos-incus:', 'exos-incus:SECRET', 'exos-incus:no_space:x',
                     # Not in this image, and not a provider.
                     'exos-old:no_space', 'exos:no_space', 'keys:no_space', ':no_space'):
            with self.subTest(line):
                self.result.write_text(f'state=ready\n{self.RECORD}refused={line}\n')
                self.assertNotIn('refused_providers', self.health())
                self.result.write_text(
                    f'state=ready\n{self.RECORD}refused={line} exos-incus:no_space\n')
                self.assertEqual(self.health()['refused_providers'], {'exos-incus': 'no_space'})

    def test_the_reasons_are_those_of_the_storage_step(self):
        script = (test_bridge.BRIDGE.parent / 'storage.sh').read_text()
        for reason in bridge.EXOS_REFUSALS:
            self.assertRegex(script, rf'(exos_refuse|echo|exos_drop "[^"]+") {reason}\b')

    def test_a_key_that_is_missing_or_damaged(self):
        self.step()
        for status, state in (('65', 'damaged'), ('1', 'absent'), ('0', 'absent'), ('', 'absent')):
            for content in (None, b'', bytes(1951), bytes(1953), b'SECRET'):
                with self.subTest(status=status, size=content and len(content)):
                    self.key_status = status
                    self.key.unlink(missing_ok=True)
                    if content is not None:
                        self.key.write_bytes(content)
                    self.assertEqual(self.health()['checkpoint_key'], {'state': state})
        self.key.unlink()
        self.key.mkdir()
        self.assertEqual(self.health()['checkpoint_key'], {'state': 'absent'})

    def test_a_systemd_that_does_not_answer_leaves_the_guest_healthy(self):
        self.step()
        self.key.unlink()
        for error in (FileNotFoundError('systemctl'), subprocess.TimeoutExpired('systemctl', 2)):
            with mock.patch.object(bridge.subprocess, 'run', side_effect=error):
                self.assertEqual(self.health()['checkpoint_key'], {'state': 'absent'})

    def test_malformed_files_are_never_guessed(self):
        for text in ('', 'exos', 'exos 900\n', 'exos 900 0\n', 'exos 900 1\nexos 901 2\n', 'exos 900 x\n',
                     'EXOS 900 1\n', '\n' + self.LIST, '\xff'):
            with self.subTest(list=text):
                self.list.write_text(text, encoding='latin-1')
                self.assertNotIn('image_versions', self.health())
        self.list.write_text(self.LIST)
        for text in ('', 'state\n', 'state=other\n', 'state=refused\n', 'state=refused\nreason=SECRET\n', '\xff'):
            with self.subTest(result=text):
                self.result.write_text(text, encoding='latin-1')
                self.assertEqual(self.health(), {'state': 'absent', 'image_versions': self.IMAGE,
                                                 'checkpoint_key': {'state': 'absent'}})
        self.result.write_text('state=ready\nrecord=exos=1,exos=2\n')
        self.assertNotIn('state_versions', self.health())
        for path in (self.list, self.result):
            path.unlink()
            path.mkdir()
        self.assertEqual(self.health(), {'state': 'absent', 'checkpoint_key': {'state': 'absent'}})

    def test_the_private_key_is_never_opened(self):
        """Any file beside the expected ones is a trap, whoever opens it."""
        opened = []

        def trap(real):
            def opening(path, *args, **kwargs):
                opened.append(str(path))
                return real(path, *args, **kwargs)
            return opening
        with mock.patch('builtins.open', trap(open)), mock.patch.object(bridge.os, 'open', trap(os.open)):
            self.step()
            self.health()
            self.key.unlink()
            for status in ('0', '65'):
                self.key_status = status
                self.health()
            bridge.retry_exos_state()
        self.assertTrue(opened)
        self.assertEqual(set(opened) - {str(path) for path in (self.list, self.result, self.key)}, set())
        self.assertNotIn('checkpoint.der', test_bridge.BRIDGE.read_text())
        self.assertNotIn('/var/lib/tama-exos', test_bridge.BRIDGE.read_text())

    # Seeds and retries.

    def refuse(self, reason):
        self.step = lambda: self.result.write_text(f'state=refused\nreason={reason}\n')

    def test_a_seed_is_installed_although_the_state_is_refused(self):
        # Sent again every 30 seconds otherwise, with a restart for each.
        for reason in sorted(bridge.EXOS_REFUSALS):
            with self.subTest(reason):
                self.refuse(reason)
                self.active = False
                seed = self.seed()
                self.assertEqual(self.deliver(seed)[1]['state'], 'installed')
                self.assertEqual(self.deliver(seed)[1]['state'], 'unchanged')
                self.assertEqual(self.reported()['state'], 'installed')

    def test_a_seed_is_installed_although_the_key_is_damaged(self):
        self.key_status, self.active = '65', False
        self.step = lambda: self.result.write_text('state=ready\n')
        self.assertEqual(self.deliver(self.seed())[1]['state'], 'installed')

    def test_exos_that_does_not_run_or_a_step_without_result_keeps_the_seed_pending(self):
        self.active = False
        self.assertEqual(self.deliver(self.seed()), (503, {'error': 'exos_not_restarted'}))
        self.result.unlink()
        self.step = lambda: None
        self.assertEqual(self.deliver(self.seed()), (503, {'error': 'exos_not_restarted'}))
        self.assertEqual(self.reported()['state'], 'pending')

    def watch(self, rounds):
        """`rounds` minutes of the thread that `main` starts."""
        waits = []

        def sleep(seconds):
            waits.append(seconds)
            if len(waits) > rounds:
                raise KeyboardInterrupt
        with contextlib.redirect_stdout(io.StringIO()) as log, self.assertRaises(KeyboardInterrupt):
            bridge.watch_exos_state(sleep)
        self.assertEqual(set(waits), {60})
        return log.getvalue()

    def test_a_refusal_that_can_pass_is_tried_again_until_it_does(self):
        for reason in ('no_space', 'mount_failed'):
            with self.subTest(reason):
                self.refuse(reason)
                self.deliver(self.seed())
                self.calls.clear()
                self.assertEqual(self.watch(5), '')
                self.assertEqual(self.restarts, 5)
                self.step = lambda: self.result.write_text('state=ready\n')
                self.watch(5)
                self.assertEqual(self.restarts, 6)

    def test_other_refusals_and_a_damaged_key_are_not_tried_again(self):
        for reason in sorted(bridge.EXOS_REFUSALS - {'no_space', 'mount_failed'}):
            with self.subTest(reason):
                self.refuse(reason)
                self.deliver(self.seed())
                self.calls.clear()
                self.watch(3)
                self.assertEqual(self.calls, [])
        self.step = lambda: self.result.write_text('state=ready\n')
        self.key_status = '65'
        self.deliver(self.seed())
        self.calls.clear()
        self.watch(3)
        self.assertEqual(self.calls, [])

    def test_nothing_is_tried_without_a_seed_or_while_the_mac_sends_it_again(self):
        self.refuse('no_space')
        self.step()
        self.watch(2)
        self.assertEqual(self.calls, [])
        self.deliver(self.seed())
        self.pending.touch()
        self.assertEqual(self.reload()['state'], 'pending')
        self.calls.clear()
        self.watch(2)
        self.assertEqual(self.calls, [])

    def test_a_failing_retry_does_not_end_the_thread(self):
        self.refuse('no_space')
        self.deliver(self.seed())
        self.calls.clear()
        with mock.patch.object(bridge, 'exos_state', side_effect=ValueError):
            self.assertEqual(self.watch(3), 'TAMA_EXOS_RETRY_FAILED: ValueError\n' * 3)

    def test_exos_that_does_not_start_after_a_retry_is_left_to_the_mac(self):
        self.refuse('no_space')
        seed = self.seed()
        self.deliver(seed)
        # Now there is room, and exOS does not start for another reason.
        self.step, self.active = self.ready, False
        self.calls.clear()
        self.assertEqual(self.watch(3), 'TAMA_EXOS_RETRY_FAILED: CalledProcessError\n')
        self.assertEqual((self.restarts, self.health()['state']), (1, 'ready'))
        # The Mac sends it again for this state, also after the helper has restarted.
        self.assertEqual(self.reported()['state'], 'pending')
        self.assertEqual(self.reload()['state'], 'pending')
        self.active = True
        self.assertEqual(self.deliver(seed)[1]['state'], 'installed')
        self.assertEqual(self.restarts, 2)

    # The host that the data disk belongs to.

    def claim(self):
        """As the state step does it: the host of the seed comes before the state."""
        host = json.loads(self.installed.read_text())['host_id']
        self.pool.setdefault('tama:exos-host', host)
        self.pool['tama:exos-state'] = 'exos=2,keys=1'
        self.ready()

    def host(self):
        return bridge.exos_health()['seed'].get('host_id', 'not reported')

    def test_a_new_data_disk_has_no_host_until_exos_has_state_on_it(self):
        self.step = self.claim
        self.reload()
        # Not the same as a report without the field.
        self.assertEqual(bridge.exos_health()['seed'], {'state': 'absent', 'host_id': None})
        seed = self.seed()
        # The answer to a seed is as it was. Health names the host.
        self.assertEqual(self.deliver(seed), (200, self.expected(seed)))
        self.assertEqual(bridge.exos_health()['seed'], dict(self.expected(seed), host_id='host-1'))
        # A new root has no seed, and the data disk still has its host.
        self.installed.unlink()
        self.reload()
        self.assertEqual(bridge.exos_health()['seed'], {'state': 'absent', 'host_id': 'host-1'})

    def test_a_host_is_reported_although_exos_did_not_start(self):
        self.step, self.active = self.claim, False
        self.assertEqual(self.deliver(self.seed())[0], 503)
        self.assertEqual((self.reported()['state'], self.host()), ('pending', 'host-1'))

    def test_a_seed_for_another_host_changes_nothing(self):
        first = self.seed()
        self.step = self.claim
        self.deliver(first)
        for host in ('host-2', 'HOST-1'):
            other = dict(first, host_id=host, targets=[host])
            self.calls.clear()
            self.assertEqual(self.deliver(other), (409, {'error': 'other_host'}))
            self.assertEqual(self.log, 'TAMA_EXOS_SEED_REFUSED: other_host OtherHost\n')
            self.assertEqual((self.installed.read_bytes(), self.calls, self.pending.exists()),
                             (json.dumps(first).encode(), [], False))
            self.assertEqual((self.reported(), self.host()), (self.expected(first), 'host-1'))
        # Also on a new root, where no seed is installed.
        self.installed.unlink()
        self.assertEqual(self.deliver(other)[0], 409)
        self.assertEqual((self.installed.exists(), self.calls), (False, []))

    def test_a_host_that_is_not_known_is_never_a_disk_without_one(self):
        cases = {
            'the pool does not answer': lambda: self.pool.update({'tama:exos-host': None}),
            'the state is not known': lambda: self.pool.update({'tama:exos-state': None}),
            'state without a host': lambda: self.pool.update({'tama:exos-state': 'exos=1,keys=1'}),
            'no host ID': lambda: self.pool.update({'tama:exos-host': 'SECRET ?'}),
            'storage has not started': self.backend.unlink,
        }
        for name, cause in cases.items():
            with self.subTest(name):
                self.pool.clear()
                self.backend.write_text('zfs\n')
                self.reload()
                self.assertIsNone(self.host())
                cause()
                self.reload()
                self.assertEqual(self.host(), 'not reported')
                self.assertRegex(self.log, r'\ATAMA_EXOS_HOST_UNKNOWN: [a-z ID]+\n\Z')
                self.assertNotIn('SECRET', self.log)
                # Once is enough.
                self.assertEqual(self.watch(3), '')
                self.assertEqual(self.deliver(self.seed()), (503, {'error': 'seed_not_installed'}))
                self.assertEqual((self.installed.exists(), self.calls), (False, []))
        # It is known again a minute after the pool answers.
        self.backend.write_text('zfs\n')
        self.pool['tama:exos-host'] = 'host-1'
        self.assertEqual(self.watch(1), '')
        self.assertEqual(self.host(), 'host-1')

    def test_ext4_gets_the_seed_so_that_the_refusal_of_its_state_is_seen(self):
        self.backend.write_text('ext4\n')
        self.pool['tama:exos-host'] = None
        self.refuse('unsupported_storage')
        self.assertEqual(self.deliver(self.seed())[0], 200)
        self.assertIsNone(self.host())
        self.assertEqual(self.health()['reason'], 'unsupported_storage')

    def test_an_image_that_keeps_no_state_on_the_data_disk_reports_no_host(self):
        self.list.unlink()
        self.pool['tama:exos-host'] = 'host-2'
        self.reload()
        self.assertEqual(bridge.exos_health()['seed'], {'state': 'absent'})

    def test_the_properties_are_those_of_the_storage_step(self):
        script = (test_bridge.BRIDGE.parent / 'storage.sh').read_text()
        for line in (f'pool={bridge.EXOS_POOL}', f'exos_host_property={bridge.EXOS_HOST_PROPERTY}',
                     f'exos_property={bridge.EXOS_STATE_PROPERTY}'):
            self.assertIn(f'\n{line}\n', script)

    def test_only_such_an_image_gets_the_thread(self):
        for present in (True, False):
            if not present:
                self.list.unlink()
            with mock.patch.object(bridge.threading, 'Thread') as threads, \
                    mock.patch.object(bridge, 'run_or_exit'), contextlib.redirect_stdout(io.StringIO()):
                bridge.main()
            targets = [call.kwargs['target'] for call in threads.call_args_list]
            self.assertEqual(bridge.watch_exos_state in targets, present)


class ExosAccessTests(ExosCase):
    """The list of agent projects on the seed port, over a scripted program on its control
    socket. No exos-incus-access, no Incus and no systemd take part."""
    WAITING = {'state': 'waiting', 'start': 'ab' * 16, 'projects': [], 'skipped': []}
    READY = {'state': 'ready', 'start': 'ab' * 16, 'revision': 12, 'generation': 1,
             'projects': ['agents'], 'skipped': [{'project': 'builds', 'reason': 'unrestricted'}],
             'certificate': {'fingerprint': 'cd' * 32, 'generation': 1, 'not_after': 2113862400000}}
    REASONS = ('state_damaged', 'not_valid', 'entry_removed', 'entry_exchanged', 'listener_conflict',
               'listener_unavailable', 'incus_unavailable', 'no_authority')

    def setUp(self):
        super().setUp()
        self.path = self.root / 'control.sock'
        self.patch('EXOS_ACCESS_SOCKET', str(self.path))
        self.seed = self.root / 'seed.json'
        self.seed.touch()
        self.patch('EXOS_SEED', str(self.seed))
        self.patch('EXOS_STATE_LIST', str(self.root / 'state-list'))
        self.load_state = b'loaded\n'
        self.patch('subprocess', types.SimpleNamespace(**{**vars(subprocess), 'run': self.systemctl}))
        state = mock.patch.dict(bridge.exos_access_state, {'value': {'state': 'unknown'}})
        state.start()
        self.addCleanup(state.stop)
        self.requests = []
        # What the program answers: a status code and an object, bytes, or None for silence.
        self.status = (200, self.WAITING)
        self.answer = (200, self.READY)

    def systemctl(self, command, check, timeout, **_):
        self.assertEqual(command, ['systemctl', 'show', 'exos-incus-access.service',
                                   '-p', 'LoadState', '--value'])
        if isinstance(self.load_state, Exception):
            raise self.load_state
        return types.SimpleNamespace(returncode=0, stdout=self.load_state)

    def program(self):
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(listener.close)
        listener.bind(str(self.path))
        listener.listen(8)
        threading.Thread(target=self.run_program, args=(listener,), daemon=True).start()

    def run_program(self, listener):
        while True:
            try:
                client, _ = listener.accept()
            except OSError:
                return
            with client, contextlib.suppress(OSError):
                client.settimeout(5)
                data = b''
                while b'\r\n\r\n' not in data:
                    data += client.recv(65536)
                head, _, body = data.partition(b'\r\n\r\n')
                line, *headers = head.split(b'\r\n')
                fields = dict(header.lower().split(b': ', 1) for header in headers)
                while len(body) < int(fields.get(b'content-length', 0)):
                    body += client.recv(65536)
                self.requests.append((line, body))
                answer = self.status if line.startswith(b'GET ') else self.answer
                if answer is None:
                    # Until the helper gives up.
                    client.recv(1)
                elif isinstance(answer, bytes):
                    client.sendall(answer)
                else:
                    if line.startswith(b'PUT ') and answer[0] == 200:
                        self.status = answer
                    content = json.dumps(answer[1]).encode()
                    client.sendall(b'HTTP/1.1 %d Any\r\nContent-Length: %d\r\n\r\n' % (
                        answer[0], len(content)) + content)

    @property
    def lists(self):
        return [body for line, body in self.requests if line == b'PUT /list HTTP/1.1']

    def deliver(self, data, head=b'PUT /incus-access HTTP/1.1\r\nHost: guest\r\n'):
        with contextlib.redirect_stdout(io.StringIO()) as log:
            answer = self.request(
                bridge.exos_delivery, head + b'Content-Length: %d\r\n\r\n' % len(data) + data)
        self.log = log.getvalue()
        return answer

    def health(self):
        """The program's part of a health answer that is a healthy one."""
        for event in (bridge.relay_ready, bridge.exos_ready):
            event.set()
            self.addCleanup(event.clear)
        with mock.patch.object(bridge, 'incus_health', lambda: {'protocol_version': 1}), \
                mock.patch.object(bridge, 'guest_identity', lambda: {}):
            code, body = self.request(bridge.health, b'GET /health HTTP/1.1\r\nHost: guest\r\n\r\n')
        self.assertEqual((code, body['protocol_version']), (200, 1))
        self.assertEqual(body['exos']['relay_version'], 1)
        return body['exos']['incus_access']

    def refreshed(self):
        bridge.refresh_exos_access()
        return self.health()

    def test_the_program_gets_the_same_bytes_and_the_mac_its_answer(self):
        self.program()
        # Not a valid list. The helper has to leave that to the program.
        data = b'v1.' + bytes(range(256)) * 60 + b'\r\n\r\n '
        self.assertEqual(self.deliver(data), (200, self.READY))
        self.assertEqual(self.lists, [data])
        self.assertEqual(self.log, 'TAMA_EXOS_ACCESS_ANSWERED: 200\n')
        # In health at once, not a minute later.
        self.assertEqual(self.health(), self.READY)

    def test_a_refusal_of_the_program_is_passed_on(self):
        self.program()
        self.status = (200, self.READY)
        for code, error in ((422, 'wrong_start'), (422, 'old_revision'), (503, 'no_authority')):
            with self.subTest(error):
                self.answer = (code, {'error': error})
                self.assertEqual(self.deliver(b'v1.a.b'), (code, {'error': error}))
                self.assertEqual(self.log, f'TAMA_EXOS_ACCESS_ANSWERED: {code}\n')
                self.assertEqual(self.health(), self.READY)

    def test_only_the_host_can_send_one(self):
        self.program()
        request = b'PUT /incus-access HTTP/1.1\r\nContent-Length: 6\r\n\r\nv1.a.b'
        guests = [self.pair() for _ in range(4)]
        for guest, _ in guests:
            guest.sendall(request)
        # A nested instance, the hypervisor, the guest itself and a wildcard.
        accepted = [(end, (cid, 9)) for (_, end), cid in zip(guests, (3, 0, 1, 0xffffffff))]
        with self.serve(bridge.EXOS_SEED_PORT, bridge.exos_delivery, accepted):
            for guest, _ in guests:
                with contextlib.suppress(ConnectionResetError):
                    self.assertEqual(guest.recv(1), b'')
        self.assertEqual(self.requests, [])
        host, vsock = self.pair()
        host.sendall(request)
        with contextlib.redirect_stdout(io.StringIO()), \
                self.serve(bridge.EXOS_SEED_PORT, bridge.exos_delivery, [(vsock, (2, 9))]):
            self.assertTrue(test_bridge.read_all(host).startswith(b'HTTP/1.1 200'))
        self.assertEqual(self.lists, [b'v1.a.b'])

    def test_a_list_over_the_limit_or_cut_short_reaches_nobody(self):
        self.program()
        head = b'PUT /incus-access HTTP/1.1\r\nContent-Length: %d\r\n\r\n'
        self.assertEqual(self.request(bridge.exos_delivery, head % (bridge.EXOS_ACCESS_LIMIT + 1)),
                         (413, {'error': 'list_too_large'}))
        self.assertEqual(self.request(bridge.exos_delivery, head % 6 + b'v1.a.'), (None, None))
        self.assertEqual(self.requests, [])
        # One of exactly the limit is handed over.
        data = os.urandom(bridge.EXOS_ACCESS_LIMIT)
        self.assertEqual(self.deliver(data)[0], 200)
        self.assertEqual(self.lists, [data])

    def test_every_other_request_is_refused(self):
        self.program()
        for line in (b'GET /incus-access', b'POST /incus-access', b'PUT /incus-access/', b'PUT /list',
                     b'PUT /incus-access?a=1', b'GET /status'):
            with self.subTest(line):
                self.assertEqual(self.deliver(b'v1.a.b', line + b' HTTP/1.1\r\n')[0], 404)
        self.assertEqual(self.requests, [])

    def test_a_program_that_does_not_answer(self):
        self.patch('EXOS_ACCESS_LIST_TIMEOUT', 0.2)
        self.patch('EXOS_ACCESS_STATUS_TIMEOUT', 0.2)
        refused = (503, {'error': 'access_unavailable'})
        # It does not run.
        self.assertEqual(self.deliver(b'v1.a.b'), refused)
        self.assertEqual(self.health(), {'state': 'unavailable'})
        self.program()
        head = b'HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n'
        for answer in (None, b'', b'SECRET\r\n\r\n', head % 6 + b'SECRET', head % 9 + b'{}', head % 2 + b'[]',
                       head % 2 + b'\xff\xff', head % 65537 + b' ' * 65535 + b'{}',
                       head % 60000 + b'[' * 60000):
            with self.subTest(answer and answer[:60]):
                self.answer = self.status = answer
                self.assertEqual(self.deliver(b'v1.a.b'), refused)
                self.assertRegex(
                    self.log, r'\ATAMA_EXOS_ACCESS_NOT_ANSWERED: access_unavailable [A-Za-z]+\n\Z')
                self.assertEqual(self.health(), {'state': 'unavailable'})
        # An answer without a state is no status, and neither is an error.
        for status in ((200, {}), (200, {'state': 7}), (500, self.READY)):
            with self.subTest(status):
                self.status = status
                self.assertEqual(self.refreshed(), {'state': 'unavailable'})

    def test_an_answer_in_small_pieces_has_the_same_limit(self):
        self.patch('EXOS_ACCESS_STATUS_TIMEOUT', 0.5)
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(listener.close)
        listener.bind(str(self.path))
        listener.listen(1)

        def drip():
            with contextlib.suppress(OSError):
                client, _ = listener.accept()
                with client:
                    client.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n')
                    for _ in range(100):
                        client.sendall(b' ')
                        time.sleep(0.1)
        threading.Thread(target=drip, daemon=True).start()
        asked = time.monotonic()
        self.assertEqual(self.refreshed(), {'state': 'unavailable'})
        self.assertLess(time.monotonic() - asked, 5)

    def test_an_image_without_the_program(self):
        # An image without systemd has none either. With and without a seed it is the same.
        for missing in (b'not-found\n', FileNotFoundError('systemctl')):
            self.load_state = missing
            for seeded in (True, False):
                with self.subTest(missing=missing, seeded=seeded):
                    self.seed.touch() if seeded else self.seed.unlink(missing_ok=True)
                    self.assertEqual(self.deliver(b'v1.a.b'), (503, {'error': 'access_absent'}))
                    self.assertEqual(self.health(), {'state': 'absent'})

    def test_a_systemd_that_does_not_answer_is_no_image_without_the_program(self):
        for error in (subprocess.TimeoutExpired('systemctl', 5), subprocess.CalledProcessError(1, 'systemctl')):
            self.load_state = error
            self.assertEqual(self.refreshed(), {'state': 'unavailable'})

    def test_a_guest_without_a_seed_waits(self):
        self.seed.unlink()
        # Nobody has asked yet, and this is not the same.
        self.assertEqual(self.health(), {'state': 'unknown'})
        self.assertEqual(self.refreshed(), {'state': 'waiting'})
        self.assertEqual(self.deliver(b'v1.a.b'), (503, {'error': 'access_unavailable'}))

    def test_each_state_and_reason_of_the_program_is_in_a_healthy_guest(self):
        self.program()
        states = [self.WAITING, self.READY,
                  dict(self.READY, corrected={'at': 1798502400000, 'kind': 'projects'})]
        states += [dict(self.WAITING, state='refused', reason=reason) for reason in self.REASONS]
        for state in states:
            with self.subTest(state):
                self.status = (200, state)
                self.assertEqual(self.refreshed(), state)

    def watch(self, rounds, between=lambda: None):
        waits = []

        def sleep(seconds):
            waits.append(seconds)
            between()
            if len(waits) == rounds:
                raise KeyboardInterrupt
        with contextlib.redirect_stdout(io.StringIO()) as log, self.assertRaises(KeyboardInterrupt):
            bridge.watch_exos_access(sleep)
        self.log = log.getvalue()
        return waits

    def test_the_status_is_read_once_a_minute_and_sooner_while_the_program_starts(self):
        self.assertEqual(self.watch(2), [5, 5])
        self.assertEqual(self.health(), {'state': 'unavailable'})
        self.program()
        self.assertEqual(self.watch(3), [60, 60, 60])
        self.assertEqual(self.requests, [(b'GET /status HTTP/1.1', b'')] * 3)
        self.assertEqual(self.health()['state'], 'waiting')
        # A change that the program makes by itself.
        self.watch(2, lambda: setattr(self, 'status', (200, self.READY)))
        self.assertEqual(self.health(), self.READY)

    def test_a_failing_check_does_not_end_the_thread(self):
        self.program()
        self.status = (200, self.READY)
        self.assertEqual(self.refreshed(), self.READY)
        with mock.patch.object(bridge, 'read_exos_access', side_effect=RuntimeError('SECRET')):
            self.assertEqual(self.watch(2), [5, 5])
        self.assertEqual(self.log, 'TAMA_EXOS_ACCESS_FAILED: RuntimeError\n' * 2)
        # What it said before the failure does not stay.
        self.assertEqual(self.health(), {'state': 'unavailable'})

    def current(self, head=b''):
        return self.request(bridge.exos_delivery, b'GET /incus-access HTTP/1.1\r\nHost: guest\r\n' + head + b'\r\n')

    def test_the_mac_can_ask_for_what_is_true_now(self):
        self.program()
        self.status = (200, self.READY)
        self.assertEqual(self.refreshed(), self.READY)
        self.status = (200, dict(self.WAITING, state='refused', reason='not_valid'))
        self.assertEqual(self.health(), self.READY)
        self.assertEqual(self.current(), self.status)
        self.assertEqual(self.health(), self.status[1])
        # A program that stops answering takes the last report with it.
        self.status = b''
        self.assertEqual(self.current(b'Content-Length: 0\r\n'), (200, {'state': 'unavailable'}))
        self.load_state = b'not-found\n'
        self.assertEqual(self.current(), (200, {'state': 'absent'}))

    def test_an_image_without_the_program_is_asked_once(self):
        self.load_state = b'not-found\n'
        bridge.watch_exos_access(self.fail)
        self.assertEqual(self.health(), {'state': 'absent'})

    def test_an_earlier_status_never_replaces_the_one_after_a_list(self):
        self.program()
        entered, leave = threading.Event(), threading.Event()
        real = bridge.read_exos_access

        def slow():
            status = real()
            entered.set()
            leave.wait(5)
            return status
        with mock.patch.object(bridge, 'read_exos_access', slow):
            check = threading.Thread(target=bridge.refresh_exos_access, daemon=True)
            check.start()
            self.assertTrue(entered.wait(5))
            delivery = threading.Thread(target=bridge.deliver_exos_access, args=(b'v1.a.b',), daemon=True)
            delivery.start()
            delivery.join(0.2)
            self.assertEqual(self.lists, [])
            leave.set()
            for worker in (check, delivery):
                worker.join(5)
        self.assertEqual(self.health(), self.READY)

    def test_the_helper_starts_the_check(self):
        with mock.patch.object(bridge.threading, 'Thread') as threads, \
                mock.patch.object(bridge, 'run_or_exit'), contextlib.redirect_stdout(io.StringIO()):
            bridge.main()
        self.assertIn(bridge.watch_exos_access, [call.kwargs['target'] for call in threads.call_args_list])


# How exOS writes its report, from upmaru/exos.
REPORTS = {path.stem.removeprefix('exos-policy-report-v1-'): path.read_bytes()
           for path in VECTOR.parent.glob('exos-policy-report-v1-*.json')}


class ExosPolicyTests(ExosCase):
    """The baseline on the seed port, in a directory that stands in for the one of the image.
    This account stands in for root, and one of its groups for the group of exOS."""

    def setUp(self):
        super().setUp()
        self.file = self.root / 'exos-policy' / 'baseline.json'
        self.file.parent.mkdir(mode=0o750)
        self.report = self.root / 'exos' / 'policy.json'
        # A new file gets another group by itself if this account has more than one.
        created = self.file.parent.stat().st_gid
        self.group = next((group for group in os.getgroups() if group != created), created)
        self.patch('EXOS_POLICY', str(self.file))
        self.patch('EXOS_POLICY_REPORT', str(self.report))
        self.patch('EXOS_POLICY_OWNER', os.getuid())
        self.patch('grp', types.SimpleNamespace(getgrnam=self.getgrnam))
        self.patch('EXOS_SEED', str(self.root / 'exos-seed' / 'seed.json'))
        self.patch('EXOS_RESTART_PENDING', str(self.root / 'restart-pending'))
        self.patch('EXOS_STATE_LIST', str(self.root / 'state-list'))
        # exOS keeps its process, whatever happens here, so nothing may run a command.
        self.commands = []
        self.patch('subprocess', types.SimpleNamespace(
            **{**vars(subprocess), 'run': lambda command, **_: self.commands.append(command)}))
        self.addCleanup(lambda: self.assertEqual(self.commands, []))

    def getgrnam(self, name):
        self.assertEqual(name, 'exos')
        return types.SimpleNamespace(gr_gid=self.group)

    def baseline(self, revision=1798588800, project='agents'):
        """Bytes that no JSON writer here would make, so nothing can have written them again."""
        return b'{ "revision":%d,\t"namespaces":["%s"], "kind" : "baseline"}\n' % (
            revision, project.encode())

    def exchange(self, data):
        """The status code and the exact bytes of the answer."""
        with contextlib.redirect_stdout(io.StringIO()) as log:
            host, worker = self.handled(bridge.exos_delivery)
            host.sendall(data)
            response = test_bridge.read_all(host)
            worker.join(5)
            self.assertFalse(worker.is_alive())
        self.log = log.getvalue()
        head, _, body = response.partition(b'\r\n\r\n')
        return int(head.split(b' ')[1]), body

    def deliver(self, data, line=b'PUT /policy HTTP/1.1'):
        code, body = self.exchange(
            line + b'\r\nHost: guest\r\nContent-Length: %d\r\n\r\n' % len(data) + data)
        return code, json.loads(body)

    def current(self):
        code, body = self.exchange(b'GET /policy HTTP/1.1\r\nHost: guest\r\n\r\n')
        return code, json.loads(body)

    def state(self, state, data=None, report=None):
        return 200, {'state': state, 'sha256': data and hashlib.sha256(data).hexdigest(),
                     'report': report}

    def write_report(self, data):
        self.report.parent.mkdir(exist_ok=True)
        self.report.write_bytes(data)

    def names(self):
        return sorted(os.listdir(self.file.parent))

    def test_the_paths_and_the_account_are_those_of_exos(self):
        source = test_bridge.BRIDGE.read_text()
        for line in ("EXOS_POLICY = '/var/lib/exos-policy/baseline.json'",
                     "EXOS_POLICY_REPORT = '/run/exos/policy.json'", 'EXOS_POLICY_OWNER = 0',
                     "EXOS_POLICY_GROUP = 'exos'", 'EXOS_POLICY_MODE = 0o640',
                     'EXOS_POLICY_LIMIT = 262144'):
            self.assertIn(line + '\n', source)

    def test_stores_the_exact_bytes_for_root_and_exos_only(self):
        self.assertEqual(self.current(), self.state('missing'))
        data = self.baseline()
        self.assertEqual(self.deliver(data), self.state('installed', data))
        self.assertEqual(self.log, 'TAMA_EXOS_POLICY_STORED\n')
        self.assertEqual(self.file.read_bytes(), data)
        status = self.file.stat()
        self.assertEqual((status.st_uid, status.st_gid, stat.S_IMODE(status.st_mode)),
                         (os.getuid(), self.group, 0o640))
        self.assertEqual(self.names(), ['baseline.json'])
        self.assertEqual(self.current(), self.state('installed', data))
        self.assertEqual(self.log, '')

    def test_the_file_never_has_its_name_before_it_is_complete(self):
        self.deliver(self.baseline())
        data = self.baseline(revision=1798675200)
        real, seen = os.replace, []

        def replace(temporary, path):
            status = os.stat(temporary)
            seen.append((path, status.st_uid, status.st_gid, stat.S_IMODE(status.st_mode)))
            self.assertEqual(Path(temporary).read_bytes(), data)
            self.assertEqual(Path(temporary).parent, self.file.parent)
            self.assertEqual(self.file.read_bytes(), self.baseline())
            real(temporary, path)
        with mock.patch.object(bridge.os, 'replace', replace):
            self.assertEqual(self.deliver(data), self.state('installed', data))
        self.assertEqual(seen, [(str(self.file), os.getuid(), self.group, 0o640)])

    def test_the_same_bytes_leave_the_file_as_it_is(self):
        data = self.baseline()
        self.deliver(data)
        before = self.file.stat()
        for _ in range(2):
            self.assertEqual(self.deliver(data), self.state('installed', data))
            self.assertEqual(self.log, '')
        after = self.file.stat()
        self.assertEqual((before.st_ino, before.st_mtime_ns, before.st_ctime_ns),
                         (after.st_ino, after.st_mtime_ns, after.st_ctime_ns))

    def test_the_same_bytes_in_a_file_that_exos_would_refuse_are_stored_again(self):
        data = self.baseline()
        for mode in (0o660, 0o644, 0o600):
            with self.subTest(oct(mode)):
                self.deliver(data)
                self.file.chmod(mode)
                self.assertEqual(self.deliver(data), self.state('installed', data))
                self.assertEqual(stat.S_IMODE(self.file.stat().st_mode), 0o640)
        # Another owner, and another group.
        for place, name in ((bridge, 'EXOS_POLICY_OWNER'), (self, 'group')):
            with self.subTest(name), mock.patch.object(bridge.os, 'fchown') as owned, \
                    mock.patch.object(place, name, getattr(place, name) + 1):
                self.assertEqual(self.deliver(data)[0], 200)
                self.assertEqual(self.log, 'TAMA_EXOS_POLICY_STORED\n')
                owned.assert_called_once_with(mock.ANY, bridge.EXOS_POLICY_OWNER, self.group)

    def test_a_link_or_a_pipe_in_its_place_is_no_baseline_and_is_replaced(self):
        data = self.baseline()
        other = self.root / 'other.json'
        other.write_bytes(data)
        for make in (lambda: self.file.symlink_to(other), lambda: os.mkfifo(self.file)):
            make()
            self.assertEqual(self.current(), self.state('missing'))
            self.assertEqual(self.deliver(data), self.state('installed', data))
            self.assertTrue(stat.S_ISREG(self.file.lstat().st_mode))
            self.assertEqual(other.read_bytes(), data)
            self.file.unlink()

    def test_the_report_of_exos_is_passed_on_unchanged(self):
        self.assertEqual(set(REPORTS), {
            'active', 'missing', 'missing-with-policy', 'refused', 'refused-host-unknown',
            'refused-unreadable'})
        data = self.baseline()
        digest = hashlib.sha256(data).hexdigest().encode()
        # Also one of a later format, which only the Mac may judge.
        for name, report in {**REPORTS, 'later': b'{"format":"exos-policy-report/2","n":1.50}'}.items():
            with self.subTest(name):
                self.write_report(report)
                self.file.unlink(missing_ok=True)
                self.assertEqual(self.current(), self.state('missing', None, json.loads(report)))
                self.assertEqual(self.deliver(data), self.state('installed', data, json.loads(report)))
                code, body = self.exchange(b'GET /policy HTTP/1.1\r\n\r\n')
                self.assertEqual((code, body), (
                    200, b'{"state":"installed","sha256":"%s","report":%s}' % (digest, report)))

    def test_what_is_no_report_is_left_out_and_not_logged(self):
        data = self.baseline()
        self.deliver(data)
        largest = b'{"SECRET":1}'.ljust(bridge.EXOS_POLICY_REPORT_LIMIT)
        self.write_report(largest)
        self.assertEqual(self.current()[1]['report'], {'SECRET': 1})
        for report in (b'', b'{"SECRET', b'["SECRET"]', b'\xff{}', b'{"SECRET":NaN}', b'[' * 60000,
                       largest + b' '):
            with self.subTest(report[:12]):
                self.write_report(report)
                self.assertEqual(self.current(), self.state('installed', data))
                self.assertRegex(
                    self.log, r'\ATAMA_EXOS_POLICY_REPORT_UNREADABLE: [A-Za-z]+\n\Z')
        # exOS's own account can write there. It must not get at a file of root through this
        # helper, or make it wait.
        secret = self.root / 'secret.json'
        secret.write_bytes(b'{"SECRET":1}')
        for make in (lambda: self.report.symlink_to(secret), lambda: os.mkfifo(self.report),
                     self.report.mkdir):
            if self.report.exists():
                self.report.unlink()
            make()
            self.assertEqual(self.current(), self.state('installed', data))

    def test_it_is_stored_before_the_seed_and_outlives_its_delivery(self):
        """exOS starts with the seed and has to find the baseline then."""
        data = self.baseline()
        self.assertEqual(bridge.read_exos_seed(), None)
        self.assertEqual(self.deliver(data), self.state('installed', data))
        self.assertFalse(Path(bridge.EXOS_SEED).parent.exists())
        self.assertFalse(Path(bridge.EXOS_RESTART_PENDING).exists())

        def restart():
            self.assertEqual(self.file.read_bytes(), data)
        with mock.patch.object(bridge, 'restart_exos', side_effect=restart) as restarted:
            seed = json.loads(VECTOR.read_text())['seed']
            self.assertEqual(self.deliver(json.dumps(seed).encode(), b'PUT /seed HTTP/1.1')[0], 200)
            restarted.assert_called_once_with()
            self.assertEqual(self.deliver(self.baseline(project='builds'))[0], 200)
            restarted.assert_called_once_with()

    def test_an_image_without_the_directory_gets_nothing(self):
        self.file.parent.rmdir()
        self.write_report(REPORTS['active'])
        for present in (None, self.file.parent.touch):
            if present:
                present()
            self.assertEqual(self.current(), self.state('unsupported'))
            self.assertEqual(self.deliver(self.baseline()), self.state('unsupported'))
            self.assertEqual(self.log, '')
        self.file.parent.unlink()
        # Not one that somebody else put there either.
        (self.root / 'elsewhere').mkdir()
        self.file.parent.symlink_to(self.root / 'elsewhere')
        self.assertEqual(self.deliver(self.baseline()), self.state('unsupported'))
        self.assertEqual(os.listdir(self.root / 'elsewhere'), [])

    def test_a_refused_baseline_keeps_the_present_one_and_is_not_logged(self):
        data = self.baseline()
        self.deliver(data)
        for bad in (b'', b'{"SECRET', b'["SECRET"]', b'"SECRET"', b'null', b'{"SECRET":NaN}',
                    b'{"SECRET":-Infinity}', b'\xff\xfe', data.decode().encode('utf-16'),
                    data + data, b'[' * 200000):
            with self.subTest(bad[:12]):
                self.assertEqual(self.deliver(bad), (400, {'error': 'invalid_policy'}))
                self.assertRegex(
                    self.log, r'\ATAMA_EXOS_POLICY_REFUSED: invalid_policy [A-Za-z]+\n\Z')
        self.assertEqual((self.file.read_bytes(), self.names()), (data, ['baseline.json']))

    def test_the_limit_and_a_body_that_ends_early(self):
        head = b'PUT /policy HTTP/1.1\r\nContent-Length: %d\r\n\r\n'
        self.assertEqual(self.request(bridge.exos_delivery, head % (bridge.EXOS_POLICY_LIMIT + 1)),
                         (413, {'error': 'policy_too_large'}))
        data = self.baseline()
        self.assertEqual(self.request(bridge.exos_delivery, head % len(data) + data[:-1]), (None, None))
        self.assertEqual(self.names(), [])
        largest = data.ljust(bridge.EXOS_POLICY_LIMIT)
        self.assertEqual(self.deliver(largest), self.state('installed', largest))
        # One that is too long already is there under a hash that no baseline of the Mac has.
        self.file.write_bytes(largest + b'more')
        code, answer = self.current()
        self.assertEqual((code, answer['state']), (200, 'installed'))
        self.assertNotEqual(answer['sha256'], hashlib.sha256(largest).hexdigest())
        self.assertEqual(self.deliver(largest), self.state('installed', largest))
        self.assertEqual(self.file.read_bytes(), largest)

    def test_every_other_request_is_refused(self):
        data = self.baseline()
        for line in (b'POST /policy', b'DELETE /policy', b'PUT /policy/', b'PUT /policy?a=1',
                     b'PUT /exos/policy', b'GET /policy', b'PUT /baseline.json'):
            with self.subTest(line):
                self.assertEqual(self.request(
                    bridge.exos_delivery,
                    line + b' HTTP/1.1\r\nContent-Length: %d\r\n\r\n' % len(data) + data)[0], 404)
        self.assertEqual(self.names(), [])

    def test_only_the_host_can_send_or_read_one(self):
        data = self.baseline(project='SECRET')
        put = b'PUT /policy HTTP/1.1\r\nContent-Length: %d\r\n\r\n' % len(data) + data
        for request in (put, b'GET /policy HTTP/1.1\r\n\r\n'):
            guests = [self.pair() for _ in range(4)]
            for guest, _ in guests:
                guest.sendall(request)
            # A nested instance, the hypervisor, the guest itself and a wildcard.
            accepted = [(end, (cid, 9)) for (_, end), cid in zip(guests, (3, 0, 1, 0xffffffff))]
            with self.serve(bridge.EXOS_SEED_PORT, bridge.exos_delivery, accepted):
                for guest, _ in guests:
                    with contextlib.suppress(ConnectionResetError):
                        self.assertEqual(guest.recv(1), b'')
            self.assertEqual(self.names(), [])
        host, vsock = self.pair()
        host.sendall(put)
        with contextlib.redirect_stdout(io.StringIO()), \
                self.serve(bridge.EXOS_SEED_PORT, bridge.exos_delivery, [(vsock, (2, 9))]):
            self.assertTrue(test_bridge.read_all(host).startswith(b'HTTP/1.1 200'))
        self.assertEqual(self.file.read_bytes(), data)

    def test_a_write_that_fails_keeps_the_present_one(self):
        first, data = self.baseline(), self.baseline(revision=1798675200)
        self.deliver(first)
        for name in ('fchown', 'fchmod', 'fsync', 'replace'):
            with self.subTest(name), \
                    mock.patch.object(bridge.os, name, side_effect=OSError(errno.ENOSPC, 'SECRET')):
                self.assertEqual(self.deliver(data), (503, {'error': 'policy_not_stored'}))
                self.assertEqual(self.log, 'TAMA_EXOS_POLICY_REFUSED: policy_not_stored OSError\n')
            self.assertEqual((self.file.read_bytes(), self.names()), (first, ['baseline.json']))
        # An image whose exOS has no group. The file is not left to another one.
        with mock.patch.object(bridge.grp, 'getgrnam', side_effect=KeyError('exos')), \
                mock.patch.object(bridge.os, 'fchown') as owned:
            self.assertEqual(self.deliver(data), (503, {'error': 'policy_not_stored'}))
            owned.assert_not_called()
        self.assertEqual(self.file.read_bytes(), first)

    def test_a_directory_that_cannot_be_read_is_not_an_image_without_it(self):
        with mock.patch.object(bridge.os, 'lstat', side_effect=PermissionError('SECRET')):
            self.assertEqual(self.current(), (503, {'error': 'policy_unreadable'}))
            self.assertEqual(self.log, 'TAMA_EXOS_POLICY_REFUSED: policy_unreadable PermissionError\n')
            self.assertEqual(self.deliver(self.baseline()), (503, {'error': 'policy_not_stored'}))
        self.assertEqual(self.names(), [])

    def test_a_helper_killed_at_any_step_leaves_a_whole_baseline(self):
        """Each step is reached in a process of its own, which then ends without cleaning up."""
        first, data = self.baseline(), self.baseline(revision=1798675200)
        steps = {'fchown': first, 'fchmod': first, 'write': first, 'fsync': first,
                 'replace': first, 'answer': data}
        for step, left in steps.items():
            with self.subTest(step):
                self.deliver(first)
                script = f'''
import importlib.util, os, sys, types
spec = importlib.util.spec_from_file_location("bridge", {str(test_bridge.BRIDGE)!r})
b = importlib.util.module_from_spec(spec)
spec.loader.exec_module(b)
b.EXOS_POLICY, b.EXOS_POLICY_REPORT = {str(self.file)!r}, {str(self.report)!r}
b.EXOS_POLICY_OWNER, b.exos_group = os.getuid(), lambda: {self.group}
end = lambda *_: os._exit(7)
real = os.fdopen
class Half:
    def __init__(self, *arguments): self.stream = real(*arguments)
    def __enter__(self): return self
    def __exit__(self, *_): self.stream.close()
    def fileno(self): return self.stream.fileno()
    def write(self, data):
        self.stream.write(data[:9])
        self.stream.flush()
        end()
if {step!r} == "write": b.os.fdopen = Half
elif {step!r} == "answer": b.describe_exos_policy = end
else: setattr(b.os, {step!r}, end)
b.install_exos_policy(sys.stdin.buffer.read())
'''
                self.assertEqual(subprocess.run([sys.executable, '-c', script], input=data,
                                                timeout=10, stdout=subprocess.DEVNULL).returncode, 7)
                self.assertEqual(self.file.read_bytes(), left)
                self.assertEqual(self.current(), self.state('installed', left))
                self.assertEqual(len(self.names()), 1 if step == 'answer' else 2)
                # The next helper removes what the write left behind, and nothing else.
                bridge.load_exos_policy()
                self.assertEqual(self.names(), ['baseline.json'])
                self.assertEqual(self.deliver(data), self.state('installed', data))

    def test_nothing_in_the_directory_can_stop_the_helper(self):
        (self.file.parent / '.baseline-directory').mkdir()
        with mock.patch.object(bridge.threading, 'Thread'), \
                mock.patch.object(bridge, 'run_or_exit') as health, \
                contextlib.redirect_stdout(io.StringIO()) as log:
            bridge.main()
        health.assert_called_once_with(8444, bridge.health)
        self.assertRegex(log.getvalue(), r'\ATAMA_EXOS_POLICY_FAILED: [A-Za-z]+\n\Z')

    def test_health_is_the_same_byte_for_byte(self):
        for event in (bridge.relay_ready, bridge.exos_ready):
            event.set()
            self.addCleanup(event.clear)
        self.patch('incus_health', lambda: {'protocol_version': 1})
        self.patch('guest_identity', lambda: {'guest_contract': 1})

        def health():
            host, worker = self.handled(bridge.health)
            host.sendall(b'GET /health HTTP/1.1\r\nHost: guest\r\n\r\n')
            return test_bridge.read_all(host)
        before = health()
        self.assertTrue(before.startswith(b'HTTP/1.1 200'))
        self.write_report(REPORTS['refused'])
        self.assertEqual(self.deliver(self.baseline())[1]['report'], json.loads(REPORTS['refused']))
        self.assertEqual(health(), before)
        shutil.rmtree(self.file.parent)
        self.assertEqual(health(), before)

    def test_two_deliveries_at_once_leave_one_whole_file(self):
        bodies = [self.baseline(revision=number) for number in range(1, 9)]
        with contextlib.redirect_stdout(io.StringIO()):
            workers = [threading.Thread(target=bridge.install_exos_policy, args=(body,))
                       for body in bodies]
            for worker in workers:
                worker.start()
            for worker in workers:
                worker.join(5)
        self.assertIn(self.file.read_bytes(), bodies)
        self.assertEqual(self.names(), ['baseline.json'])



if __name__ == '__main__':
    unittest.main()
