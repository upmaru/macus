"""Listener regressions run without vsock or a guest VM."""
import errno
import importlib.util
import json
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock

BRIDGE = Path(__file__).resolve().parents[1] / 'guest' / 'bridge.py'
spec = importlib.util.spec_from_file_location('bridge', BRIDGE)
bridge = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bridge)


class BridgeTests(unittest.TestCase):
    def test_transient_accept_errors_retry_but_fatal_errors_propagate(self):
        listener = mock.MagicMock()
        listener.__enter__.return_value = listener
        listener.accept.side_effect = [OSError(errno.EINTR, 'interrupted'),
                                       OSError(errno.EMFILE, 'busy'),
                                       OSError(errno.EINVAL, 'fatal')]
        ready = bridge.threading.Event()
        with mock.patch.object(bridge.socket, 'AF_VSOCK', 40, create=True), \
                mock.patch.object(bridge.socket, 'VMADDR_CID_ANY', -1, create=True), \
                mock.patch.object(bridge.socket, 'socket', return_value=listener), \
                mock.patch.object(bridge.time, 'sleep') as sleep:
            with self.assertRaises(OSError):
                bridge.serve(8443, lambda _: None, ready)
        self.assertEqual(listener.accept.call_count, 3)
        sleep.assert_called_once_with(0.1)
        self.assertFalse(ready.is_set())

    def test_health_waits_for_both_relay_listeners_and_advertises_them(self):
        client = mock.Mock()
        client.recv.return_value = b'GET /health HTTP/1.1\r\n\r\n'
        bridge.relay_ready.clear()
        bridge.exos_ready.clear()
        try:
            with mock.patch.object(bridge, 'incus_health',
                                   side_effect=lambda: {'protocol_version': 1}) as probe, \
                    mock.patch.object(bridge, 'guest_identity',
                                      return_value={'guest_contract': 1}), \
                    mock.patch.object(bridge, 'exos_health', return_value={'relay_version': 1}):
                for ready, other in ((bridge.relay_ready, bridge.exos_ready),
                                     (bridge.exos_ready, bridge.relay_ready)):
                    other.clear()
                    ready.set()
                    bridge.health(client)
                    self.assertTrue(client.sendall.call_args.args[0].startswith(b'HTTP/1.1 503'))
                probe.assert_not_called()
                bridge.relay_ready.set()
                bridge.health(client)
                response = client.sendall.call_args.args[0]
                self.assertTrue(response.startswith(b'HTTP/1.1 200'))
                body = json.loads(response.split(b'\r\n\r\n', 1)[1])
                self.assertEqual(body, {'protocol_version': 1, 'flow_relay_version': 1,
                                        'guest_contract': 1, 'exos': {'relay_version': 1}})
        finally:
            bridge.relay_ready.clear()
            bridge.exos_ready.clear()

    def test_health_merges_identity_only_when_ready(self):
        client = mock.Mock()
        client.recv.return_value = b'GET /health HTTP/1.1\r\n\r\n'
        bridge.relay_ready.set()
        bridge.exos_ready.set()
        try:
            with mock.patch.object(bridge, 'incus_health', side_effect=RuntimeError('not ready')), \
                    mock.patch.object(bridge, 'guest_identity') as identity:
                bridge.health(client)
            self.assertTrue(client.sendall.call_args.args[0].startswith(b'HTTP/1.1 503'))
            identity.assert_not_called()
        finally:
            bridge.relay_ready.clear()
            bridge.exos_ready.clear()

    def test_flow_relay_uses_the_incus_relay_port(self):
        self.assertEqual(bridge.RELAY_PORT, 8443)

    def test_fatal_listener_exits_even_with_blocked_worker(self):
        # A real subprocess catches executor context-manager shutdown deadlocks.
        script = f'''
import importlib.util, errno, threading
from unittest import mock
spec = importlib.util.spec_from_file_location("bridge", {str(BRIDGE)!r})
b = importlib.util.module_from_spec(spec)
spec.loader.exec_module(b)
blocked = threading.Event()
entered = threading.Event()
client = mock.MagicMock()
listener = mock.MagicMock()
listener.__enter__.return_value = listener
def handler(_):
    entered.set()
    blocked.wait()
def accept():
    if not entered.is_set():
        # Submit exactly one indefinitely blocked stream.
        listener.accept.side_effect = fatal
        return client, (2, 123)
def fatal():
    assert entered.wait(2)
    raise OSError(errno.EINVAL, "permanent accept failure")
listener.accept.side_effect = accept
with mock.patch.object(b.socket, "AF_VSOCK", 40, create=True), mock.patch.object(b.socket, "VMADDR_CID_ANY", -1, create=True), mock.patch.object(b.socket, "socket", return_value=listener):
    b.run_or_exit(8443, handler)
'''
        result = subprocess.run([sys.executable, '-c', script], capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 1, result.stderr.decode())
        self.assertIn(b'permanent accept failure', result.stderr)

    def test_bind_failure_exits_process(self):
        script = f'''
import importlib.util
spec = importlib.util.spec_from_file_location("bridge", {str(BRIDGE)!r})
b = importlib.util.module_from_spec(spec)
spec.loader.exec_module(b)
def fail(*_):
    raise OSError("bind failure")
b.serve = fail
b.run_or_exit(8444, b.health)
'''
        result = subprocess.run([sys.executable, '-c', script], capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 1)
        self.assertIn(b'bind failure', result.stderr)



