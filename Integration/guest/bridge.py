#!/usr/bin/python3
"""Host-CID-only vsock streams; no workload API translation or command endpoint."""
import collections
import concurrent.futures
import http.client
import json
import os
import errno
import re
import struct
import subprocess
import time
import traceback
import socket
import threading

INCUS_SOCKET = '/var/lib/incus/unix.socket'
relay_ready = threading.Event()

# Incus relay on vsock port 8443, always flow-controlled. Virtualization.framework
# services every vsock connection on one serial queue that blocks writing into a full
# host descriptor, so the host must always drain each connection. Credit bounds what either side may have in
# flight: a sender has at most WINDOW unacknowledged payload bytes, and a receiver grants
# credit only after writing bytes to its local peer.
RELAY_PORT = 8443
PORT_RELAY_PORT = 8445
PORT_RELAY_TIMEOUT = 2
PORT_RELAY_REQUEST = struct.Struct('>H')
PORT_RELAY_ACK = b'\0'
FLOW_VERSION = 1
WINDOW = 262144
MAX_PAYLOAD = 65536
CREDIT_THRESHOLD = WINDOW // 4
DATA, CREDIT, END = 1, 2, 3
HEADER = struct.Struct('>BI')


# Raised only when a host can no longer serve an older guest. 1 covers the flow relay.
GUEST_CONTRACT = 1
# Written by the seed: payload revision and appliance ID cannot live in the payload itself.
GUEST_RECORD = '/etc/macus-guest'
STORAGE_IDENTITY = '/etc/tama-storage'
STORAGE_BACKEND = '/run/tama-storage-backend'
PACKAGE_RETRY_SECONDS = 60
REVISION = re.compile(r'[0-9a-f]{64}')
APPLIANCE_ID = re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]{0,127}')
# APK versions always end in a package release; anything else is reported as unknown.
APK_VERSION = re.compile(r'[0-9][0-9A-Za-z._]*-r[0-9]+')
POOL_GUID = re.compile(r'[0-9]{1,20}')
TOKEN = re.compile(r'[a-z0-9][a-z0-9-]{0,31}')
package_lock = threading.Lock()
package_cache = {'value': None}


def host_peer(peer):
    return peer[0] == 2


def read_token(path, pattern):
    """A single validated line, or None when absent, unreadable or unexpected."""
    try:
        with open(path, encoding='ascii') as stream:
            value = stream.read(4096).strip()
    except (OSError, ValueError):
        return None
    return value if pattern.fullmatch(value) else None


def guest_record():
    try:
        with open(GUEST_RECORD, encoding='ascii') as stream:
            lines = stream.read(4096).splitlines()
    except (OSError, ValueError):
        return {}
    if not lines or lines[0] != 'format=1':
        return {}
    fields = dict(line.split('=', 1) for line in lines[1:] if '=' in line)
    result = {}
    if REVISION.fullmatch(fields.get('payload_revision', '')):
        result['payload_revision'] = fields['payload_revision']
    if APPLIANCE_ID.fullmatch(fields.get('appliance_id', '')):
        result['appliance_id'] = fields['appliance_id']
    return result


# exOS: the Nix store directory of the Incus client on the system path names its version.
NIX_INCUS = re.compile(r'[0-9a-df-np-sv-z]{32}-incus(?:-lts)?(?:-client)?-([0-9][0-9A-Za-z._+-]*)')
NIX_INCUS_CLIENT = '/run/current-system/sw/bin/incus'


def read_nix_incus_package(client=NIX_INCUS_CLIENT):
    """The Incus version of an exOS system, e.g. 7.0.2-unstable-2026-11-27, or None."""
    try:
        store_dir = os.path.realpath(client).split('/')
    except (OSError, ValueError):
        return None
    if len(store_dir) < 4 or store_dir[1:3] != ['nix', 'store']:
        return None
    match = NIX_INCUS.fullmatch(store_dir[3])
    return match.group(1) if match else None


