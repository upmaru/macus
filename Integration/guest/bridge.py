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
import glob
import grp
import hashlib
import re
import stat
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
# The exOS seed, sent by the Mac to the running guest. The creation seed cannot carry it: all
# installations of one user share it, and it is read only on the first boot of a root.
EXOS_SEED_PORT = 8449
EXOS_SEED_REQUEST = b'PUT /seed HTTP/1.1'
# On the same port: the signed list of the projects that exOS may use in Incus.
EXOS_ACCESS_REQUEST = b'PUT /incus-access HTTP/1.1'
# What the program says now, and not what it said up to a minute ago as in health.
EXOS_ACCESS_STATUS_REQUEST = b'GET /incus-access HTTP/1.1'
# On the same port too: the baseline, which is the most that agents can ever get from exOS.
EXOS_POLICY_REQUEST = b'PUT /policy HTTP/1.1'
EXOS_POLICY_STATUS_REQUEST = b'GET /policy HTTP/1.1'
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
# Holds public values only. systemd hands exOS a copy of it at each start.
EXOS_SEED = '/var/lib/exos-seed/seed.json'
EXOS_SEED_LIMIT = 65536
EXOS_SEED_TEMPORARY = '.seed-'
# Exists from before a new seed is installed until exOS has restarted with it. A reboot
# clears it, because exOS then starts with the installed seed anyway.
EXOS_RESTART_PENDING = '/run/macus-exos-restart'
# Longer than systemd gives exOS to stop.
EXOS_RESTART_TIMEOUT = 120
# The state of exOS on the data disk. Only an image that keeps it there has the list, one line
# "NAME USER-ID VERSION" for each directory. storage.sh writes the result of its exOS step, and
# exOS's key step the public half of the signing key. Nothing here ever opens the private one.
EXOS_STATE_LIST = '/etc/macus-exos-state'
EXOS_STATE_RESULT = '/run/tama-exos-state'
EXOS_CHECKPOINT_KEY = '/run/tama-exos/checkpoint.pub'
EXOS_KEY_UNIT = 'exos-checkpoint-key.service'
EXOS_KEY_DAMAGED = '65'
# storage.sh writes both before exOS first runs from this data disk: the host ID of the seed,
# and then the versions of the state.
EXOS_POOL = 'tama-data'
EXOS_HOST_PROPERTY = 'tama:exos-host'
EXOS_STATE_PROPERTY = 'tama:exos-state'
EXOS_ZFS_TIMEOUT = 5
# In such an image the target holds the state step, the key step, exOS and its providers.
EXOS_TARGET = 'tama-exos.target'
EXOS_UNITS = ('tama-exos-state.service', 'exos*.service')
EXOS_REFUSALS = {'unsupported_storage', 'no_space', 'state_missing', 'state_unsafe',
                 'state_newer', 'root_state_present', 'mount_failed', 'other_host'}
# These can pass while the guest runs. The others need the owner or another image.
EXOS_RETRIED_REFUSALS = {'no_space', 'mount_failed'}
EXOS_RETRY_SECONDS = 60
EXOS_LIST_LINE = re.compile(r'([a-z][a-z0-9-]{0,30}) [0-9]{1,5} ([1-9][0-9]{0,8})')
EXOS_RECORD_ITEM = re.compile(r'([a-z][a-z0-9-]{0,30})=([1-9][0-9]{0,8})')
# exos-incus-access, the program of exOS that alone changes what exOS may do in Incus. It checks
# the signature of a list itself. Nothing here reads or changes one.
EXOS_ACCESS_SOCKET = '/run/exos-incus-access/control.sock'
EXOS_ACCESS_UNIT = 'exos-incus-access.service'
EXOS_ACCESS_LIMIT = 65536
EXOS_ACCESS_ANSWER_LIMIT = 65536
# For a whole request. With the first list the program makes a key and talks to Incus.
EXOS_ACCESS_LIST_TIMEOUT = 30
EXOS_ACCESS_STATUS_TIMEOUT = 5
EXOS_ACCESS_SECONDS = 60
# While the program does not answer, for example because it is starting.
EXOS_ACCESS_RETRY_SECONDS = 5
# exOS reads the baseline here while it runs, and only if it belongs to root and nobody else can
# write it. The image makes the directory. An image without it has an exOS that reads none.
EXOS_POLICY = '/var/lib/exos-policy/baseline.json'
EXOS_POLICY_OWNER = 0
EXOS_POLICY_GROUP = 'exos'
EXOS_POLICY_MODE = 0o640
EXOS_POLICY_LIMIT = 262144
EXOS_POLICY_TEMPORARY = '.baseline-'
# What became of it, in exOS's own words. systemd removes it when exOS stops.
EXOS_POLICY_REPORT = '/run/exos/policy.json'
EXOS_POLICY_REPORT_LIMIT = 65536
QUIET = {'stdin': subprocess.DEVNULL, 'stdout': subprocess.DEVNULL, 'stderr': subprocess.DEVNULL}
EXOS_IDENTIFIER = re.compile(r'[A-Za-z0-9._:-]{1,128}')
EXOS_DOMAIN = re.compile(r'(?=.{1,253}\Z)[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
                         r'(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*')
