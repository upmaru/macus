#!/usr/bin/python3
"""Host-CID-only vsock streams; no workload API translation or command endpoint."""
import base64
import binascii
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
import tempfile
import threading
import urllib.parse

INCUS_SOCKET = '/var/lib/incus/unix.socket'
relay_ready = threading.Event()
exos_ready = threading.Event()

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
# exOS relay: the same framing, joined to the socket of exos-router. The router may be
# absent (an appliance without exOS) or start later, so each stream dials it afresh.
EXOS_RELAY_PORT = 8446
EXOS_ROUTER_SOCKET = '/run/exos-router/router.sock'
EXOS_ROUTER_TIMEOUT = 2
EXOS_PROBE_TIMEOUT = 0.5
# Incus names for the runtime upgrade's before and after comparison. 8447 is left to the
# planned model relay.
INVENTORY_PORT = 8448
INVENTORY_REQUEST = b'GET /inventory HTTP/1.1'
# For all reads from Incus together, then for writing the whole answer.
INVENTORY_TIMEOUT = 30
INVENTORY_ANSWER_TIMEOUT = 10
INVENTORY_LIMIT = 16 * 1048576
INVENTORY_POOL = 'default'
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
# Optional in the seed: an exOS seed document (version 1) naming this host and the public
# keys of the gateways that may sign requests to it. exOS reads the installed copy.
EXOS_SEED_RECORD = '/etc/macus-exos-seed.json'
EXOS_SEED = '/var/lib/exos-seed/seed.json'
EXOS_SEED_LIMIT = 65536
EXOS_IDENTIFIER = re.compile(r'[A-Za-z0-9._:-]{1,128}')
EXOS_DOMAIN = re.compile(r'(?=.{1,253}\Z)[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
                         r'(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*')
MLDSA65_PUBLIC_KEY_BYTES = 1952
PACKAGE_RETRY_SECONDS = 60
REVISION = re.compile(r'[0-9a-f]{64}')
APPLIANCE_ID = re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]{0,127}')
# APK versions always end in a package release; anything else is reported as unknown.
APK_VERSION = re.compile(r'[0-9][0-9A-Za-z._]*-r[0-9]+')
POOL_GUID = re.compile(r'[0-9]{1,20}')
TOKEN = re.compile(r'[a-z0-9][a-z0-9-]{0,31}')
package_lock = threading.Lock()
package_cache = {'value': None}
exos_seed_state = {'value': 'absent'}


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


def require_fields(value, required, optional=()):
    """Exact fields only, so nothing but the documented public values is ever installed."""
    if not isinstance(value, dict) or not set(required) <= set(value) <= {*required, *optional}:
        raise ValueError('unexpected fields')


def require_unique(values, pattern):
    if not isinstance(values, list) or not values or \
            not all(isinstance(value, str) and pattern.fullmatch(value) for value in values) or \
            len(set(values)) != len(values):
        raise ValueError('invalid identifiers')


def require_gateway_key(key):
    require_fields(key, ('key_id', 'public_key'), ('not_before', 'not_after'))
    encoded = key['public_key']
    if not isinstance(encoded, str):
        raise ValueError('invalid public key')
    try:
        raw = base64.b64decode(encoded + '=' * (-len(encoded) % 4), altchars=b'-_', validate=True)
    except (binascii.Error, ValueError):
        raise ValueError('invalid public key') from None
    if len(raw) != MLDSA65_PUBLIC_KEY_BYTES or \
            base64.urlsafe_b64encode(raw).rstrip(b'=').decode() != encoded:
        raise ValueError('invalid public key')
    window = [key[name] for name in ('not_before', 'not_after') if name in key]
    if not all(type(value) is int and value >= 0 for value in window) or window != sorted(window):
        raise ValueError('invalid key window')


def parse_exos_seed(data):
    """At least as strict as exOS is with its seed, and no field beyond the ones used here."""
    document = json.loads(data)
    require_fields(document, ('version', 'host_id', 'domain', 'gateways'), ('targets',))
    if type(document['version']) is not int or document['version'] != 1:
        raise ValueError('unsupported version')
    require_unique([document['host_id']], EXOS_IDENTIFIER)
    require_unique([document['domain']], EXOS_DOMAIN)
    if 'targets' in document:
        require_unique(document['targets'], EXOS_IDENTIFIER)
    if not isinstance(document['gateways'], list) or not document['gateways']:
        raise ValueError('no gateways')
    for gateway in document['gateways']:
        require_fields(gateway, ('id', 'keys'))
        if not isinstance(gateway['keys'], list):
            raise ValueError('no keys')
        for key in gateway['keys']:
            require_gateway_key(key)
        require_unique([key['key_id'] for key in gateway['keys']], EXOS_IDENTIFIER)
    require_unique([gateway['id'] for gateway in document['gateways']], EXOS_IDENTIFIER)
    return document