def read_incus_package():
    """The full installed `incus` package version from APK, e.g. 7.0.1-r2, or None."""
    if os.path.isdir('/run/current-system'):
        return read_nix_incus_package()
    try:
        # supervise-daemon does not promise a login PATH; apk lives in /sbin or /usr/bin.
        listing = subprocess.run(['apk', 'info', '-v'], capture_output=True, text=True,
                                 timeout=30, check=True,
                                 env={'PATH': '/usr/sbin:/usr/bin:/sbin:/bin'}).stdout
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    found = [line[len('incus-'):] for line in listing.splitlines()
             if line.startswith('incus-') and APK_VERSION.fullmatch(line[len('incus-'):])]
    return found[0] if len(found) == 1 else None


def watch_incus_package(sleep=time.sleep):
    """Packages never change after first boot: find the version once, off the health path."""
    while True:
        value = read_incus_package()
        if value is not None:
            with package_lock:
                package_cache['value'] = value
            return
        sleep(PACKAGE_RETRY_SECONDS)


def installed_incus_package():
    with package_lock:
        return package_cache['value']


def storage_identity():
    backend = read_token(STORAGE_BACKEND, TOKEN)
    if backend == 'ext4':
        return {'backend': 'ext4'}
    if backend != 'zfs':
        return None
    result = {'backend': 'zfs'}
    for key, name, pattern in (('pool_guid', 'pool-guid', POOL_GUID),
                               ('layout', 'layout', TOKEN), ('phase', 'phase', TOKEN)):
        value = read_token(os.path.join(STORAGE_IDENTITY, name), pattern)
        if value is not None:
            result[key] = value
    return result


def guest_identity():
    """Identity fields of a ready guest. A field that cannot be read is omitted, never guessed."""
    result = {'guest_contract': GUEST_CONTRACT}
    result.update(guest_record())
    package = installed_incus_package()
    if package is not None:
        result['incus_package'] = package
    storage = storage_identity()
    if storage is not None:
        result['storage'] = storage
    return result


def incus_health():
    connection = http.client.HTTPConnection('localhost', timeout=2)
    connection.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    connection.sock.settimeout(2)
    connection.sock.connect(INCUS_SOCKET)
    try:
        connection.request('GET', '/internal/ready')
        ready = connection.getresponse()
        ready.read(1048576)
        if ready.status != 200:
            raise RuntimeError('Incus startup tasks have not completed')
        connection.request('GET', '/1.0')
        response = connection.getresponse()
        if response.status != 200:
            raise RuntimeError('Incus is unavailable')
        metadata = json.loads(response.read(1048576))['metadata']
        return {
            'protocol_version': 1,
            'incus_version': metadata['environment']['server_version'],
            'api_extensions': metadata['api_extensions'],
            'kvm': os.access('/dev/kvm', os.R_OK | os.W_OK),
        }
    finally:
        connection.close()


class ProtocolError(Exception):
    pass


def frame(kind, payload=b''):
    return HEADER.pack(kind, len(payload)) + payload