MLDSA65_PUBLIC_KEY_BYTES = 1952
XWING_PUBLIC_KEY_BYTES = 1216
MLKEM_MODULUS = 3329
X25519_PRIME = 2 ** 255 - 19
X25519_LOW_ORDER = {
    0, 1, X25519_PRIME - 1,
    325606250916557431795983626356110631294008115727848805560023387167927233504,
    39382357235489614581723060781553021112529911719440698176882885853963445705823}
PACKAGE_RETRY_SECONDS = 60
REVISION = re.compile(r'[0-9a-f]{64}')
APPLIANCE_ID = re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]{0,127}')
# APK versions always end in a package release; anything else is reported as unknown.
APK_VERSION = re.compile(r'[0-9][0-9A-Za-z._]*-r[0-9]+')
POOL_GUID = re.compile(r'[0-9]{1,20}')
TOKEN = re.compile(r'[a-z0-9][a-z0-9-]{0,31}')
package_lock = threading.Lock()
package_cache = {'value': None}
exos_seed_lock = threading.Lock()
exos_seed_state = {'value': {'state': 'absent'}}
# `host_id` is None for a data disk without a host, and missing if that is not known.
exos_host_state = {'value': {}, 'logged': False}
# Held for a request and for keeping its result, so an earlier status never replaces a later one.
exos_access_lock = threading.Lock()
# `unknown` until the first check.
exos_access_state = {'value': {'state': 'unknown'}}
exos_policy_lock = threading.Lock()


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


def public_key_bytes(encoded, size):
    """The key in `encoded`, which must be exactly how exOS would encode it."""
    if not isinstance(encoded, str):
        raise ValueError('invalid public key')
    try:
        raw = base64.b64decode(encoded + '=' * (-len(encoded) % 4), altchars=b'-_', validate=True)
    except (binascii.Error, ValueError):
        raise ValueError('invalid public key') from None
    if len(raw) != size or base64.urlsafe_b64encode(raw).rstrip(b'=').decode() != encoded:
        raise ValueError('invalid public key')
    return raw


def require_gateway_key(key):
    require_fields(key, ('key_id', 'public_key'), ('not_before', 'not_after'))
    public_key_bytes(key['public_key'], MLDSA65_PUBLIC_KEY_BYTES)
    window = [key[name] for name in ('not_before', 'not_after') if name in key]
    if not all(type(value) is int and value >= 0 for value in window) or window != sorted(window):
        raise ValueError('invalid key window')


def require_reader(reader):
    """An X-Wing public key: ML-KEM-768 (1,184 bytes), then X25519 (32 bytes). exOS seals once
    to prove that a key works, and takes no seed at all if that fails. These are the two
    reasons why it can fail for a key of the right size."""
    require_fields(reader, ('alg', 'public_key'))
    if reader['alg'] != 'X-Wing':
        raise ValueError('unsupported reader key')
    raw = public_key_bytes(reader['public_key'], XWING_PUBLIC_KEY_BYTES)
    # FIPS 203: 768 packed 12-bit numbers, each below the modulus.
    for index in range(0, 1152, 3):
        low, middle, high = raw[index:index + 3]
        if (low | (middle & 15) << 8) >= MLKEM_MODULUS or (middle >> 4 | high << 4) >= MLKEM_MODULUS:
            raise ValueError('invalid reader key')
    # X25519 ignores the top bit, and a point of low order gives everybody the same secret.
    point = (int.from_bytes(raw[1184:], 'little') & (1 << 255) - 1) % X25519_PRIME
    if point in X25519_LOW_ORDER:
        raise ValueError('invalid reader key')


