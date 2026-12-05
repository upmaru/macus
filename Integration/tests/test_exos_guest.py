"""exOS (NixOS, systemd) appliances: format-2 verification, bootstrap and the Incus guard."""
import hashlib
import importlib.util
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import unittest
from unittest import mock

GUEST = Path(__file__).resolve().parents[1] / 'guest'
BOOTSTRAP = GUEST / 'bootstrap.sh'
GUARD = GUEST / 'incus-guard.sh'
KERNEL = '6.18.65'
SYSTEM = '/nix/store/0123456789abcdfghijklmnpqrsvwxyz-nixos-system-tama-incus-26.05'
CLOSURE = hashlib.sha256(f'{SYSTEM}\n'.encode()).hexdigest()
RECORD = (
    'format=2\nappliance_id=exos-26.05-lts-1\nchannel=lts\nbase=exos\nnixos_release=26.05\n'
    f'system_path={SYSTEM}\nclosure_sha256={CLOSURE}\nkernel_release={KERNEL}\n'
)


def write_stub(directory, name, body):
    path = directory / name
    path.write_text('#!/bin/sh\n' + body)
    path.chmod(path.stat().st_mode | stat.S_IEXEC)


class ExosBootstrapTests(unittest.TestCase):
    def prepare(self, root):
        for path in ('etc', 'var/log', 'var/lib/incus', 'run/systemd/system', 'sys/fs/cgroup',
                     'etc/modprobe.d', 'usr/local/libexec'):
            (root / path).mkdir(parents=True, exist_ok=True)
        (root / 'etc/os-release').write_text('ID=nixos\nVERSION_ID="26.05"\n')
        (root / 'sys/fs/cgroup/cgroup.controllers').write_text('cpu\n')
        (root / 'run/tama-storage-backend').write_text('zfs\n')
        (root / 'var/lib/incus/.tama-preseed-pending').write_text('pending\n')
        (root / 'etc/macus-appliance-image').write_text(RECORD)
        (root / 'etc/macus-appliance-expected').write_text(RECORD)
        (root / 'etc/tama-zfs-qualified-kernel').write_text(KERNEL + '\n')
        (root / 'etc/hostid').write_bytes(bytes(4))
        (root / 'run/current-system').symlink_to(SYSTEM)
        shutil.copyfile(GUEST / 'verify-appliance-image.sh',
                        root / 'usr/local/libexec/tama-verify-appliance-image.sh')

    def run_boot(self, root, kernel=KERNEL):
        bin_dir = root / 'bin'
        bin_dir.mkdir(exist_ok=True)
        calls = root / 'calls'
        for name in ('modprobe', 'incus', 'rc-service', 'rc-update', 'dhcpcd', 'apk', 'poweroff',
                     'sysctl'):
            write_stub(bin_dir, name, f'printf "%s %s\\n" "{name}" "$*" >> "{calls}"\n')
        write_stub(bin_dir, 'systemctl', f'''
printf "systemctl %s\\n" "$*" >> "{calls}"
if [ "$1 $2" = "start tama-storage.service" ]; then
    test -e "{root}/var/lib/tama-guest/enabled" || exit 9
    test ! -e "{root}/storage-fails" || exit 1
fi
''')
        write_stub(bin_dir, 'ip', 'printf "%s\\n" "default via 192.168.64.1 dev eth0"\n')
        write_stub(bin_dir, 'uname', f'if [ "$1" = -r ]; then printf "%s\\n" "{kernel}"; fi\n')
        write_stub(bin_dir, 'seq', 'printf "1\\n"\n')
        write_stub(bin_dir, 'storage', f'printf "storage %s\\n" "$*" >> "{calls}"\n')
        write_stub(bin_dir, 'guard', f'printf "guard %s\\n" "$*" >> "{calls}"\n')
        env = dict(os.environ, PATH=f'{bin_dir}:/usr/bin:/bin', TAMA_BOOT_ROOT=str(root),
                   TAMA_STORAGE_SCRIPT=str(bin_dir / 'storage'),
                   TAMA_INCUS_GUARD=str(bin_dir / 'guard'))
        result = subprocess.run(['sh', str(BOOTSTRAP)], env=env, text=True, capture_output=True)
        return result, calls.read_text() if calls.exists() else ''

    def test_verifies_then_enables_units_in_order(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.prepare(root)
            result, calls = self.run_boot(root)
            output = result.stdout + result.stderr
            self.assertEqual(result.returncode, 0, output + calls)
            self.assertIn('TAMA_EXOS_PROVISIONING', output)
            self.assertLess(output.index('stage=image state=verified'), output.index('stage=storage'))
            self.assertLess(output.index('stage=storage'), output.index('stage=incus'))
            self.assertEqual((root / 'var/lib/tama-guest/enabled').read_text(), 'verified\n')
            self.assertLess(calls.index('systemctl start tama-storage.service'), calls.index('guard ensure'))
            self.assertIn('incus admin init --preseed', calls)
            self.assertLess(calls.index('guard ensure'), calls.index('systemctl start tama-bridge.service'))
            for openrc in ('rc-service', 'rc-update', 'dhcpcd', 'apk ', 'sysctl', 'poweroff'):
                self.assertNotIn(openrc, calls)
            self.assertEqual((root / 'var/log/tama-appliance-packages.txt').read_text(), SYSTEM + '\n')
            self.assertIn('TAMA_BOOTSTRAP_READY', output)
            self.assertTrue((root / 'var/lib/tama-bootstrap-complete').is_file())

    def test_later_boot_exits_once_complete(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.prepare(root)
            (root / 'var/lib/tama-bootstrap-complete').write_text('complete\n')
            result, calls = self.run_boot(root)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('TAMA_BOOTSTRAP_ALREADY_COMPLETE', result.stdout)
            self.assertNotIn('systemctl', calls)

    def test_storage_refusal_keeps_incus_down(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.prepare(root)
            (root / 'storage-fails').write_text('')
            (root / 'var/log/tama-storage.log').write_text('TAMA_STORAGE_REFUSED: test\n')
            result, calls = self.run_boot(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('MACUS_OBSERVATION v1 stage=failed code=storage_refused\n', result.stderr)
            self.assertNotIn('guard ensure', calls)
            self.assertNotIn('tama-bridge', calls)

    def test_image_mismatch_stops_before_enabling(self):
        cases = {
            'system': lambda root: ((root / 'run/current-system').unlink(),
                                    (root / 'run/current-system').symlink_to(SYSTEM + '-other')),
            'hostid': lambda root: (root / 'etc/hostid').write_bytes(b'\x12\x34\x56\x78'),
            'record': lambda root: (root / 'etc/macus-appliance-image').write_text(
                RECORD.replace('channel=lts', 'channel=stable')),
            'kernel': lambda root: (root / 'etc/tama-zfs-qualified-kernel').write_text('7.3.6\n'),
        }
        for case, change in cases.items():
            with self.subTest(case=case), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                self.prepare(root)
                change(root)
                result, calls = self.run_boot(root)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('stage=failed code=image_mismatch', result.stderr)
                self.assertFalse((root / 'var/lib/tama-guest/enabled').exists())
                self.assertNotIn('systemctl', calls)

    def test_absent_hostid_is_also_host_id_zero(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.prepare(root)
            (root / 'etc/hostid').unlink()
            result, _ = self.run_boot(root)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_exos_root_without_record_is_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.prepare(root)
            (root / 'etc/macus-appliance-image').unlink()
            (root / 'etc/macus-appliance-expected').unlink()
            result, calls = self.run_boot(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('stage=failed code=image_mismatch', result.stderr)
            self.assertNotIn('systemctl', calls)


SYSTEMCTL = '''#!/bin/sh
printf 'systemctl %s\\n' "$*" >> "$FIXTURE/calls"
state=$(cat "$FIXTURE/svc")
case $1 in
    show) case $state in
            ready | notready) echo active ;;
            crashed) echo failed ;;
            *) echo inactive ;;
        esac ;;
    reset-failed) echo stopped > "$FIXTURE/svc" ;;
    start)
        outcome=$(sed -n 1p "$FIXTURE/launches" 2>/dev/null)
        sed -i.bak 1d "$FIXTURE/launches" 2>/dev/null || true
        case ${outcome:-ok} in
            ok) echo ready > "$FIXTURE/svc" ;;
            crash) echo crashed > "$FIXTURE/svc" ;;
        esac ;;
esac
'''

INCUS = '''#!/bin/sh
printf 'incus %s\\n' "$*" >> "$FIXTURE/calls"
[ "$1 $2" = "admin waitready" ] && [ "$(cat "$FIXTURE/svc")" = ready ]
'''

JOURNALCTL = '''#!/bin/sh
printf 'journalctl %s\\n' "$*" >> "$FIXTURE/calls"
printf 'level=info msg=starting\\npanic: boom\\ngoroutine 1 [running]:\\n'
'''


class ExosIncusGuardTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        bin_dir = self.root / 'bin'
        bin_dir.mkdir()
        for name, body in (('systemctl', SYSTEMCTL), ('incus', INCUS), ('journalctl', JOURNALCTL),
                           ('sleep', '#!/bin/sh\nexit 0\n')):
            (bin_dir / name).write_text(body)
            (bin_dir / name).chmod(0o755)
        (self.root / 'run/systemd/system').mkdir(parents=True)
        (self.root / 'console').write_text('')
        (self.root / 'calls').write_text('')
        self.env = dict(os.environ, PATH=f'{bin_dir}:/usr/bin:/bin', FIXTURE=str(self.root),
                        TAMA_BOOT_ROOT=str(self.root), TAMA_CONSOLE=str(self.root / 'console'))

    def tearDown(self):
        self.directory.cleanup()

    def guard(self, state, launches=()):
        (self.root / 'svc').write_text(state + '\n')
        (self.root / 'launches').write_text(''.join(line + '\n' for line in launches))
        return subprocess.run(['sh', str(GUARD), 'ensure'], env=self.env, text=True,
                              capture_output=True, timeout=30)

    def calls(self):
        return (self.root / 'calls').read_text().splitlines()

    def test_starts_a_stopped_daemon_through_systemd(self):
        result = self.guard('stopped')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('systemctl start --no-block incus.service', self.calls())
        self.assertIn('incus admin waitready --timeout 5', self.calls())
        self.assertFalse(any(call.startswith('rc-service') for call in self.calls()))

    def test_recovers_a_crash_and_copies_the_journal(self):
        result = self.guard('crashed', launches=['ok'])
        self.assertEqual(result.returncode, 0, result.stderr)
        console = (self.root / 'console').read_text()
        self.assertIn('TAMA_INCUSD_CRASHED state=crashed restart=1/2', console)
        self.assertIn('incusd| panic: boom', console)
        self.assertIn('TAMA_INCUSD_RECOVERED restarts=1', console)
        self.assertLess(self.calls().index('systemctl reset-failed incus.service'),
                        self.calls().index('systemctl start --no-block incus.service'))

    def test_exhausted_restarts_fail_with_incus_crashed(self):
        result = self.guard('crashed', launches=['crash', 'crash'])
        self.assertNotEqual(result.returncode, 0)
        console = (self.root / 'console').read_text()
        self.assertIn('MACUS_OBSERVATION v1 stage=failed code=incus_crashed', console)
        self.assertEqual(self.calls()[-1].split(' ')[0:2], ['systemctl', 'reset-failed'])


BRIDGE_SPEC = importlib.util.spec_from_file_location('exos_bridge', GUEST / 'bridge.py')
bridge = importlib.util.module_from_spec(BRIDGE_SPEC)
BRIDGE_SPEC.loader.exec_module(bridge)


class ExosIncusPackageTests(unittest.TestCase):
    def package(self, target):
        with mock.patch.object(bridge.os.path, 'realpath', return_value=target):
            return bridge.read_nix_incus_package()

    def test_reads_the_version_from_the_store_path(self):
        for name, version in (
            ('incus-lts-7.0.2-unstable-2026-11-27', '7.0.2-unstable-2026-11-27'),
            ('incus-7.7.0', '7.7.0'),
            ('incus-lts-client-7.0.2', '7.0.2'),
        ):
            with self.subTest(name=name):
                target = f'/nix/store/0123456789abcdfghijklmnpqrsvwxyz-{name}/bin/incus'
                self.assertEqual(self.package(target), version)

    def test_unknown_layouts_are_unknown(self):
        for target in ('/usr/bin/incus', '/nix/store/short-incus-7.0.2/bin/incus',
                       '/nix/store/0123456789abcdfghijklmnpqrsvwxyz-lxc-7.0.0/bin/incus'):
            with self.subTest(target=target):
                self.assertIsNone(self.package(target))


if __name__ == '__main__':
    unittest.main()