class FlowConnection:
    """One framed vsock stream relayed to a connected local stream."""

    def __init__(self, vsock, incus):
        self.vsock = vsock
        self.incus = incus
        self.state = threading.Condition()
        self.send_lock = threading.Lock()
        self.inbound = collections.deque()
        self.inbound_bytes = 0  # received from the host, not yet written to Incus
        self.owed = 0  # written to Incus, not yet credited to the host
        self.credit = WINDOW  # payload bytes we may still send to the host
        self.end_received = False
        self.end_sent = False
        self.aborted = False

    def abort(self):
        with self.state:
            self.aborted = True
            self.state.notify_all()
        for stream in (self.vsock, self.incus):
            try:
                stream.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    def send(self, kind, payload=b''):
        with self.send_lock:
            self.vsock.sendall(frame(kind, payload))

    def send_end(self):
        # Record END before any byte of it can reach the host: once the host has
        # ended too, it may close as soon as it reads this frame, and the frame
        # reader must treat that close as normal. A failed send still aborts.
        with self.send_lock:
            with self.state:
                self.end_sent = True
            self.vsock.sendall(frame(END))

    def read_exact(self, size, allow_eof=False):
        data = bytearray()
        while len(data) < size:
            chunk = self.vsock.recv(size - len(data))
            if not chunk:
                if allow_eof and not data:
                    return None
                raise ProtocolError('vsock closed inside a frame')
            data.extend(chunk)
        return bytes(data)

    def read_frames(self):
        """Always drains vsock; data is bounded by the window the host must respect."""
        while True:
            header = self.read_exact(HEADER.size, allow_eof=True)
            if header is None:
                with self.state:
                    if not (self.end_sent and self.end_received):
                        raise ProtocolError('vsock closed before end of stream')
                return
            kind, length = HEADER.unpack(header)
            if kind == DATA:
                if not 1 <= length <= MAX_PAYLOAD:
                    raise ProtocolError('invalid data length')
                payload = self.read_exact(length)
                with self.state:
                    if self.end_received:
                        raise ProtocolError('data after end')
                    if self.inbound_bytes + self.owed + length > WINDOW:
                        raise ProtocolError('window exceeded')
                    self.inbound.append(payload)
                    self.inbound_bytes += length
                    self.state.notify_all()
            elif kind == CREDIT:
                if length != 4:
                    raise ProtocolError('invalid credit length')
                (count,) = struct.unpack('>I', self.read_exact(4))
                with self.state:
                    if not 1 <= count <= WINDOW or self.credit + count > WINDOW:
                        raise ProtocolError('invalid credit')
                    self.credit += count
                    self.state.notify_all()
            elif kind == END:
                if length != 0:
                    raise ProtocolError('invalid end length')
                with self.state:
                    if self.end_received:
                        raise ProtocolError('duplicate end')
                    self.end_received = True
                    self.state.notify_all()
            else:
                raise ProtocolError('unknown frame type')

    def write_incus(self):
        try:
            while True:
                with self.state:
                    while not self.inbound and not self.end_received and not self.aborted:
                        self.state.wait()
                    if self.aborted:
                        return
                    if not self.inbound:
                        break
                    chunk = self.inbound.popleft()
                self.incus.sendall(chunk)
                with self.state:
                    self.inbound_bytes -= len(chunk)
                    self.owed += len(chunk)
                    grant = 0
                    # No credit is needed once the host has ended its stream.
                    if self.end_received:
                        self.owed = 0
                    elif self.owed >= CREDIT_THRESHOLD or not self.inbound:
                        grant, self.owed = self.owed, 0
                if grant:
                    self.send_credit(grant)
            self.incus.shutdown(socket.SHUT_WR)
        except OSError:
            self.abort()

    def send_credit(self, grant):
        try:
            self.send(CREDIT, struct.pack('>I', grant))
        except OSError:
            # After our END is delivered the host may close normally while credit is in
            # flight; the frame reader decides from the host's end of stream.
            with self.state:
                delivered = self.end_sent
            if not delivered:
                self.abort()

    def read_incus(self):
        try:
            while True:
                with self.state:
                    while self.credit == 0 and not self.aborted:
                        self.state.wait()
                    if self.aborted:
                        return
                    allowed = min(MAX_PAYLOAD, self.credit)
                data = self.incus.recv(allowed)
                if not data:
                    self.send_end()
                    return
                with self.state:
                    self.credit -= len(data)
                self.send(DATA, data)
        except OSError:
            self.abort()

    def run(self):
        workers = [threading.Thread(target=self.write_incus, daemon=True),
                   threading.Thread(target=self.read_incus, daemon=True)]
        for worker in workers:
            worker.start()
        try:
            self.read_frames()
        except (OSError, ProtocolError):
            self.abort()
        for worker in workers:
            worker.join()