def unique_names(pairs):
    """An object with a name twice could show this check one value and exOS the other."""
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError('repeated field')
    return result


def parse_exos_seed(data):
    """At least as strict as exOS is with its seed, and no field beyond the ones used here."""
    try:
        document = json.loads(data.decode('ascii'), object_pairs_hook=unique_names)
    except RecursionError:
        raise ValueError('nested too deeply') from None
    require_fields(document, ('version', 'host_id', 'domain', 'gateways'), ('targets', 'reader'))
    if type(document['version']) is not int or document['version'] != 1:
        raise ValueError('unsupported version')
    require_unique([document['host_id']], EXOS_IDENTIFIER)
    require_unique([document['domain']], EXOS_DOMAIN)
    if 'targets' in document:
        require_unique(document['targets'], EXOS_IDENTIFIER)
        # The policy and the journal are requests for the host. exOS would refuse each of them.
        if document['host_id'] not in document['targets']:
            raise ValueError('the host is not a target')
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
    if 'reader' in document:
        require_reader(document['reader'])
    return document


def describe_exos_seed(data):
    """What the Mac compares with its own seed. exOS uses the same ID for its reader key."""
    document = parse_exos_seed(data)
    result = {'state': 'installed', 'sha256': hashlib.sha256(data).hexdigest()}
    if 'reader' in document:
        raw = public_key_bytes(document['reader']['public_key'], XWING_PUBLIC_KEY_BYTES)
        result['reader_key_id'] = hashlib.sha256(raw).hexdigest()
    return result


def read_exos_seed():
    """The installed seed's bytes, or None. A longer file is cut and so never a valid seed."""
    try:
        with open(EXOS_SEED, 'rb') as stream:
            return stream.read(EXOS_SEED_LIMIT + 1)
    except FileNotFoundError:
        return None


def replace_file(path, prefix, data, allow=lambda descriptor: None):
    # mkstemp creates the file readable by its owner only; the rename shows it complete.
    descriptor, temporary = tempfile.mkstemp(prefix=prefix, dir=os.path.dirname(path))
    try:
        with os.fdopen(descriptor, 'wb') as stream:
            allow(stream.fileno())
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    except BaseException:
        os.unlink(temporary)
        raise


def remove_unfinished(path, prefix):
    """What `replace_file` left behind in a helper that was killed."""
    for temporary in glob.glob(os.path.join(os.path.dirname(path), prefix + '*')):
        os.unlink(temporary)


def write_exos_seed(data):
    os.makedirs(os.path.dirname(EXOS_SEED), mode=0o700, exist_ok=True)
    replace_file(EXOS_SEED, EXOS_SEED_TEMPORARY, data)


class OtherHost(Exception):
    """The data disk belongs to another host than the seed."""


def pool_property(name):
    try:
        value = subprocess.run(
            ['zfs', 'get', '-H', '-o', 'value', name, EXOS_POOL], check=True,
            timeout=EXOS_ZFS_TIMEOUT, **dict(QUIET, stdout=subprocess.PIPE)).stdout.decode('ascii')
    except (subprocess.SubprocessError, ValueError):
        raise OSError('the pool cannot be read') from None
    return None if value.strip() == '-' else value.strip()


def read_exos_host():
    """The host that the data disk belongs to, or None for a disk without one. An OSError means
    that this is not known, and nothing may take the disk for a new one then."""
    backend = read_token(STORAGE_BACKEND, TOKEN)
    if backend == 'ext4':
        # The state step refuses such a disk, so it never has state of exOS.
        return None
    if backend != 'zfs':
        raise OSError('storage has not started')
    host = pool_property(EXOS_HOST_PROPERTY)
    if host is None and pool_property(EXOS_STATE_PROPERTY) is not None:
        raise OSError('state without a host')
    if host is not None and not EXOS_IDENTIFIER.fullmatch(host):
        raise OSError('not a host ID')
    return host


