"""Private control for the stock exOS Caddy service."""
import hashlib
import http.client
import json
import re
import socket
import ssl
import struct
import subprocess
import threading
import time

CONTROL_PORT = 8446
HTTPS_PORT = 8444
FRAME = struct.Struct('>I')
LIMIT = 32 * 1024
ROUTE_LIMIT = 64
ADMIN_LIMIT = 64 * 1024
CONTROL_SECONDS = 8
ADMIN_SOCKET = '/run/exos-ingress/admin.sock'
SYSTEMCTL = '/run/current-system/sw/bin/systemctl'
BOOT_CONFIG = {'admin': {'listen': 'unix/' + ADMIN_SOCKET, 'config': {'persist': False}}}
LABEL = r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?'
HOST = re.compile(rf'(?:{LABEL}\.)+macus\.internal')
UPSTREAM = re.compile(r'127\.0\.0\.1:([1-9][0-9]{0,4})')
PEM = re.compile(r'-----BEGIN CERTIFICATE-----\n(?:[A-Za-z0-9+/=]+\n)+-----END CERTIFICATE-----\n?')
operation = threading.Lock()


class Refused(Exception):
    pass


def remaining(deadline):
    seconds = deadline - time.monotonic()
    if seconds <= 0:
        raise TimeoutError
    return seconds


def encode(value):
    return json.dumps(value, separators=(',', ':')).encode('ascii')