def flow_relay(client):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as incus:
        incus.connect(INCUS_SOCKET)
        FlowConnection(client, incus).run()


def port_relay(client):
    client.settimeout(PORT_RELAY_TIMEOUT)
    request = bytearray()
    while len(request) < PORT_RELAY_REQUEST.size:
        data = client.recv(PORT_RELAY_REQUEST.size - len(request))
        if not data:
            return
        request.extend(data)
    port, = PORT_RELAY_REQUEST.unpack(request)
    if port == 0:
        client.sendall(PORT_RELAY_ACK)
        return

    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as peer:
        peer.settimeout(PORT_RELAY_TIMEOUT)
        peer.connect(('127.0.0.1', port))
        client.sendall(PORT_RELAY_ACK)
        peer.settimeout(None)
        client.settimeout(None)
        FlowConnection(client, peer).run()


def health(client):
    client.settimeout(3)
    request = bytearray()
    while b'\r\n\r\n' not in request:
        chunk = client.recv(4096)
        if not chunk or len(request) + len(chunk) > 16384:
            return
        request.extend(chunk)
    if not request.startswith(b'GET /health HTTP/1.1\r\n'):
        code, result = '404 Not Found', {'error': 'unknown health route'}
    else:
        try:
            if not relay_ready.is_set():
                raise RuntimeError('Incus relay listener is unavailable')
            result = incus_health()
            result['flow_relay_version'] = FLOW_VERSION
            result.update(guest_identity())
            code = '200 OK'
        except (OSError, ValueError, KeyError, RuntimeError) as error:
            code, result = '503 Service Unavailable', {'error': str(error)}
    body = json.dumps(result, separators=(',', ':')).encode()
    client.sendall(f'HTTP/1.1 {code}\r\nContent-Length: {len(body)}\r\nConnection: close\r\n\r\n'.encode() + body)


def serve(port, handler, ready=None):
    with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as listener:
        listener.bind((socket.VMADDR_CID_ANY, port))
        listener.listen(128)
        if ready is not None:
            ready.set()
        slots = threading.BoundedSemaphore(128)
        def handle(client):
            try:
                with client:
                    handler(client)
            except (OSError, ValueError):
                pass
            finally:
                slots.release()
        pool = concurrent.futures.ThreadPoolExecutor(max_workers=128)
        try:
            while True:
                try:
                    client, peer = listener.accept()
                except OSError as error:
                    if error.errno == errno.EINTR:
                        continue
                    if error.errno in (errno.ECONNABORTED, errno.EMFILE, errno.ENFILE,
                                       errno.ENOBUFS, errno.ENOMEM):
                        time.sleep(0.1)
                        continue
                    raise
                if not host_peer(peer) or not slots.acquire(blocking=False):
                    client.close()
                    continue
                try:
                    pool.submit(handle, client)
                except BaseException:
                    client.close()
                    slots.release()
                    raise
        finally:
            if ready is not None:
                ready.clear()
            # Do not await blocked stream workers before the supervisor can restart us.
            pool.shutdown(wait=False, cancel_futures=True)


def run_or_exit(port, handler, ready=None):
    """Either listener failing invalidates the entire helper, including health."""
    try:
        serve(port, handler, ready)
    except BaseException:
        traceback.print_exc()
    finally:
        os._exit(1)


def serve_ingress():
    # This optional endpoint cannot bring down health or either existing relay.
    from tama_ingress import CONTROL_PORT, control
    serve(CONTROL_PORT, control)


if __name__ == '__main__':
    threading.Thread(target=watch_incus_package, daemon=True).start()
    threading.Thread(target=run_or_exit, args=(RELAY_PORT, flow_relay, relay_ready),
                     daemon=True).start()
    # A failure specific to the optional port listener must not stop Incus or health.
    threading.Thread(target=serve, args=(PORT_RELAY_PORT, port_relay), daemon=True).start()
    threading.Thread(target=serve_ingress, daemon=True).start()
    run_or_exit(8444, health)