def refresh_exos_host():
    """For health, which has no time to ask ZFS. An image that keeps the state of exOS elsewhere
    reports nothing."""
    result, unknown = {}, False
    if os.path.lexists(EXOS_STATE_LIST):
        try:
            result['host_id'] = read_exos_host()
        except OSError as error:
            unknown = True
            if not exos_host_state['logged']:
                print(f'TAMA_EXOS_HOST_UNKNOWN: {error}', flush=True)
    exos_host_state.update(value=result, logged=unknown)


def load_exos_seed():
    """Reports what an earlier run of this helper installed. Nothing here may stop the guest."""
    try:
        remove_unfinished(EXOS_SEED, EXOS_SEED_TEMPORARY)
        data = read_exos_seed()
        if data is None:
            result = {'state': 'absent'}
        else:
            result = describe_exos_seed(data)
            if os.path.lexists(EXOS_RESTART_PENDING):
                result['state'] = 'pending'
    except Exception as error:
        result = {'state': 'failed' if isinstance(error, OSError) else 'invalid'}
        # The kind only: the seed's contents never reach a log.
        print(f'TAMA_EXOS_SEED_{result["state"].upper()}: {type(error).__name__}', flush=True)
    exos_seed_state['value'] = result
    refresh_exos_host()


def exos_versions(items, pattern):
    """The state version of each name, or None unless every item is well formed."""
    matches = [pattern.fullmatch(item) for item in items]
    versions = {match[1]: int(match[2]) for match in matches if match}
    return versions if versions and len(versions) == len(items) else None


def exos_state():
    """The state of exOS on the data disk, as the image and the storage step describe it."""
    if not os.path.lexists(EXOS_STATE_LIST):
        return {'state': 'absent'}
    result = {'state': 'absent', 'checkpoint_key': {'state': 'absent'}}
    try:
        with open(EXOS_STATE_LIST, encoding='ascii') as stream:
            versions = exos_versions(stream.read(4096).splitlines(), EXOS_LIST_LINE)
        if versions:
            result['image_versions'] = versions
    except (OSError, ValueError):
        pass
    try:
        with open(EXOS_STATE_RESULT, encoding='ascii') as stream:
            fields = dict(line.split('=', 1) for line in stream.read(4096).splitlines())
    except (OSError, ValueError):
        return result
    if fields.get('state') == 'ready':
        result['state'] = 'ready'
    elif fields.get('state') == 'refused' and fields.get('reason') in EXOS_REFUSALS:
        result.update(state='refused', reason=fields['reason'])
    versions = exos_versions(fields.get('record', '').split(','), EXOS_RECORD_ITEM)
    if versions:
        result['state_versions'] = versions
    # Only providers of this image: a problem with exOS or its key refuses all of it above.
    providers = set(result.get('image_versions', ())) - {'exos', 'keys'}
    refused = dict(item.split(':', 1) for item in fields.get('refused', '').split() if ':' in item)
    refused = {name: reason for name, reason in refused.items()
               if name in providers and reason in EXOS_REFUSALS}
    if refused:
        result['refused_providers'] = refused
    return result


def exos_checkpoint_key():
    """The public half that the key step wrote in this boot, or why there is none."""
    try:
        with open(EXOS_CHECKPOINT_KEY, 'rb') as stream:
            raw = stream.read(MLDSA65_PUBLIC_KEY_BYTES + 1)
        if len(raw) == MLDSA65_PUBLIC_KEY_BYTES:
            return {'state': 'present',
                    'public_key': base64.urlsafe_b64encode(raw).rstrip(b'=').decode()}
    except OSError:
        pass
    try:
        status = subprocess.run(
            ['systemctl', 'show', EXOS_KEY_UNIT, '-p', 'ExecMainStatus', '--value'], check=True,
            timeout=EXOS_PROBE_TIMEOUT, **dict(QUIET, stdout=subprocess.PIPE)).stdout.decode().strip()
    except (OSError, ValueError, subprocess.SubprocessError):
        status = ''
    return {'state': 'damaged' if status == EXOS_KEY_DAMAGED else 'absent'}