class HostPeer:
    """Stands in for the Macus host relay on the vsock side of a flow connection."""

    def __init__(self, sock):
        self.sock = sock
        self.sock.settimeout(5)
        self.buffer = b''

    def send(self, kind, payload=b''):
        self.sock.sendall(bridge.frame(kind, payload))

    def credit(self, count):
        self.send(bridge.CREDIT, struct.pack('>I', count))

    def read_frame(self):
        while len(self.buffer) < 5:
            chunk = self.sock.recv(65536)
            if not chunk:
                return None
            self.buffer += chunk
        kind, length = bridge.HEADER.unpack(self.buffer[:5])
        while len(self.buffer) < 5 + length:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise AssertionError('closed inside a frame')
            self.buffer += chunk
        payload = self.buffer[5:5 + length]
        self.buffer = self.buffer[5 + length:]
        return kind, payload


def read_all(sock):
    data = bytearray()
    while True:
        chunk = sock.recv(65536)
        if not chunk:
            return bytes(data)
        data.extend(chunk)


class PortRelayTests(unittest.TestCase):
    def test_dedicated_listener_only_dispatches_the_host_cid(self):
        listener = mock.MagicMock()
        listener.__enter__.return_value = listener
        unrelated, host = mock.Mock(), mock.Mock()
        listener.accept.side_effect = [(unrelated, (3, 8000)), (host, (2, 8000)),
                                       OSError(errno.EINVAL, 'fatal')]
        with mock.patch.object(bridge.socket, 'AF_VSOCK', 40, create=True), \
                mock.patch.object(bridge.socket, 'VMADDR_CID_ANY', -1, create=True), \
                mock.patch.object(bridge.socket, 'socket', return_value=listener), \
                mock.patch.object(bridge.concurrent.futures, 'ThreadPoolExecutor') as workers:
            with self.assertRaises(OSError):
                bridge.serve(bridge.PORT_RELAY_PORT, bridge.port_relay)
        listener.bind.assert_called_once_with((-1, 8445))
        unrelated.close.assert_called_once_with()
        dispatch, client = workers.return_value.submit.call_args.args
        self.assertTrue(callable(dispatch))
        self.assertIs(client, host)
        workers.return_value.submit.assert_called_once()

    def test_ipv4_loopback_relay_acknowledges_then_preserves_binary_and_half_close(self):
        host, vsock = socket.socketpair()
        self.addCleanup(host.close)
        self.addCleanup(vsock.close)
        host.settimeout(5)
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
            listener.bind(('127.0.0.1', 0))
            listener.listen(1)
            listener.settimeout(5)
            worker = threading.Thread(target=bridge.port_relay, args=(vsock,), daemon=True)
            worker.start()
            request = b'client\0bytes'
            frames = bridge.frame(bridge.DATA, request) + bridge.frame(bridge.END)
            host.sendall(bridge.PORT_RELAY_REQUEST.pack(listener.getsockname()[1]) + frames)
            self.assertEqual(host.recv(1), b'\0')
            peer = HostPeer(host)
            local, address = listener.accept()
            with local:
                local.settimeout(5)
                self.assertEqual(address[0], '127.0.0.1')
                self.assertEqual(read_all(local), request)
                response = b'guest\0bytes'
                local.sendall(response)
                local.shutdown(socket.SHUT_WR)
                received = bytearray()
                while True:
                    kind, payload = peer.read_frame()
                    if kind == bridge.END:
                        break
                    if kind == bridge.DATA:
                        received.extend(payload)
                        peer.credit(len(payload))
                self.assertEqual(received, response)
            host.shutdown(socket.SHUT_WR)
            worker.join(5)
            self.assertFalse(worker.is_alive())

    def test_probe_acknowledges_without_dialing_and_partial_port_is_refused(self):
        for chunks, expected in (([b'\0', b'\0'], b'\0'), ([b'\x12', b''], None)):
            with self.subTest(chunks=chunks, expected=expected):
                client = mock.Mock()
                client.recv.side_effect = chunks
                with mock.patch.object(bridge.socket, 'socket') as dial:
                    bridge.port_relay(client)
                dial.assert_not_called()
                if expected is None:
                    client.sendall.assert_not_called()
                else:
                    client.sendall.assert_called_once_with(expected)
                self.assertEqual([call.args for call in client.recv.call_args_list], [(2,), (1,)])

    def test_refused_numeric_loopback_target_does_not_acknowledge(self):
        client = mock.Mock()
        client.recv.side_effect = [b'\xff', b'\xff']
        with mock.patch.object(bridge.socket, 'socket') as dial:
            dial.return_value.__enter__.return_value.connect.side_effect = ConnectionRefusedError
            with self.assertRaises(ConnectionRefusedError):
                bridge.port_relay(client)
            dial.assert_called_once_with(socket.AF_INET, socket.SOCK_STREAM)
            dial.return_value.__enter__.return_value.connect.assert_called_once_with(('127.0.0.1', 65535))
        client.sendall.assert_not_called()


