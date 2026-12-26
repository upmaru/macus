"""The guest helper's exOS side: relay, health, inventory and the seed's gateway keys.

exos-router does not exist yet. A plain Unix socket stands in for it, and socket pairs stand
in for vsock, so nothing here is evidence about a real router or a guest.
"""
import base64
import contextlib
import copy
import errno
import http.server
import io
import json
from pathlib import Path
import socket
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

import test_bridge

bridge = test_bridge.bridge
VECTOR = Path(__file__).resolve().parents[2] / 'server/test/fixtures/gateway-assertion-v1.json'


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
        with mock.patch.dict(bridge.exos_seed_state, {'value': 'absent'}):
            code, body = self.health()
        self.assertEqual(code, 200)
        self.assertEqual(body.pop('exos'), {'relay_version': 1, 'router': 'unavailable',
                                            'gateway_keys': 'absent'})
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
b.EXOS_SEED_RECORD = "/nonexistent/record"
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
        for port in (bridge.EXOS_RELAY_PORT, bridge.INVENTORY_PORT, 8444):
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


class ExosSeedTests(ExosCase):
    def setUp(self):
        super().setUp()
        self.record = self.root / 'record.json'
        self.installed = self.root / 'exos-seed' / 'seed.json'
        self.patch('EXOS_SEED_RECORD', str(self.record))
        self.patch('EXOS_SEED', str(self.installed))
        state = mock.patch.dict(bridge.exos_seed_state, {'value': 'absent'})
        state.start()
        self.addCleanup(state.stop)
        # The seed of the vector exOS and Macus share, with its public test key.
        self.seed = json.loads(VECTOR.read_text())['seed']

    def install(self, record):
        if record is not None:
            self.record.write_bytes(record if isinstance(record, bytes)
                                    else json.dumps(record).encode())
        with contextlib.redirect_stdout(io.StringIO()) as log:
            bridge.install_exos_seed()
        return bridge.exos_health()['gateway_keys'], log.getvalue()

    def test_installs_the_shared_seed_for_root_only(self):
        self.assertEqual(self.install(self.seed), ('installed', ''))
        self.assertEqual(json.loads(self.installed.read_text()), self.seed)
        self.assertEqual(stat.S_IMODE(self.installed.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(self.installed.parent.stat().st_mode), 0o700)
        self.assertEqual([path.name for path in self.installed.parent.iterdir()], ['seed.json'])

    def test_installs_two_keys_during_a_rotation(self):
        keys = self.seed['gateways'][0]['keys']
        keys.append(dict(keys[0], key_id='next', not_before=1, not_after=2))
        self.assertEqual(self.install(self.seed)[0], 'installed')
        self.assertEqual(json.loads(self.installed.read_text()), self.seed)

    def test_an_older_seed_installs_nothing(self):
        self.assertEqual(self.install(None), ('absent', ''))
        self.assertFalse(self.installed.parent.exists())

    def test_a_malformed_record_installs_nothing_and_is_not_logged(self):
        def changed(change):
            seed = copy.deepcopy(self.seed)
            change(seed, seed['gateways'][0], seed['gateways'][0]['keys'][0])
            return seed
        key = self.seed['gateways'][0]['keys'][0]['public_key']
        records = {
            'empty': b'', 'not json': b'{"SECRET', 'not utf-8': b'\xff\xfe\xfd', 'list': [],
            'deep': b'[' * 60000, 'large': b' ' * 70000 + json.dumps(self.seed).encode(),
            'version': changed(lambda s, g, k: s.update(version=2)),
            'boolean version': changed(lambda s, g, k: s.update(version=True)),
            'host': changed(lambda s, g, k: s.update(host_id='SECRET host')),
            'domain': changed(lambda s, g, k: s.update(domain='SECRET.internal')),
            'trailing newline': changed(lambda s, g, k: s.update(domain='macus.internal\n')),
            'targets': changed(lambda s, g, k: s.update(targets=[])),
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
        }
        # Well encoded, but the size of a private seed, of a private key, or off by one.
        for size in (32, 4032, 1951, 1953):
            encoded = base64.urlsafe_b64encode(bytes(size)).rstrip(b'=').decode()
            records[f'{size} bytes'] = changed(lambda s, g, k: k.update(public_key=encoded))
        for name, record in records.items():
            with self.subTest(name):
                state, log = self.install(record)
                self.assertEqual(state, 'invalid')
                self.assertRegex(log, r'\ATAMA_EXOS_SEED_INVALID: [A-Za-z]+\n\Z')
                self.assertFalse(self.installed.parent.exists())

    def test_a_failed_write_is_reported_and_leaves_no_partial_file(self):
        with mock.patch.object(bridge.os, 'replace', side_effect=OSError(errno.ENOSPC, 'full')):
            self.assertEqual(self.install(self.seed), ('failed', 'TAMA_EXOS_SEED_FAILED: OSError\n'))
        self.assertEqual(list(self.installed.parent.iterdir()), [])

    def test_no_record_can_stop_the_helper(self):
        """`main` starts its listeners whatever the record holds."""
        for record in (None, b'\xff', self.seed):
            with self.subTest(record=type(record)), \
                    mock.patch.object(bridge.threading, 'Thread') as threads, \
                    mock.patch.object(bridge, 'run_or_exit') as health, \
                    contextlib.redirect_stdout(io.StringIO()):
                if record is not None:
                    self.install(record)
                bridge.main()
                health.assert_called_once_with(8444, bridge.health)
                served = {call.kwargs['args'][0] for call in threads.call_args_list
                          if 'args' in call.kwargs}
                self.assertEqual(served, {8443, 8445, 8446, 8448})


if __name__ == '__main__':
    unittest.main()
