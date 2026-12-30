"""The exOS datasets: what the storage step creates, checks, records and refuses.

A stand-in for ZFS keeps the pool in a file. It imitates only what the step uses, so nothing
here is evidence about real ZFS or a guest.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import test_storage_classification as classification

write_stub = classification.write_stub
GIB = 1024 ** 3
LIST = 'exos 900 1\nkeys 0 1\nexos-incus 901 1\n'
RECORD = 'exos=1,keys=1,exos-incus=1'

ZFS = '''#!%s
import json, os, shutil, signal, sys
fixture = os.environ['FIXTURE']
state_file = os.path.join(fixture, 'pool.json')
mounts = os.path.join(fixture, 'mounts')
command, *args = sys.argv[1:]
with open(os.path.join(fixture, 'calls'), 'a') as log:
    log.write(' '.join(['zfs', command, *args]) + '\\n')
if any(word in ' '.join([command, *args]) for word in os.environ.get('ZFS_FAILS', '').split(';') if word):
    sys.exit(1)
pool = json.load(open(state_file))

def number(value):
    return 0 if value in (None, 'none') else int(value)

def save():
    json.dump(pool, open(state_file, 'w'))

def mounted():
    return [line.split()[0] for line in open(mounts)]

changed = False
name = args[-1]
if command == 'get':
    key = args[-2]
    if name not in pool:
        sys.exit(1)
    value = pool[name].get(key, '-')
    if key in ('reservation', 'quota') and '-Hp' in args:
        value = number(value if value != '-' else None)
    print(value)
elif command == 'list':
    print('\\n'.join(sorted(pool)))
elif command in ('create', 'set'):
    pairs = [item for item in args[:-1] if item != '-o']
    values = dict(item.split('=', 1) for item in pairs)
    if command == 'create':
        if name in pool or os.path.dirname(name) not in pool:
            sys.exit(1)
        pool[name] = {'used': 0, 'available': 1 << 40}
        os.makedirs(os.path.join(fixture, 'data', name), mode=0o755)
    elif name not in pool:
        sys.exit(1)
    pool[name].update(values)
    save()
    changed = True
elif command == 'mount':
    if name == os.environ.get('ZFS_MOUNTS_NOTHING'):
        sys.exit(0)
    path = pool[name]['mountpoint']
    if name in mounted() or (os.path.isdir(path) and os.listdir(path)):
        sys.exit(1)
    if os.path.isdir(path):
        os.rmdir(path)
    os.symlink(os.path.join(fixture, 'data', name), path)
    with open(mounts, 'a') as table:
        table.write('%%s %%s zfs rw 0 0\\n' %% (name, path))
    changed = True
elif command == 'unmount':
    lines = [line for line in open(mounts) if line.split()[0] != name]
    open(mounts, 'w').writelines(lines)
    os.unlink(pool[name]['mountpoint'])
    os.mkdir(pool[name]['mountpoint'])
else:
    sys.exit(2)
if changed and os.environ.get('ZFS_STOPS_AFTER'):
    counter = os.path.join(fixture, 'steps')
    done = int(open(counter).read()) + 1 if os.path.exists(counter) else 1
    open(counter, 'w').write(str(done))
    if done == int(os.environ['ZFS_STOPS_AFTER']):
        os.kill(os.getppid(), signal.SIGKILL)
''' % sys.executable

# The numbers of the files, which a test cannot really set.
OWNERS = '''
owners=$FIXTURE/owners
key=$(cd "$(dirname "$target")" && cd "$(basename "$target")" && pwd -P)
'''


class ExosStorageTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        for path in ('bin', 'etc/tama-storage', 'run', 'var/lib/exos-seed', 'data'):
            (self.root / path).mkdir(parents=True)
        (self.root / 'etc/tama-storage/pool-guid').write_text('120\n')
        (self.root / 'calls').write_text('')
        (self.root / 'owners').write_text('')
        bin_dir = self.root / 'bin'
        (bin_dir / 'zfs').write_text(ZFS)
        (bin_dir / 'zfs').chmod(0o755)
        write_stub(bin_dir, 'zpool', 'echo "${POOL_GUID:-120}"\n')
        # How many calls came before each sync.
        write_stub(bin_dir, 'sync', 'wc -l < "$FIXTURE/calls" >> "$FIXTURE/syncs"\n')
        write_stub(bin_dir, 'chown', 'target=$2\n' + OWNERS + 'printf "%s %s\\n" "$key" "${1%%:*}" >> "$owners"\n'
                   'printf "chown %s %s\\n" "$1" "$2" >> "$FIXTURE/calls"\n')
        write_stub(bin_dir, 'stat', 'target=$3\n' + OWNERS + f'''
case $2 in
    %u) awk -v key="$key" '$1 == key {{ owner = $2 }} END {{ print owner + 0 }}' "$owners" ;;
    %a) {sys.executable} -c 'import os, sys; print("%o" % (os.stat(sys.argv[1]).st_mode & 0o777))' "$target" ;;
esac
''')
        self.pool(tama_data={'available': 30 * GIB})
        self.boot()
        self.image(LIST)

    # The parts of the fixture.

    def pool(self, tama_data=None):
        base = {'tama-data': {'available': 30 * GIB, **(tama_data or {})},
                'tama-data/metadata': {'mountpoint': '/var/lib/incus'},
                'tama-data/workloads': {'mountpoint': 'none'}}
        (self.root / 'pool.json').write_text(json.dumps(base))

    def change(self, name, **values):
        pool = json.loads((self.root / 'pool.json').read_text())
        pool[name].update({key.replace('_', '-'): value for key, value in values.items()})
        (self.root / 'pool.json').write_text(json.dumps(pool))

    def lose(self, name):
        pool = json.loads((self.root / 'pool.json').read_text())
        pool = {key: value for key, value in pool.items()
                if key != name and not key.startswith(name + '/')}
        (self.root / 'pool.json').write_text(json.dumps(pool))

    def dataset(self, name):
        return json.loads((self.root / 'pool.json').read_text()).get('tama-data/exos' + name)

    def record(self):
        return json.loads((self.root / 'pool.json').read_text())['tama-data'].get('tama:exos-state')

    def set_record(self, value):
        pool = json.loads((self.root / 'pool.json').read_text())
        pool['tama-data']['tama:exos-state'] = value
        (self.root / 'pool.json').write_text(json.dumps(pool))

    def image(self, text):
        (self.root / 'etc/macus-exos-state').write_text(text)

    def path(self, name):
        return self.root / 'var/lib' / name

    def boot(self, backend='zfs'):
        """The same or another root starts: nothing is mounted and /run is empty."""
        for entry in (self.root / 'var/lib').iterdir():
            if entry.is_symlink():
                entry.unlink()
                entry.mkdir()
        for entry in (self.root / 'run').iterdir():
            entry.unlink()
        (self.root / 'steps').unlink(missing_ok=True)
        (self.root / 'mounts').write_text('tama-data/metadata /var/lib/incus zfs rw 0 0\n')
        (self.root / 'run/tama-storage-backend').write_text(backend + '\n')

    def step(self, **extra):
        (self.root / 'calls').write_text('')
        env = dict(os.environ, PATH=f'{self.root / "bin"}:/usr/bin:/bin', FIXTURE=str(self.root),
                   TAMA_STORAGE_ROOT=str(self.root), TAMA_EXOS_BASE=str(self.root / 'var/lib'),
                   TAMA_PROC_MOUNTS=str(self.root / 'mounts'), **extra)
        result = subprocess.run(['sh', str(classification.SCRIPT), 'exos'], env=env, timeout=60)
        self.calls = (self.root / 'calls').read_text().splitlines()
        return result.returncode

    @property
    def changes(self):
        """Everything that changes the pool or a file in it. A mount does neither."""
        return [call for call in self.calls
                if not call.startswith(('zfs get', 'zfs list', 'zfs mount', 'zfs unmount'))]

    def result(self):
        file = self.root / 'run/tama-exos-state'
        return dict(line.split('=', 1) for line in file.read_text().splitlines()) if file.exists() else None

    def mounted(self):
        return {Path(line.split()[1]).name for line in (self.root / 'mounts').read_text().splitlines()
                if line.startswith('tama-data/exos/')}

    def owner(self, name):
        lines = [line.split() for line in (self.root / 'owners').read_text().splitlines()]
        return {path: number for path, number in lines}.get(str(self.root / 'data/tama-data/exos' / name))

    def assert_ready(self, record=RECORD, mounted=('exos', 'tama-exos', 'exos-incus')):
        self.assertEqual(self.result(), {'state': 'ready', 'record': record},
                         (self.root / 'var/log/tama-storage.log').read_text())
        self.assertEqual(self.record(), record)
        self.assertEqual(self.mounted(), set(mounted))

    def assert_refused(self, reason, code, record=None):
        expected = {'state': 'refused', 'reason': reason}
        if record is not None:
            expected['record'] = record
        self.assertEqual((code, self.result()), (1, expected))
        self.assertEqual(self.changes, [])
        self.assertEqual(self.mounted(), set())

    # First start and later ones.

    def test_a_first_start_creates_records_and_mounts_everything(self):
        self.assertEqual(self.step(), 0)
        self.assert_ready()
        parent = self.dataset('')
        self.assertEqual({key: parent[key] for key in ('mountpoint', 'canmount', 'devices', 'setuid', 'exec')},
                         {'mountpoint': 'none', 'canmount': 'off', 'devices': 'off', 'setuid': 'off', 'exec': 'off'})
        self.assertEqual((parent['reservation'], parent['quota']), (str(2 * GIB), str(8 * GIB)))
        for name, directory, number, room in (('exos', 'exos', '900', 'none'), ('keys', 'tama-exos', '0', 'none'),
                                              ('exos-incus', 'exos-incus', '901', str(64 * 1024 ** 2))):
            with self.subTest(name):
                dataset = self.dataset('/' + name)
                self.assertEqual(dataset['mountpoint'], str(self.path(directory)))
                self.assertEqual((dataset['canmount'], dataset['reservation']), ('noauto', room))
                self.assertEqual(self.owner(name), number)
                self.assertEqual(self.path(directory).stat().st_mode & 0o777, 0o700)
        # Nothing of Incus is named in a change, and nothing is ever destroyed.
        for call in self.changes:
            self.assertRegex(call, r'\Achown |tama-data/exos|zfs set tama:exos-state=\S+ tama-data\Z')

    def test_new_directories_are_on_disk_before_the_record_names_them(self):
        self.assertEqual(self.step(), 0)
        made = max(i for i, call in enumerate(self.calls) if call.startswith(('zfs create', 'chown')))
        named = self.calls.index(f'zfs set tama:exos-state={RECORD} tama-data')
        syncs = [int(count) for count in (self.root / 'syncs').read_text().split()]
        self.assertTrue(any(made < count <= named for count in syncs), (made, syncs, named))

    def test_a_second_start_changes_nothing(self):
        self.step()
        (self.path('exos') / 'exos.db').write_text('journal')
        self.boot()
        self.assertEqual(self.step(), 0)
        self.assert_ready()
        self.assertEqual(self.changes, [])
        self.assertEqual((self.path('exos') / 'exos.db').read_text(), 'journal')
        # Also if the step runs again in the same boot.
        self.assertEqual(self.step(), 0)
        self.assert_ready()
        self.assertEqual(self.changes, [])

    def test_another_root_adopts_the_state(self):
        self.step()
        (self.path('exos') / 'exos.db').write_text('journal')
        for entry in ('exos', 'tama-exos', 'exos-incus'):
            self.path(entry).unlink()
        self.boot()
        self.assertEqual(self.step(), 0)
        self.assert_ready()
        self.assertEqual((self.changes, (self.path('exos') / 'exos.db').read_text()), ([], 'journal'))

    def test_a_stop_after_any_step_is_continued(self):
        for steps in range(1, 40):
            with self.subTest(steps=steps):
                self.pool()
                subprocess.run(['rm', '-rf', str(self.root / 'data')], check=True)
                self.boot()
                stopped = self.step(ZFS_STOPS_AFTER=str(steps)) != 0
                if stopped:
                    # No result, so nobody takes the state for ready.
                    self.assertIsNone(self.result())
                    self.boot()
                    self.assertEqual(self.step(), 0)
                self.assert_ready()
                self.assertEqual([self.owner(name) for name in ('exos', 'keys', 'exos-incus')],
                                 ['900', '0', '901'])
                if not stopped:
                    # One parent, three datasets, three mounts and one record.
                    self.assertEqual(steps, 9)
                    return
        self.fail('the step never ran to its end')

    # Providers.

    def test_a_new_provider_gets_only_its_own_dataset(self):
        self.step()
        self.boot()
        self.image(LIST + 'exos-caddy 902 4\n')
        self.assertEqual(self.step(), 0)
        self.assert_ready(RECORD + ',exos-caddy=4', ('exos', 'tama-exos', 'exos-incus', 'exos-caddy'))
        self.assertEqual([call.split()[-1] for call in self.changes if 'create' in call],
                         ['tama-data/exos/exos-caddy'])

    def test_a_removed_provider_keeps_its_dataset_name_and_version(self):
        self.step()
        (self.path('exos-incus') / 'receipts.sqlite3').write_text('receipts')
        self.boot()
        self.image('exos 900 2\nkeys 0 1\n')
        self.assertEqual(self.step(), 0)
        self.assert_ready('exos=2,keys=1,exos-incus=1', ('exos', 'tama-exos'))
        self.assertIsNotNone(self.dataset('/exos-incus'))
        # It comes back with what it had.
        self.boot()
        self.image('exos 900 2\nkeys 0 1\nexos-incus 901 1\n')
        self.step()
        self.assertEqual((self.path('exos-incus') / 'receipts.sqlite3').read_text(), 'receipts')

    def test_a_refusal_also_unmounts_what_an_earlier_run_mounted(self):
        self.step()
        self.set_record('exos=2,keys=1,exos-incus=1')
        self.assert_refused('state_newer', self.step(), 'exos=2,keys=1,exos-incus=1')

    def test_a_problem_with_one_provider_stops_only_that_one(self):
        def owner():
            with (self.root / 'owners').open('a') as owners:
                owners.write(f'{self.root}/data/tama-data/exos/exos-incus 905\n')
        problems = {
            'state_missing': lambda: self.lose('tama-data/exos/exos-incus'),
            'state_newer': lambda: self.set_record('exos=1,keys=1,exos-incus=2'),
            'state_unsafe': owner,
            'root_state_present': lambda: (self.path('exos-incus') / 'file').write_text('root disk'),
        }
        for reason, cause in problems.items():
            with self.subTest(reason):
                self.setUp()
                self.step()
                self.boot()
                cause()
                record = self.record()
                self.assertEqual(self.step(), 0)
                self.assertEqual(self.result(), {'state': 'ready', 'record': record,
                                                 'refused': f'exos-incus:{reason}'})
                self.assertEqual((self.changes, self.mounted()), ([], {'exos', 'tama-exos'}))

    def test_a_refused_provider_that_cannot_be_unmounted_stops_exos(self):
        self.step()
        self.set_record('exos=1,keys=1,exos-incus=2')
        self.assertEqual(self.step(ZFS_FAILS='unmount tama-data/exos/exos-incus'), 1)
        self.assertEqual((self.result()['state'], self.result()['reason']), ('refused', 'mount_failed'))
        self.assertEqual(self.mounted(), {'exos-incus'})

    def test_a_mount_that_did_not_happen_is_not_believed(self):
        for again in (False, True):
            with self.subTest(again=again):
                self.setUp()
                if again:
                    self.step()
                    self.boot()
                self.assertEqual(self.step(ZFS_MOUNTS_NOTHING='tama-data/exos/exos-incus'), 0)
                self.assertEqual((self.result()['refused'], self.mounted()),
                                 ('exos-incus:mount_failed', {'exos', 'tama-exos'}))
                self.boot()
                self.assertEqual(self.step(ZFS_MOUNTS_NOTHING='tama-data/exos/exos'), 1)
                self.assertEqual((self.result()['reason'], self.mounted()), ('mount_failed', set()))

    def test_a_provider_without_room_does_not_stop_exos(self):
        self.step()
        self.boot()
        self.change('tama-data/exos', available=64 * 1024 ** 2 - 1)
        self.image(LIST + 'exos-caddy 902 1\n')
        self.assertEqual(self.step(), 0)
        self.assertEqual(self.result(), {'state': 'ready', 'record': RECORD, 'refused': 'exos-caddy:no_space'})
        self.assertEqual((self.changes, self.dataset('/exos-caddy')), ([], None))

    # Versions.

    def test_a_raised_version_is_on_record_before_anything_is_mounted(self):
        self.step()
        self.boot()
        self.image('exos 900 2\nkeys 0 1\nexos-incus 901 3\n')
        self.assertEqual(self.step(), 0)
        self.assert_ready('exos=2,keys=1,exos-incus=3')
        raised = self.calls.index('zfs set tama:exos-state=exos=2,keys=1,exos-incus=3 tama-data')
        self.assertLess(raised, min(i for i, call in enumerate(self.calls) if call.startswith('zfs mount')))
        self.assertEqual(len(self.changes), 1)

    def test_a_record_that_cannot_be_raised_stops_exos(self):
        self.step()
        self.boot()
        self.image('exos 900 2\nkeys 0 1\nexos-incus 901 1\n')
        self.assertEqual(self.step(ZFS_FAILS='set tama:'), 1)
        self.assertEqual(self.result(), {'state': 'refused', 'reason': 'mount_failed', 'record': RECORD})
        self.assertEqual((self.mounted(), self.record()), (set(), RECORD))

    def test_a_record_is_never_replaced_by_an_unusable_one(self):
        self.step()
        self.boot()
        # The program that joins the raised record gives nothing.
        write_stub(self.root / 'bin', 'paste', 'exit 1\n')
        self.assert_refused('mount_failed', self.step(), RECORD)
        self.assertEqual(self.record(), RECORD)

    def test_a_newer_state_is_refused(self):
        for record in ('exos=2,keys=1,exos-incus=1', 'exos=1,keys=10,exos-incus=1'):
            with self.subTest(record):
                self.setUp()
                self.step()
                self.boot()
                self.set_record(record)
                # The other version would rise, and must not.
                self.image('exos 900 1\nkeys 0 1\nexos-incus 901 5\n')
                self.assert_refused('state_newer', self.step(), record)

    # Lost and unsafe state.

    def test_lost_datasets_are_not_made_again(self):
        for name in ('/exos', '/keys', ''):
            with self.subTest(name):
                self.setUp()
                self.step()
                self.boot()
                self.lose('tama-data/exos' + name)
                self.assert_refused('state_missing', self.step(), RECORD)
                self.assertIsNone(self.dataset(name))

    def test_any_record_without_datasets_is_lost_state(self):
        # Also if it names nothing that this image has.
        self.set_record('exos-old=1')
        self.assert_refused('state_missing', self.step(), 'exos-old=1')

    def test_a_record_that_cannot_be_read_is_not_an_empty_one(self):
        self.step()
        self.boot()
        self.assert_refused('state_unsafe', self.step(ZFS_FAILS='get -H -o value tama:'))
        for record in ('', 'exos', 'exos=0', 'exos=01', 'exos=1,exos=2', 'exos=1,', 'exos=1,other=1', 'exos=1,exos-seed=1',
                       'exos=1=1', 'exos=1 keys=1', 'exos=1234567890', 'exos=1,keys=1\nexos-incus=1'):
            with self.subTest(record):
                self.boot()
                self.set_record(record)
                self.assert_refused('state_unsafe', self.step())

    def test_files_that_the_record_does_not_name_are_left_alone(self):
        self.step()
        (self.path('exos') / 'exos.db').write_text('journal')
        self.boot()
        self.set_record('-')
        self.assert_refused('state_unsafe', self.step())
        self.assertEqual((self.root / 'data/tama-data/exos/exos/exos.db').read_text(), 'journal')

    def test_an_unexpected_owner_or_mount_point_is_refused(self):
        for name, number in (('exos', 901), ('keys', 900)):
            with self.subTest(name):
                self.setUp()
                self.step()
                self.boot()
                with (self.root / 'owners').open('a') as owners:
                    owners.write(f'{self.root}/data/tama-data/exos/{name} {number}\n')
                self.assert_refused('state_unsafe', self.step(), RECORD)
                self.assertEqual(self.owner(name), str(number))
        self.setUp()
        self.step()
        self.boot()
        self.change('tama-data/exos/keys', mountpoint='/somewhere')
        self.assert_refused('state_unsafe', self.step(), RECORD)

    def test_a_directory_that_others_could_open_is_closed_again(self):
        self.step()
        self.boot()
        directory = self.root / 'data/tama-data/exos/keys'
        directory.chmod(0o755)
        self.assertEqual(self.step(), 0)
        self.assert_ready()
        self.assertEqual(directory.stat().st_mode & 0o777, 0o700)

    def test_files_on_the_root_disk_are_left_alone(self):
        for again in (False, True):
            for name in ('exos', 'tama-exos'):
                with self.subTest(name, again=again):
                    self.setUp()
                    if again:
                        self.step()
                        self.boot()
                    self.path(name).mkdir(exist_ok=True)
                    (self.path(name) / 'file').write_text('root disk')
                    self.assert_refused('root_state_present', self.step(), RECORD if again else None)
                    self.assertEqual((self.path(name) / 'file').read_text(), 'root disk')
        self.setUp()
        self.path('exos').symlink_to(self.root / 'elsewhere')
        self.assertEqual((self.step(), self.result()['reason'], self.changes), (1, 'root_state_present', []))

    def test_another_filesystem_in_place_is_refused(self):
        with (self.root / 'mounts').open('a') as mounts:
            mounts.write(f'tmpfs {self.path("exos")} tmpfs rw 0 0\n')
        self.assert_refused('state_unsafe', self.step())

    # Room.

    def test_a_pool_without_room_is_left_alone_until_there_is_some(self):
        self.pool({'available': 2 * GIB - 1})
        self.assert_refused('no_space', self.step())
        self.change('tama-data', available=2 * GIB)
        self.assertEqual(self.step(), 0)
        self.assert_ready()

    def test_room_is_set_again_only_if_it_differs(self):
        self.step()
        self.boot()
        # As an earlier version with smaller values left it, with 1.5 of 2 GiB used.
        self.change('tama-data/exos', reservation=GIB, quota=4 * GIB, used=GIB * 3 // 2)
        self.change('tama-data', available=GIB // 2 - 1)
        self.assertEqual((self.step(), self.result()['reason']), (1, 'no_space'))
        self.assertEqual(self.dataset('')['reservation'], GIB)
        self.change('tama-data', available=GIB // 2)
        self.assertEqual(self.step(), 0)
        self.assertEqual((self.dataset('')['reservation'], self.dataset('')['quota']), (str(2 * GIB), str(8 * GIB)))

    def test_a_limit_that_cannot_change_does_not_stop_exos(self):
        self.step()
        self.boot()
        self.change('tama-data/exos', quota=16 * GIB)
        self.assertEqual(self.step(ZFS_FAILS='set quota'), 0)
        self.assert_ready()

    def test_the_same_refusal_is_logged_once_and_a_killed_run_leaves_no_result(self):
        def logged():
            log = self.root / 'var/log/tama-storage.log'
            return log.read_text().count('TAMA_STORAGE_REFUSED: exos: no_space')
        self.pool({'available': GIB})
        for _ in range(3):
            self.assert_refused('no_space', self.step())
        self.assertEqual(logged(), 1)
        self.pool()
        self.assertNotEqual(self.step(ZFS_STOPS_AFTER='1'), 0)
        self.assertIsNone(self.result())

    # The host that the pool belongs to. Without a seed, as above, units do not start the step.

    def seed(self, host='host-1'):
        (self.root / 'var/lib/exos-seed/seed.json').write_text(json.dumps({'version': 1, 'host_id': host}))

    def host(self):
        return json.loads((self.root / 'pool.json').read_text())['tama-data'].get('tama:exos-host')

    def test_a_new_pool_gets_the_host_of_the_seed_before_any_state(self):
        self.seed()
        self.assertEqual(self.step(), 0)
        self.assert_ready()
        self.assertEqual(self.host(), 'host-1')
        self.assertEqual(self.changes[0], 'zfs set tama:exos-host=host-1 tama-data')
        self.boot()
        self.assertEqual(self.step(), 0)
        self.assert_ready()
        self.assertEqual(self.changes, [])

    def test_a_stop_after_any_step_never_leaves_state_without_a_host(self):
        self.seed()
        for steps in range(1, 40):
            with self.subTest(steps=steps):
                self.pool()
                subprocess.run(['rm', '-rf', str(self.root / 'data')], check=True)
                self.boot()
                stopped = self.step(ZFS_STOPS_AFTER=str(steps)) != 0
                self.assertEqual(self.host(), 'host-1')
                self.boot()
                self.assertEqual(self.step(), 0)
                self.assert_ready()
                if not stopped:
                    self.assertEqual(steps, 10)
                    return
        self.fail('the step never ran to its end')

    def assert_seeds_open_no_state(self, reason, changes):
        self.seed()
        self.step()
        (self.path('exos') / 'exos.db').write_text('journal')
        for name, change in changes.items():
            with self.subTest(name):
                # Also what an earlier run has mounted goes.
                self.seed()
                self.assertEqual(self.step(), 0)
                change()
                self.assert_refused(reason, self.step(), RECORD)
                self.assertEqual(self.host(), 'host-1')
        self.seed()
        self.assertEqual(self.step(), 0)
        self.assertEqual((self.path('exos') / 'exos.db').read_text(), 'journal')

    def test_the_seed_of_another_host_finds_no_state(self):
        self.assert_seeds_open_no_state('other_host', {
            'another host': lambda: self.seed('host-2'),
            'its start': lambda: self.seed('host'),
        })

    def test_a_seed_without_a_valid_host_is_not_taken_for_another_host(self):
        seed = self.root / 'var/lib/exos-seed/seed.json'
        whole = json.dumps({'version': 1, 'host_id': 'host-1'})
        texts = {'empty': '', 'truncated': whole[:-1], 'truncated in the host': whole[:-4], 'no object': '[]',
                 'no host': '{"version": 1}', 'null': '{"host_id": null}', 'a number': '{"host_id": 1}',
                 'an empty host': '{"host_id": ""}', 'a bad ID': '{"host_id": "a b"}',
                 'the word of ZFS for nothing': '{"host_id": "-"}', 'not ASCII': '{"host_id": "h\u00f6st"}'}
        self.assert_seeds_open_no_state('mount_failed', {
            'no seed': seed.unlink,
            **{name: lambda text=text: seed.write_text(text, encoding='utf-8') for name, text in texts.items()},
        })

    def test_a_pool_that_cannot_get_a_host_gets_no_state(self):
        for name, prepare, extra, reason, record in (
                ('a bad ID', lambda: self.seed('a b'), {}, 'mount_failed', None),
                ('the word of ZFS for nothing', lambda: self.seed('-'), {}, 'mount_failed', None),
                ('state of nobody', lambda: self.set_record(RECORD), {}, 'state_unsafe', RECORD),
                ('unreadable', lambda: None, {'ZFS_FAILS': 'tama:exos-host'}, 'state_unsafe', None),
                ('unwritable', lambda: None, {'ZFS_FAILS': 'set tama:exos-host'}, 'mount_failed', None)):
            with self.subTest(name):
                self.pool()
                self.boot()
                self.seed()
                prepare()
                if name == 'state of nobody':
                    pool = json.loads((self.root / 'pool.json').read_text())
                    pool['tama-data/exos'] = {}
                    (self.root / 'pool.json').write_text(json.dumps(pool))
                code = self.step(**extra)
                # A call that failed changed nothing.
                self.calls = [call for call in self.calls if name != 'unwritable' or 'set tama:exos-host' not in call]
                self.assert_refused(reason, code, record)
                self.assertIsNone(self.host())
                self.assertEqual(self.dataset('') is None, name != 'state of nobody')

    # The image and the storage under it.

    def test_a_bad_list_is_refused_as_a_whole(self):
        for text in ('', 'exos 900 1\n', 'keys 0 1\n', 'exos 900 1\nkeys 7 1\n', 'exos 0 1\nkeys 0 1\n',
                     LIST + 'exos-incus 902 1\n', LIST + 'exos-other 901 1\n', LIST + 'exos 903 1\n',
                     LIST + 'incus 902 1\n', LIST + 'exos-../x 902 1\n', LIST + 'exos-Big 902 1\n', LIST + 'exos- 902 1\n',
                     # The directory of the seed.
                     LIST + 'exos-seed 902 1\n',
                     LIST + 'exos-' + 'a' * 27 + ' 902 1\n', LIST + 'exos-x 0902 1\n', LIST + 'exos-x 65534 1\n',
                     LIST + 'exos-x -1 1\n', LIST + 'exos-x 902 0\n', LIST + 'exos-x 902 1.5\n', LIST + 'exos-x 902\n',
                     LIST + 'exos-x 902 1 2\n', LIST + 'exos-x  902 1\n', LIST + '\n', LIST + '# note\n',
                     LIST + ''.join(f'exos-x{i} {i + 910} 1\n' for i in range(30))):
            with self.subTest(text):
                self.image(text)
                self.assert_refused('state_unsafe', self.step())
                self.assertEqual(self.calls, [])

    def test_ext4_and_a_foreign_pool_are_refused(self):
        self.boot('ext4')
        self.assert_refused('unsupported_storage', self.step())
        self.assertEqual(self.calls, [])
        self.boot()
        self.assert_refused('mount_failed', self.step(POOL_GUID='121'))
        (self.root / 'run/tama-storage-backend').unlink()
        self.assert_refused('mount_failed', self.step())

    def test_an_image_without_the_list_has_no_result(self):
        (self.root / 'etc/macus-exos-state').unlink()
        self.assertEqual((self.step(), self.result(), self.calls), (1, None, []))

    def test_every_failing_call_ends_in_a_refusal(self):
        for call in ('list', 'create', 'mount', 'get -Hp', 'get -H -o value mountpoint'):
            for again in (False, True):
                with self.subTest(call, again=again):
                    self.setUp()
                    if again:
                        self.step()
                        self.boot()
                    code = self.step(ZFS_FAILS=call)
                    if again and call == 'create':
                        self.assertEqual(code, 0)
                        continue
                    if not again and call.endswith('mountpoint'):
                        self.assertEqual(code, 0)
                        continue
                    self.assertEqual((code, self.result()['state'], self.mounted()), (1, 'refused', set()))
                    # It passes by itself once the calls work.
                    if not call.endswith('mountpoint'):
                        self.boot()
                        self.assertEqual(self.step(), 0)
                        self.assert_ready()


if __name__ == '__main__':
    unittest.main()