def unique_fields(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError('duplicate JSON field')
        result[key] = value
    return result


def decode(value):
    return json.loads(value.decode('utf-8'), object_pairs_hook=unique_fields)


def routes_from(value):
    if not isinstance(value, list) or len(value) > ROUTE_LIMIT:
        raise ValueError('invalid route list')
    routes = {}
    for row in value:
        if not isinstance(row, dict) or set(row) != {'host', 'port'}:
            raise ValueError('invalid route')
        host, port = row['host'], row['port']
        if (not isinstance(host, str) or len(host) > 253 or not HOST.fullmatch(host)
                or type(port) is not int or not 1 <= port <= 65535 or port == HTTPS_PORT
                or host in routes):
            raise ValueError('invalid route destination')
        routes[host] = port
    return [{'host': host, 'port': routes[host]} for host in sorted(routes)]


def configuration(routes):
    handlers = [
        {'match': [{'host': [row['host']]}],
         'handle': [{'handler': 'reverse_proxy',
                     'upstreams': [{'dial': f"127.0.0.1:{row['port']}"}]}],
         'terminal': True}
        for row in routes
    ]
    handlers.append({'handle': [{'handler': 'static_response', 'status_code': 404}]})
    return {
        **BOOT_CONFIG,
        'apps': {
            'pki': {'certificate_authorities': {'local': {'install_trust': False}}},
            'tls': {'automation': {'policies': [{'issuers': [{'module': 'internal', 'ca': 'local'}]}]}},
            'http': {'servers': {'ingress': {
                'listen': [f'127.0.0.1:{HTTPS_PORT}'],
                'protocols': ['h1', 'h2'],
                'automatic_https': {'disable_redirects': True},
                'tls_connection_policies': [{}],
                'strict_sni_host': True,
                'routes': handlers,
            }}},
        },
    }


def configured_routes(config):
    if config == BOOT_CONFIG:
        return None
    try:
        handlers = config['apps']['http']['servers']['ingress']['routes']
        if not isinstance(handlers, list) or not 1 <= len(handlers) <= ROUTE_LIMIT + 1:
            raise ValueError
        rows = []
        for handler in handlers[:-1]:
            host = handler['match'][0]['host'][0]
            dial = handler['handle'][0]['upstreams'][0]['dial']
            port = UPSTREAM.fullmatch(dial)
            if not port:
                raise ValueError
            rows.append({'host': host, 'port': int(port[1])})
        routes = routes_from(rows)
        if config == configuration(routes):
            return routes
    except (KeyError, TypeError, IndexError, ValueError):
        pass
    raise Refused('unavailable')


def success(routes=None):
    return {'ok': True, 'active': routes is not None,
            'generation': hashlib.sha256(encode(routes)).hexdigest() if routes is not None else None}


def systemctl(args, deadline):
    result = subprocess.run([SYSTEMCTL, *args, 'caddy.service'], check=True,
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            timeout=remaining(deadline), env={'LANG': 'C'})
    return result.stdout


def service_state(deadline):
    output = systemctl(['show', '--property=LoadState,ActiveState,User,RuntimeDirectory'], deadline)
    state = dict(line.split(b'=', 1) for line in output.splitlines())
    if (state.get(b'LoadState') != b'loaded' or state.get(b'User') != b'caddy'
            or state.get(b'RuntimeDirectory') != b'exos-ingress'):
        raise Refused('unavailable')
    return state.get(b'ActiveState')


class AdminConnection(http.client.HTTPConnection):
    admin_socket = None

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.admin_socket = self.sock
        self.sock.settimeout(self.timeout)
        self.sock.connect(ADMIN_SOCKET)

    def abort(self):
        if self.admin_socket is not None:
            try:
                self.admin_socket.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def admin(method, path, deadline, body=None):
    timeout = remaining(deadline)
    connection = AdminConnection('localhost', timeout=timeout)
    timer = threading.Timer(timeout, connection.abort)
    timer.daemon = True
    timer.start()
    try:
        connection.request(method, path, body=body,
                           headers={'Content-Type': 'application/json', 'Connection': 'close'})
        response = connection.getresponse()
        data = response.read(ADMIN_LIMIT + 1)
        if response.status != 200:
            if method == 'POST' and b'address already in use' in data:
                raise Refused('conflict')
            raise Refused('unavailable')
        if len(data) > ADMIN_LIMIT:
            raise Refused('unavailable')
        return data
    finally:
        timer.cancel()
        connection.close()


def read_config(deadline):
    return decode(admin('GET', '/config/', deadline))


def public_ca(deadline):
    certificate = decode(admin('GET', '/pki/ca/local', deadline))
    pem = certificate['root_certificate']
    if certificate.get('id') != 'local' or not isinstance(pem, str) or not PEM.fullmatch(pem):
        raise Refused('unavailable')
    trust = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    trust.load_verify_locations(cadata=pem)
    return pem, trust


def wait_for_tls(routes, trust, deadline):
    if not routes:
        with socket.create_connection(('127.0.0.1', HTTPS_PORT), timeout=remaining(deadline)):
            return
    for row in routes:
        while True:
            try:
                with socket.create_connection(
                        ('127.0.0.1', HTTPS_PORT), timeout=min(1, remaining(deadline))) as peer:
                    with trust.wrap_socket(peer, server_hostname=row['host']):
                        break
            except OSError:
                # The internal issuer provisions certificates asynchronously after load.
                time.sleep(min(0.05, remaining(deadline)))


def execute(op, routes, deadline):
    state = service_state(deadline)
    if op == 'stop':
        if state != b'inactive':
            systemctl(['stop'], deadline)
        if service_state(deadline) != b'inactive':
            raise Refused('unavailable')
        return success()
    if op == 'status' and state == b'inactive':
        return success()
    if op == 'apply' and state in (b'inactive', b'failed'):
        systemctl(['start'], deadline)
        state = service_state(deadline)
    if state != b'active':
        raise Refused('unavailable')
    observed = configured_routes(read_config(deadline))
    if op == 'status':
        return success(observed)
    if op == 'ca':
        if observed is None:
            raise Refused('unavailable')
        pem, _ = public_ca(deadline)
        return {'ok': True, 'pem': pem}
    if observed != routes:
        admin('POST', '/load', deadline, encode(configuration(routes)))
    if configured_routes(read_config(deadline)) != routes or service_state(deadline) != b'active':
        raise Refused('unavailable')
    _, trust = public_ca(deadline)
    wait_for_tls(routes, trust, deadline)
    return success(routes)


def read_exact(client, count, deadline):
    data = bytearray()
    while len(data) < count:
        client.settimeout(remaining(deadline))
        received = client.recv(count - len(data))
        if not received:
            raise ValueError('incomplete frame')
        data.extend(received)
    return data


def control(client):
    deadline = time.monotonic() + CONTROL_SECONDS
    try:
        size, = FRAME.unpack(read_exact(client, FRAME.size, deadline))
        if not 1 <= size <= LIMIT:
            raise ValueError('invalid frame length')
        request = decode(read_exact(client, size, deadline))
        op = request.get('op') if isinstance(request, dict) else None
        if op == 'apply' and set(request) == {'op', 'routes'}:
            routes = routes_from(request['routes'])
        elif op in ('status', 'stop', 'ca') and set(request) == {'op'}:
            routes = None
        else:
            raise ValueError('invalid request')
    except (ValueError, RecursionError):
        result = {'ok': False, 'error': 'invalid'}
    else:
        try:
            if not operation.acquire(timeout=remaining(deadline)):
                raise Refused('unavailable')
            try:
                result = execute(op, routes, deadline)
            finally:
                operation.release()
        except Refused as error:
            result = {'ok': False, 'error': str(error)}
        except (OSError, ValueError, KeyError, TypeError, RecursionError,
                http.client.HTTPException, subprocess.SubprocessError):
            result = {'ok': False, 'error': 'unavailable'}
    payload = encode(result)
    if len(payload) > LIMIT:
        payload = encode({'ok': False, 'error': 'unavailable'})
    client.settimeout(min(1, remaining(deadline)))
    client.sendall(FRAME.pack(len(payload)) + payload)