def restart_exos():
    """Restarts exOS, and its state step, key step and providers in an image that has them."""
    whole = os.path.lexists(EXOS_STATE_LIST)
    try:
        # Without a seed file the unit fails until systemd stops trying, and would refuse this
        # start.
        subprocess.run(['systemctl', 'reset-failed', *(EXOS_UNITS if whole else ['exos.service'])],
                       check=False, timeout=5, **QUIET)
        subprocess.run(['systemctl', 'restart', EXOS_TARGET if whole else 'exos.service'],
                       check=True, timeout=EXOS_RESTART_TIMEOUT, **QUIET)
        if (not whole or exos_state()['state'] == 'refused'
                or exos_checkpoint_key()['state'] == 'damaged'):
            # Refused state and a damaged key keep exOS off, whatever the seed is. Health says so,
            # and sending the seed again would not help.
            return
        # The target also starts when a unit in it fails.
        subprocess.run(['systemctl', 'is-active', '--quiet', 'exos.service'], check=True,
                       timeout=5, **QUIET)
    except OSError:
        raise subprocess.SubprocessError('systemctl did not run') from None


def restart_with_seed(description):
    """The restart that EXOS_RESTART_PENDING announces. The mark stays if it fails."""
    exos_seed_state['value'] = dict(description, state='pending')
    try:
        restart_exos()
    finally:
        # The state step gives a new data disk its host.
        refresh_exos_host()
    os.unlink(EXOS_RESTART_PENDING)
    exos_seed_state['value'] = description


def retry_exos_state():
    """Tries once more after a refusal that can pass. exOS does not run then, so this stops
    nothing. If the state is ready now and exOS still does not start, the seed stays `pending`
    and the Mac sends it again."""
    with exos_seed_lock:
        seed = exos_seed_state['value']
        if exos_state().get('reason') in EXOS_RETRIED_REFUSALS and seed['state'] == 'installed':
            os.close(os.open(EXOS_RESTART_PENDING, os.O_CREAT | os.O_WRONLY, 0o600))
            restart_with_seed(seed)


def watch_exos_state(sleep=time.sleep):
    while True:
        sleep(EXOS_RETRY_SECONDS)
        try:
            with exos_seed_lock:
                refresh_exos_host()
            retry_exos_state()
        except Exception as error:
            print(f'TAMA_EXOS_RETRY_FAILED: {type(error).__name__}', flush=True)


def install_exos_seed(data):
    """Installs a checked seed and restarts exOS once, or does nothing if exOS already runs
    with these bytes. If exOS did not restart, the seed stays `pending`, so the Mac sends it
    again and the restart is tried again."""
    description = describe_exos_seed(data)
    with exos_seed_lock:
        if os.path.lexists(EXOS_STATE_LIST):
            owner = read_exos_host()
            if owner is not None and owner != parse_exos_seed(data)['host_id']:
                raise OtherHost
        pending = os.path.lexists(EXOS_RESTART_PENDING)
        same = read_exos_seed() == data
        if same and not pending:
            exos_seed_state['value'] = description
            return dict(description, state='unchanged')
        if not pending:
            os.close(os.open(EXOS_RESTART_PENDING, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600))
        if not same:
            try:
                write_exos_seed(data)
            except BaseException:
                if not pending:
                    os.unlink(EXOS_RESTART_PENDING)
                raise
        restart_with_seed(description)
        return description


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
    result = {'relay_version': FLOW_VERSION,
              'router': 'available' if exos_router_answers() else 'unavailable',
              'seed': {**exos_seed_state['value'], **exos_host_state['value']},
              'incus_access': exos_access_state['value'],
              **exos_state()}
    if result['state'] == 'ready':
        result['checkpoint_key'] = exos_checkpoint_key()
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


class DeadlineSocket(socket.socket):
    """A socket timeout bounds one wait; this bounds all of them, however slowly bytes come."""
    deadline = 0

    def limit(self):
        remaining = self.deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError('deadline')
        self.settimeout(remaining)

    def recv_into(self, *args):
        self.limit()
        return super().recv_into(*args)

    def sendall(self, *args):
        self.limit()
        return super().sendall(*args)


class LocalConnection(http.client.HTTPConnection):
    """HTTP on a Unix socket, also when a kept-alive connection has to be reopened."""

    def __init__(self, path, deadline):
        super().__init__('localhost')
        self.path = path
        self.deadline = deadline

    def connect(self):
        self.sock = DeadlineSocket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.deadline = self.deadline
        self.sock.limit()
        self.sock.connect(self.path)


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
    connection = LocalConnection(INCUS_SOCKET, time.monotonic() + INVENTORY_TIMEOUT)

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