class FlowRelayTests(unittest.TestCase):
    def setUp(self):
        self.host, vsock = socket.socketpair()
        self.incus_peer, incus = socket.socketpair()
        self.incus_peer.settimeout(5)
        self.connection = bridge.FlowConnection(vsock, incus)
        self.thread = threading.Thread(target=self.connection.run, daemon=True)
        self.peer = HostPeer(self.host)
        self.addCleanup(self.cleanup)

    def cleanup(self):
        self.connection.abort()
        if self.thread.is_alive():
            self.thread.join(5)
        for sock in (self.host, self.incus_peer, self.connection.vsock, self.connection.incus):
            sock.close()

    def frames_until_end(self):
        data, credits = bytearray(), 0
        while True:
            item = self.peer.read_frame()
            self.assertIsNotNone(item, 'closed before end of stream')
            kind, payload = item
            if kind == bridge.DATA:
                data.extend(payload)
                self.peer.credit(len(payload))
            elif kind == bridge.CREDIT:
                credits += struct.unpack('>I', payload)[0]
            elif kind == bridge.END:
                return bytes(data), credits

    def test_relays_binary_and_half_close_both_ways(self):
        self.thread.start()
        request = bytes([0, 255, 128, 10, 13, 0, 42])
        self.peer.send(bridge.DATA, request)
        self.peer.send(bridge.END)
        self.assertEqual(read_all(self.incus_peer), request)
        response = b'response-after-host-half-close'
        self.incus_peer.sendall(response)
        self.incus_peer.shutdown(socket.SHUT_WR)
        data, _ = self.frames_until_end()
        self.assertEqual(data, response)
        self.host.shutdown(socket.SHUT_RDWR)
        self.thread.join(5)
        self.assertFalse(self.thread.is_alive())
        self.assertFalse(self.connection.aborted)

    def test_credit_follows_delivery_to_incus(self):
        self.thread.start()
        self.peer.send(bridge.DATA, b'x' * 100)
        self.assertEqual(self.incus_peer.recv(100), b'x' * 100)
        kind, payload = self.peer.read_frame()
        self.assertEqual((kind, struct.unpack('>I', payload)[0]), (bridge.CREDIT, 100))

    def test_guest_never_exceeds_the_window_without_credit(self):
        self.thread.start()
        payload = bytes(range(256)) * (3 * bridge.WINDOW // 256)
        writer = threading.Thread(target=lambda: (self.incus_peer.sendall(payload),
                                                  self.incus_peer.shutdown(socket.SHUT_WR)))
        writer.start()
        received = bytearray()
        while len(received) < bridge.WINDOW:
            kind, chunk = self.peer.read_frame()
            self.assertEqual(kind, bridge.DATA)
            received.extend(chunk)
        self.assertEqual(len(received), bridge.WINDOW)
        self.host.settimeout(0.3)
        with self.assertRaises(socket.timeout):
            self.peer.read_frame()
        self.host.settimeout(5)
        self.peer.credit(bridge.WINDOW)
        rest, _ = self.frames_until_end()
        self.assertEqual(bytes(received) + rest, payload)
        writer.join(5)

    def test_window_violation_aborts(self):
        self.incus_peer.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        self.thread.start()
        for _ in range(bridge.WINDOW // bridge.MAX_PAYLOAD):
            self.peer.send(bridge.DATA, b'a' * bridge.MAX_PAYLOAD)
        self.peer.send(bridge.DATA, b'b')
        self.thread.join(5)
        self.assertTrue(self.connection.aborted)

    def test_protocol_violations_abort(self):
        for bad in (bridge.frame(bridge.END) + bridge.frame(bridge.DATA, b'late'),
                    bridge.frame(9),
                    bridge.frame(bridge.CREDIT, struct.pack('>I', 1)),
                    bridge.HEADER.pack(bridge.DATA, bridge.MAX_PAYLOAD + 1)):
            with self.subTest(bad=bad[:5]):
                host, vsock = socket.socketpair()
                incus_peer, incus = socket.socketpair()
                connection = bridge.FlowConnection(vsock, incus)
                thread = threading.Thread(target=connection.run, daemon=True)
                thread.start()
                host.sendall(bad)
                thread.join(5)
                self.assertFalse(thread.is_alive())
                self.assertTrue(connection.aborted)
                for sock in (host, incus_peer, vsock, incus):
                    sock.close()

    def test_host_close_right_after_guest_end_keeps_queued_bytes(self):
        """The host may close as soon as it reads our END; that close is normal."""
        host_closed = threading.Event()

        class SlowEndVsock:
            def __init__(self, sock):
                self.sock = sock

            def __getattr__(self, name):
                return getattr(self.sock, name)

            def sendall(self, data):
                self.sock.sendall(data)
                if data == bridge.frame(bridge.END):
                    # Widen the window between delivering END and recording it.
                    host_closed.wait(5)
                    threading.Event().wait(0.2)

        self.connection.vsock = SlowEndVsock(self.connection.vsock)
        self.incus_peer.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        self.connection.incus.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
        self.thread.start()
        payload = bytes(range(256)) * (bridge.WINDOW // 256)
        for offset in range(0, len(payload), bridge.MAX_PAYLOAD):
            self.peer.send(bridge.DATA, payload[offset:offset + bridge.MAX_PAYLOAD])
        self.peer.send(bridge.END)
        # Incus finished writing but has not read the queued request yet.
        self.incus_peer.shutdown(socket.SHUT_WR)
        data, _ = self.frames_until_end()
        self.assertEqual(data, b'')
        self.host.shutdown(socket.SHUT_RDWR)
        host_closed.set()
        self.assertEqual(read_all(self.incus_peer), payload)
        self.thread.join(5)
        self.assertFalse(self.thread.is_alive())
        self.assertFalse(self.connection.aborted)

    def test_host_close_before_end_aborts_incus_stream(self):
        self.thread.start()
        self.peer.send(bridge.DATA, b'partial')
        self.assertEqual(self.incus_peer.recv(7), b'partial')
        self.host.shutdown(socket.SHUT_RDWR)
        self.thread.join(5)
        self.assertTrue(self.connection.aborted)
        self.assertEqual(read_all(self.incus_peer), b'')


REVISION = 'ab' * 32


class GuestIdentityTests(unittest.TestCase):
    """Identity fields read from fixture files; nothing here touches a guest."""

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        root = Path(self.temporary.name)
        self.record = root / 'macus-guest'
        self.identity = root / 'tama-storage'
        self.identity.mkdir()
        self.backend = root / 'tama-storage-backend'
        patches = [mock.patch.object(bridge, 'GUEST_RECORD', str(self.record)),
                   mock.patch.object(bridge, 'STORAGE_IDENTITY', str(self.identity)),
                   mock.patch.object(bridge, 'STORAGE_BACKEND', str(self.backend)),
                   mock.patch.dict(bridge.package_cache, {'value': None})]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)
        self.addCleanup(self.temporary.cleanup)

    def write_storage(self, backend, **files):
        self.backend.write_text(backend + '\n')
        for name, value in files.items():
            (self.identity / name.replace('_', '-')).write_text(value + '\n')

    def test_ready_zfs_guest_reports_full_identity(self):
        self.record.write_text(f'format=1\npayload_revision={REVISION}\nappliance_id=alpine-3.24.2-lts-1\n')
        self.write_storage('zfs', pool_guid='1234567890123456789', layout='zfs-v1', phase='ready')
        bridge.package_cache['value'] = '7.0.1-r2'
        self.assertEqual(bridge.guest_identity(), {
            'guest_contract': 1,
            'payload_revision': REVISION,
            'appliance_id': 'alpine-3.24.2-lts-1',
            'incus_package': '7.0.1-r2',
            'storage': {'backend': 'zfs', 'pool_guid': '1234567890123456789',
                        'layout': 'zfs-v1', 'phase': 'ready'},
        })

    def test_ext4_guest_reports_backend_only(self):
        self.write_storage('ext4', pool_guid='123')
        self.assertEqual(bridge.guest_identity()['storage'], {'backend': 'ext4'})

    def test_unready_pool_reports_only_what_is_recorded(self):
        self.write_storage('zfs', phase='preseed-pending')
        identity = bridge.guest_identity()
        self.assertEqual(identity['storage'], {'backend': 'zfs', 'phase': 'preseed-pending'})
        self.assertNotIn('incus_package', identity)

    def test_unexpected_values_are_unknown_not_guessed(self):
        self.record.write_text('format=1\npayload_revision=nothex\nappliance_id=../x\n')
        self.write_storage('zfs', pool_guid='12ab', layout='ZFS V1', phase='ready')
        identity = bridge.guest_identity()
        self.assertEqual(identity, {'guest_contract': 1,
                                    'storage': {'backend': 'zfs', 'phase': 'ready'}})

    def test_missing_or_foreign_record_and_backend_are_omitted(self):
        self.assertEqual(bridge.guest_identity(), {'guest_contract': 1})
        self.record.write_text(f'format=2\npayload_revision={REVISION}\n')
        self.backend.write_text('btrfs\n')
        self.assertEqual(bridge.guest_identity(), {'guest_contract': 1})

    def test_record_without_appliance_reports_payload_only(self):
        self.record.write_text(f'format=1\npayload_revision={REVISION}\n')
        self.assertEqual(bridge.guest_record(), {'payload_revision': REVISION})


class IncusPackageTests(unittest.TestCase):
    def run_listing(self, stdout):
        result = subprocess.CompletedProcess(['apk'], 0, stdout=stdout, stderr='')
        with mock.patch.object(bridge.subprocess, 'run', return_value=result) as run:
            value = bridge.read_incus_package()
        run.assert_called_once()
        self.assertEqual(run.call_args.args[0], ['apk', 'info', '-v'])
        return value

    def test_reads_the_full_package_version_with_release(self):
        listing = 'incus-client-7.0.1-r2\nincus-7.0.1-r2\nincus-openrc-7.0.1-r2\nincus-vm-7.0.1-r2\n'
        self.assertEqual(self.run_listing(listing), '7.0.1-r2')

    def test_missing_ambiguous_or_suffixless_versions_are_unknown(self):
        self.assertIsNone(self.run_listing('incus-client-7.0.1-r2\n'))
        self.assertIsNone(self.run_listing('incus-7.0.1\n'))
        self.assertIsNone(self.run_listing('incus-7.0.1-r2\nincus-7.0.2-r0\n'))

    def test_apk_failure_is_unknown(self):
        with mock.patch.object(bridge.subprocess, 'run',
                               side_effect=subprocess.TimeoutExpired('apk', 30)):
            self.assertIsNone(bridge.read_incus_package())
        with mock.patch.object(bridge.subprocess, 'run', side_effect=FileNotFoundError('apk')):
            self.assertIsNone(bridge.read_incus_package())

    def test_watch_retries_until_found_then_caches(self):
        sleeps = []
        with mock.patch.dict(bridge.package_cache, {'value': None}), \
                mock.patch.object(bridge, 'read_incus_package',
                                  side_effect=[None, None, '7.0.1-r2']) as read:
            bridge.watch_incus_package(sleep=sleeps.append)
            self.assertEqual(bridge.installed_incus_package(), '7.0.1-r2')
        self.assertEqual(read.call_count, 3)
        self.assertEqual(sleeps, [bridge.PACKAGE_RETRY_SECONDS] * 2)

    def test_health_never_runs_apk(self):
        with mock.patch.dict(bridge.package_cache, {'value': None}), \
                mock.patch.object(bridge.subprocess, 'run') as run:
            self.assertIsNone(bridge.installed_incus_package())
        run.assert_not_called()


if __name__ == '__main__':
    unittest.main()