def write_exos_seed(document):
    directory = os.path.dirname(EXOS_SEED)
    os.makedirs(directory, mode=0o700, exist_ok=True)
    # mkstemp creates the file readable by its owner only; the rename shows it complete.
    descriptor, temporary = tempfile.mkstemp(prefix='.seed-', dir=directory)
    try:
        with os.fdopen(descriptor, 'w', encoding='ascii') as stream:
            json.dump(document, stream, separators=(',', ':'), sort_keys=True)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, EXOS_SEED)
    except BaseException:
        os.unlink(temporary)
        raise


def read_exos_seed():
    try:
        with open(EXOS_SEED_RECORD, 'rb') as stream:
            data = stream.read(EXOS_SEED_LIMIT + 1)
    except FileNotFoundError:
        return None
    if len(data) > EXOS_SEED_LIMIT:
        raise ValueError('record too large')
    return parse_exos_seed(data)


def install_exos_seed():
    """Installs the seed's gateway keys where exOS reads them. Nothing here may stop the
    guest: a seed without the record is an older one, and a bad record installs nothing."""
    try:
        document = read_exos_seed()
        state = 'absent'
        if document is not None:
            write_exos_seed(document)
            state = 'installed'
    except Exception as error:
        state = 'failed' if isinstance(error, OSError) else 'invalid'
        # The kind only: the record's contents never reach a log.
        print(f'TAMA_EXOS_SEED_{state.upper()}: {type(error).__name__}', flush=True)
    exos_seed_state['value'] = state


def exos_router_answers():
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as router:
            router.settimeout(EXOS_PROBE_TIMEOUT)
            router.connect(EXOS_ROUTER_SOCKET)
            return True
    except OSError:
        return False


def exos_health():
    """The exOS side of this appliance. It never decides whether the guest is healthy."""
    return {'relay_version': FLOW_VERSION,
            'router': 'available' if exos_router_answers() else 'unavailable',
            'gateway_keys': exos_seed_state['value']}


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


class DeadlineSocket(socket.socket):
    """A socket timeout bounds one wait; this bounds all of them, however slowly bytes come."""
    deadline = 0

    def limit(self):
        remaining = self.deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError('inventory deadline')
        self.settimeout(remaining)

    def recv_into(self, *args):
        self.limit()
        return super().recv_into(*args)

    def sendall(self, *args):
        self.limit()
        return super().sendall(*args)


class IncusConnection(http.client.HTTPConnection):
    """Incus on its Unix socket, also when a kept-alive connection has to be reopened."""

    def __init__(self, deadline):
        super().__init__('localhost')
        self.deadline = deadline

    def connect(self):
        self.sock = DeadlineSocket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.deadline = self.deadline
        self.sock.limit()
        self.sock.connect(INCUS_SOCKET)


def incus_names(urls, prefix):
    """The names below `prefix` in a listing of URLs, such as `custom/data` for a volume."""
    names = []
    for url in urls:
        path = url.partition('?')[0]
        parts = path[len(prefix) + 1:].split('/')
        if not path.startswith(prefix + '/') or not all(parts):
            raise ValueError('unexpected Incus URL')
        names.append('/'.join(urllib.parse.unquote(part, errors='strict') for part in parts))
    return names