def ask_exos_access(method, path, timeout, body=None):
    """The status code and the bytes of the program's answer, which is always a JSON object."""
    connection = LocalConnection(EXOS_ACCESS_SOCKET, time.monotonic() + timeout)
    try:
        connection.request(method, path, body)
        response = connection.getresponse()
        answer = response.read(EXOS_ACCESS_ANSWER_LIMIT + 1)
        # `length` is what is missing of an answer that was cut short.
        if len(answer) > EXOS_ACCESS_ANSWER_LIMIT or response.length or \
                not isinstance(json.loads(answer), dict):
            raise ValueError('unexpected answer')
        return response.status, answer
    except (http.client.HTTPException, RecursionError):
        raise ValueError('unexpected answer') from None
    finally:
        connection.close()


def exos_access_in_image():
    """Whether the image has the program. An unclear answer never counts as an image without it."""
    try:
        state = subprocess.run(
            ['systemctl', 'show', EXOS_ACCESS_UNIT, '-p', 'LoadState', '--value'], check=True,
            timeout=5, **dict(QUIET, stdout=subprocess.PIPE)).stdout.strip()
    except FileNotFoundError:
        return False
    except (OSError, subprocess.SubprocessError):
        return True
    return state != b'not-found'


def read_exos_access():
    """What the program reports, or why it does not."""
    try:
        code, answer = ask_exos_access('GET', '/status', EXOS_ACCESS_STATUS_TIMEOUT)
        status = json.loads(answer)
        if code == 200 and isinstance(status.get('state'), str):
            return status
    except (OSError, ValueError):
        pass
    if not exos_access_in_image():
        return {'state': 'absent'}
    # Without a seed the program does not run.
    return {'state': 'unavailable' if os.path.lexists(EXOS_SEED) else 'waiting'}


def update_exos_access():
    """Under the lock. Whatever goes wrong, an earlier report never stays."""
    value = {'state': 'unavailable'}
    try:
        value = read_exos_access()
    finally:
        exos_access_state['value'] = value
    return value


def refresh_exos_access():
    with exos_access_lock:
        return update_exos_access()


def watch_exos_access(sleep=time.sleep):
    while True:
        try:
            state = refresh_exos_access()['state']
            if state == 'absent':
                # The image never changes while it runs.
                return
        except Exception as error:
            state = 'unavailable'
            print(f'TAMA_EXOS_ACCESS_FAILED: {type(error).__name__}', flush=True)
        sleep(EXOS_ACCESS_RETRY_SECONDS if state == 'unavailable' else EXOS_ACCESS_SECONDS)


def deliver_exos_access(data):
    """Hands over exactly these bytes, and has the new state in health before it returns."""
    with exos_access_lock:
        try:
            return ask_exos_access('PUT', '/list', EXOS_ACCESS_LIST_TIMEOUT, data)
        finally:
            update_exos_access()


def load_exos_policy():
    """At the start of the helper. Nothing here may stop the guest."""
    try:
        remove_unfinished(EXOS_POLICY, EXOS_POLICY_TEMPORARY)
    except OSError as error:
        print(f'TAMA_EXOS_POLICY_FAILED: {type(error).__name__}', flush=True)


def require_json_object(data):
    def refuse(_):
        raise ValueError('not JSON')
    try:
        value = json.loads(data.decode(), parse_constant=refuse)
    except RecursionError:
        raise ValueError('nested too deeply') from None
    if not isinstance(value, dict):
        raise ValueError('not an object')


def read_exos_file(path, limit):
    """The bytes of a regular file, at most one more than `limit`, and its `stat`. None twice if
    there is no such file. exOS's own account can put anything in the place of its report, so
    this follows no link and waits for no pipe."""
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError as error:
        if error.errno in (errno.ENOENT, errno.ELOOP):
            return None, None
        raise
    try:
        status = os.fstat(descriptor)
        if not stat.S_ISREG(status.st_mode):
            return None, None
        with open(descriptor, 'rb', closefd=False) as stream:
            return stream.read(limit + 1), status
    finally:
        os.close(descriptor)


def exos_policy_in_image():
    """Whether exOS looks for a baseline. Nothing here ever makes the directory."""
    try:
        return stat.S_ISDIR(os.lstat(os.path.dirname(EXOS_POLICY)).st_mode)
    except FileNotFoundError:
        return False


def exos_group():
    try:
        return grp.getgrnam(EXOS_POLICY_GROUP).gr_gid
    except KeyError:
        raise OSError('no such group') from None


def exos_policy_report():
    """The exact bytes of exOS's report, or None. What they say is for the Mac to judge."""
    try:
        data, _ = read_exos_file(EXOS_POLICY_REPORT, EXOS_POLICY_REPORT_LIMIT)
        if data is None:
            return None
        if len(data) > EXOS_POLICY_REPORT_LIMIT:
            raise ValueError('too large')
        require_json_object(data)
        return data
    except (OSError, ValueError) as error:
        print(f'TAMA_EXOS_POLICY_REPORT_UNREADABLE: {type(error).__name__}', flush=True)
        return None


def describe_exos_policy(data, supported=True):
    """The answer to both requests, for these bytes of the file or None. The report goes into it
    as it is, because decoding and encoding it again could change it."""
    state = 'unsupported' if not supported else 'missing' if data is None else 'installed'
    result = {'state': state,
              'sha256': None if data is None else hashlib.sha256(data).hexdigest()}
    report = exos_policy_report() if supported else None
    return b'%s,"report":%s}' % (
        json.dumps(result, separators=(',', ':')).encode()[:-1], report or b'null')


def exos_policy():
    if not exos_policy_in_image():
        return describe_exos_policy(None, supported=False)
    # A longer file is cut, so it never has the hash of a baseline that the Mac sent.
    return describe_exos_policy(read_exos_file(EXOS_POLICY, EXOS_POLICY_LIMIT)[0])


def install_exos_policy(data):
    """Stores exactly these bytes, or does nothing if exOS can read them already. exOS sees the
    new file by itself, so nothing is ever restarted. It needs no seed: exOS starts with the
    seed, and then finds the baseline."""
    require_json_object(data)
    with exos_policy_lock:
        if not exos_policy_in_image():
            return describe_exos_policy(None, supported=False)
        group = exos_group()

        def allow(descriptor):
            os.fchown(descriptor, EXOS_POLICY_OWNER, group)
            os.fchmod(descriptor, EXOS_POLICY_MODE)
        present, status = read_exos_file(EXOS_POLICY, EXOS_POLICY_LIMIT)
        if present != data or (status.st_uid, status.st_gid, stat.S_IMODE(status.st_mode)) != (
                EXOS_POLICY_OWNER, group, EXOS_POLICY_MODE):
            replace_file(EXOS_POLICY, EXOS_POLICY_TEMPORARY, data, allow)
            print('TAMA_EXOS_POLICY_STORED', flush=True)
        return describe_exos_policy(data)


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
    send_answer(client, code, json.dumps(result, separators=(',', ':')).encode())


def send_answer(client, code, body):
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


def delivery(head):
    """The request line of an accepted delivery and its body's length, or None twice."""
    line, *headers = head.split(b'\r\n')
    fields = [(name.strip().lower(), value.strip()) for name, _, value in
              (header.partition(b':') for header in headers)]
    lengths = [value for name, value in fields if name == b'content-length']
    if line in EXOS_READS and not lengths:
        lengths = [b'0']
    if line not in (*EXOS_READS, *EXOS_DELIVERIES) or len(lengths) != 1 \
            or not re.fullmatch(rb'[0-9]{1,7}', lengths[0]) \
            or {name for name, _ in fields} & {b'transfer-encoding', b'upgrade', b'expect'}:
        return None, None
    return line, int(lengths[0])


def exos_delivery(client):
    request = read_request(client)
    if request is None:
        return
    head, _, body = request.partition(b'\r\n\r\n')
    line, length = delivery(head)
    if length is None or len(body) > length or (line in EXOS_READS and length):
        respond(client, '404 Not Found', {'error': 'unknown seed route'})
        return
    if line in EXOS_READS:
        EXOS_READS[line](client)
        return
    limit, error, answer = EXOS_DELIVERIES[line]
    if length > limit:
        respond(client, '413 Content Too Large', {'error': error})
        return
    while len(body) < length:
        chunk = client.recv(length - len(body))
        # One that ends early is none.
        if not chunk:
            return
        body += chunk
    answer(client, body)