def incus_inventory():
    """Names only, one level per project, as the host's upgrade reads them today."""
    connection = IncusConnection(time.monotonic() + INVENTORY_TIMEOUT)

    def get(path):
        connection.request('GET', path)
        response = connection.getresponse()
        body = response.read(INVENTORY_LIMIT + 1)
        if response.status != 200 or len(body) > INVENTORY_LIMIT:
            raise ValueError('unexpected Incus response')
        metadata = json.loads(body)['metadata']
        if not isinstance(metadata, list):
            raise ValueError('unexpected Incus response')
        return metadata

    projects = []
    try:
        for name in incus_names(get('/1.0/projects'), '/1.0/projects'):
            scope = 'project=' + urllib.parse.quote(name, safe='')
            volumes = f'/1.0/storage-pools/{INVENTORY_POOL}/volumes'
            projects.append({
                'name': name,
                'instances': sorted(incus_names(get(f'/1.0/instances?{scope}'), '/1.0/instances')),
                # Incus expires cached images on its own schedule, which is not a loss.
                'volumes': sorted(volume for volume in incus_names(get(f'{volumes}?{scope}'), volumes)
                                  if not volume.startswith('image/')),
                'networks': sorted(network['name'] for network in
                                   get(f'/1.0/networks?{scope}&recursion=1') if network['managed']),
                'profiles': sorted(incus_names(get(f'/1.0/profiles?{scope}'), '/1.0/profiles')),
            })
    finally:
        connection.close()
    return {'schema_version': 1, 'projects': sorted(projects, key=lambda project: project['name'])}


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


def exos_relay(client):
    """A router that is absent closes the stream before a byte of it is relayed."""
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as router:
        router.settimeout(EXOS_ROUTER_TIMEOUT)
        router.connect(EXOS_ROUTER_SOCKET)
        router.settimeout(None)
        FlowConnection(client, router).run()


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


def read_request(client):
    """The bytes up to and past the end of the request head, or None without a whole head."""
    client.settimeout(3)
    request = bytearray()
    while b'\r\n\r\n' not in request:
        chunk = client.recv(4096)
        if not chunk or len(request) + len(chunk) > 16384:
            return None
        request.extend(chunk)
    return bytes(request)


def respond(client, code, result):
    body = json.dumps(result, separators=(',', ':')).encode()
    client.sendall(f'HTTP/1.1 {code}\r\nContent-Length: {len(body)}\r\nConnection: close\r\n\r\n'.encode() + body)


def health(client):
    request = read_request(client)
    if request is None:
        return
    if not request.startswith(b'GET /health HTTP/1.1\r\n'):
        code, result = '404 Not Found', {'error': 'unknown health route'}
    else:
        try:
            if not relay_ready.is_set():
                raise RuntimeError('Incus relay listener is unavailable')
            if not exos_ready.is_set():
                raise RuntimeError('exOS relay listener is unavailable')
            result = incus_health()
            result['flow_relay_version'] = FLOW_VERSION
            result.update(guest_identity())
            result['exos'] = exos_health()
            code = '200 OK'
        except (OSError, ValueError, KeyError, RuntimeError) as error:
            code, result = '503 Service Unavailable', {'error': str(error)}
    respond(client, code, result)


def inventory_request(request):
    """Whether this is the one accepted read: its exact request line and no body."""
    head, _, rest = request.partition(b'\r\n\r\n')
    line, *headers = head.split(b'\r\n')
    names = {header.partition(b':')[0].strip().lower() for header in headers}
    return line == INVENTORY_REQUEST and not rest and \
        not names & {b'content-length', b'transfer-encoding', b'upgrade'}


def inventory(client):
    request = read_request(client)
    if request is None:
        return
    if not inventory_request(request):
        respond(client, '404 Not Found', {'error': 'unknown inventory route'})
        return
    try:
        code, result = '200 OK', incus_inventory()
    except (OSError, ValueError, KeyError, TypeError, AttributeError,
            http.client.HTTPException) as error:
        # Never a partial list, which would read as lost workloads.
        print(f'Incus inventory failed: {type(error).__name__}', flush=True)
        code, result = '503 Service Unavailable', {'error': 'Incus inventory is unavailable'}
    # `sendall` counts this against the whole answer, not each part of it.
    client.settimeout(INVENTORY_ANSWER_TIMEOUT)
    respond(client, code, result)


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
    """A failed listener invalidates the entire helper, including health."""
    try:
        serve(port, handler, ready)
    except BaseException:
        traceback.print_exc()
    finally:
        os._exit(1)


def main():
    install_exos_seed()
    threading.Thread(target=watch_incus_package, daemon=True).start()
    for port, handler, ready in ((RELAY_PORT, flow_relay, relay_ready),
                                 (EXOS_RELAY_PORT, exos_relay, exos_ready),
                                 (INVENTORY_PORT, inventory, None)):
        threading.Thread(target=run_or_exit, args=(port, handler, ready), daemon=True).start()
    # A failure specific to the optional port listener must not stop Incus or health.
    threading.Thread(target=serve, args=(PORT_RELAY_PORT, port_relay), daemon=True).start()
    run_or_exit(8444, health)


if __name__ == '__main__':
    main()