def answer_exos_seed(client, body):
    try:
        code, result = '200 OK', install_exos_seed(body)
    except ValueError as error:
        code, result, failure = '400 Bad Request', {'error': 'invalid_seed'}, error
    except OtherHost as error:
        code, result, failure = '409 Conflict', {'error': 'other_host'}, error
    except subprocess.SubprocessError as error:
        code, result, failure = '503 Service Unavailable', {'error': 'exos_not_restarted'}, error
    except OSError as error:
        code, result, failure = '503 Service Unavailable', {'error': 'seed_not_installed'}, error
    if 'error' in result:
        # The kind only: the seed's contents never reach a log or an answer.
        print(f'TAMA_EXOS_SEED_REFUSED: {result["error"]} {type(failure).__name__}', flush=True)
    elif result['state'] == 'installed':
        print('TAMA_EXOS_SEED_INSTALLED', flush=True)
    respond(client, code, result)


def answer_exos_access(client, body):
    """The answer is the program's own. If there is none, the Mac reads health and sends again."""
    try:
        code, answer = deliver_exos_access(body)
    except (OSError, ValueError) as error:
        state = exos_access_state['value']['state']
        reason = 'access_absent' if state == 'absent' else 'access_unavailable'
        print(f'TAMA_EXOS_ACCESS_NOT_ANSWERED: {reason} {type(error).__name__}', flush=True)
        respond(client, '503 Service Unavailable', {'error': reason})
        return
    print(f'TAMA_EXOS_ACCESS_ANSWERED: {code}', flush=True)
    send_answer(client, f'{code} {http.client.responses.get(code, "Answer")}', answer)


def answer_exos_access_status(client):
    respond(client, '200 OK', refresh_exos_access())


def answer_exos_policy_status(client):
    try:
        answer = exos_policy()
    except OSError as error:
        refuse_exos_policy(client, '503 Service Unavailable', 'policy_unreadable', error)
        return
    send_answer(client, '200 OK', answer)


def answer_exos_policy(client, body):
    try:
        answer = install_exos_policy(body)
    except ValueError as error:
        refuse_exos_policy(client, '400 Bad Request', 'invalid_policy', error)
        return
    except OSError as error:
        refuse_exos_policy(client, '503 Service Unavailable', 'policy_not_stored', error)
        return
    send_answer(client, '200 OK', answer)


def refuse_exos_policy(client, code, reason, error):
    # The kind only: a baseline names projects.
    print(f'TAMA_EXOS_POLICY_REFUSED: {reason} {type(error).__name__}', flush=True)
    respond(client, code, {'error': reason})


# Everything that the seed port takes: requests without a body, and for each delivery its limit,
# the error for a longer one and what takes the body.
EXOS_READS = {EXOS_ACCESS_STATUS_REQUEST: answer_exos_access_status,
              EXOS_POLICY_STATUS_REQUEST: answer_exos_policy_status}
EXOS_DELIVERIES = {
    EXOS_SEED_REQUEST: (EXOS_SEED_LIMIT, 'seed_too_large', answer_exos_seed),
    EXOS_ACCESS_REQUEST: (EXOS_ACCESS_LIMIT, 'list_too_large', answer_exos_access),
    EXOS_POLICY_REQUEST: (EXOS_POLICY_LIMIT, 'policy_too_large', answer_exos_policy)}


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
    load_exos_seed()
    load_exos_policy()
    threading.Thread(target=watch_incus_package, daemon=True).start()
    threading.Thread(target=watch_exos_access, daemon=True).start()
    if os.path.lexists(EXOS_STATE_LIST):
        threading.Thread(target=watch_exos_state, daemon=True).start()
    for port, handler, ready in ((RELAY_PORT, flow_relay, relay_ready),
                                 (EXOS_RELAY_PORT, exos_relay, exos_ready),
                                 (INVENTORY_PORT, inventory, None),
                                 (EXOS_SEED_PORT, exos_delivery, None)):
        threading.Thread(target=run_or_exit, args=(port, handler, ready), daemon=True).start()
    # A failure specific to the optional port listener must not stop Incus or health.
    threading.Thread(target=serve, args=(PORT_RELAY_PORT, port_relay), daemon=True).start()
    run_or_exit(8444, health)


if __name__ == '__main__':
    main()
