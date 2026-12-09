"""The private Caddy protocol with simulated systemd, configuration and TLS."""
import importlib.util
import json
from pathlib import Path
import socket
import unittest
from unittest import mock

MODULE = Path(__file__).resolve().parents[1] / 'guest' / 'tama_ingress.py'
spec = importlib.util.spec_from_file_location('tama_ingress', MODULE)
ingress = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ingress)


class GuestIngressTests(unittest.TestCase):
    def call(self, request, size=None):
        if not isinstance(request, bytes):
            request = json.dumps(request).encode()
        client, server = socket.socketpair()
        with client, server:
            client.sendall(ingress.FRAME.pack(len(request) if size is None else size) + request)
            client.shutdown(socket.SHUT_WR)
            ingress.control(server)
            server.shutdown(socket.SHUT_WR)
            with client.makefile('rb') as reader:
                length, = ingress.FRAME.unpack(reader.read(ingress.FRAME.size))
                result = json.loads(reader.read(length))
                self.assertEqual(reader.read(), b'')
                return result

    def test_apply_confirms_caddy_config_and_tls_then_reports_opaque_generation(self):
        routes = [{'host': 'api.macus.internal', 'port': 55000},
                  {'host': 'www.example.macus.internal', 'port': 55001}]
        applied = ingress.configuration(routes)
        with mock.patch.object(ingress, 'service_state',
                               side_effect=[b'inactive', b'active', b'active']), \
                mock.patch.object(ingress, 'systemctl') as service, \
                mock.patch.object(ingress, 'read_config',
                                  side_effect=[ingress.BOOT_CONFIG, applied]), \
                mock.patch.object(ingress, 'admin') as admin, \
                mock.patch.object(ingress, 'public_ca', return_value=('public', 'trust')), \
                mock.patch.object(ingress, 'wait_for_tls') as tls:
            result = self.call({'op': 'apply', 'routes': routes[::-1]})
        self.assertEqual(result, ingress.success(routes))
        self.assertEqual(service.call_args.args[0], ['start'])
        self.assertEqual(admin.call_args.args[:2], ('POST', '/load'))
        self.assertEqual(json.loads(admin.call_args.args[3]), applied)
        self.assertEqual(tls.call_args.args[:2], (routes, 'trust'))
        self.assertEqual(applied['admin'], ingress.BOOT_CONFIG['admin'])
        self.assertEqual(applied['apps']['pki']['certificate_authorities']['local'],
                         {'install_trust': False})
        self.assertEqual(applied['apps']['tls']['automation']['policies'],
                         [{'issuers': [{'module': 'internal', 'ca': 'local'}]}])
        server = applied['apps']['http']['servers']['ingress']
        self.assertEqual(server['listen'], ['127.0.0.1:8444'])
        self.assertEqual(server['protocols'], ['h1', 'h2'])
        self.assertEqual(server['automatic_https'], {'disable_redirects': True})
        self.assertEqual(server['tls_connection_policies'], [{}])
        self.assertEqual(server['routes'][0]['match'], [{'host': ['api.macus.internal']}])
        self.assertEqual(server['routes'][0]['handle'][0]['upstreams'],
                         [{'dial': '127.0.0.1:55000'}])

    def test_rejects_illegal_or_ambiguous_requests_without_touching_systemd(self):
        valid = {'host': 'app.macus.internal', 'port': 55000}
        invalid = [
            b'{"op":"status","op":"stop"}',
            {'op': 'shell'},
            {'op': 'stop', 'service': 'incus'},
            {'op': 'apply', 'routes': [valid, valid]},
            {'op': 'apply', 'routes': [dict(valid, host='*.macus.internal')]},
            {'op': 'apply', 'routes': [dict(valid, host='app.Macus.internal')]},
            {'op': 'apply', 'routes': [dict(valid, host='macus.internal')]},
            {'op': 'apply', 'routes': [dict(valid, host='app.macus.internal.')]},
            {'op': 'apply', 'routes': [dict(valid, port=True)]},
            {'op': 'apply', 'routes': [dict(valid, port=8444)]},
            {'op': 'apply', 'routes': [dict(valid, port=65536)]},
            {'op': 'apply', 'routes': [dict(valid, upstream='127.0.0.2')]},
        ]
        with mock.patch.object(ingress, 'systemctl') as systemctl:
            for request in invalid:
                with self.subTest(request=request):
                    self.assertEqual(self.call(request), {'ok': False, 'error': 'invalid'})
            self.assertEqual(self.call(b'', ingress.LIMIT + 1),
                             {'ok': False, 'error': 'invalid'})
        systemctl.assert_not_called()

    def test_refuses_a_foreign_unit_before_mutating_it(self):
        different_unit = b'LoadState=loaded\nUser=caddy\nRuntimeDirectory=caddy\nActiveState=active\n'
        with mock.patch.object(ingress, 'systemctl', return_value=different_unit) as systemctl:
            self.assertEqual(self.call({'op': 'stop'}), {'ok': False, 'error': 'unavailable'})
            self.assertEqual(systemctl.call_count, 1)
            self.assertEqual(systemctl.call_args.args[0][0], 'show')

    def test_stop_verifies_inactive_and_status_does_not_start_caddy(self):
        with mock.patch.object(ingress, 'service_state', return_value=b'inactive'), \
                mock.patch.object(ingress, 'systemctl') as service:
            self.assertEqual(self.call({'op': 'status'}), ingress.success())
            service.assert_not_called()
        with mock.patch.object(ingress, 'service_state', side_effect=[b'active', b'inactive']), \
                mock.patch.object(ingress, 'systemctl') as service:
            self.assertEqual(self.call({'op': 'stop'}), ingress.success())
            self.assertEqual(service.call_args.args[0], ['stop'])

    def test_apply_refuses_unconfirmed_and_conflicting_configurations(self):
        requested = {'op': 'apply', 'routes': [{'host': 'app.macus.internal', 'port': 55000}]}
        with mock.patch.object(ingress, 'service_state', return_value=b'active'), \
                mock.patch.object(ingress, 'read_config', return_value=ingress.BOOT_CONFIG), \
                mock.patch.object(ingress, 'admin', side_effect=ingress.Refused('conflict')):
            self.assertEqual(self.call(requested), {'ok': False, 'error': 'conflict'})
        with mock.patch.object(ingress, 'service_state', return_value=b'active'), \
                mock.patch.object(ingress, 'read_config', return_value=ingress.BOOT_CONFIG), \
                mock.patch.object(ingress, 'admin'), \
                mock.patch.object(ingress, 'wait_for_tls') as tls:
            self.assertEqual(self.call(requested), {'ok': False, 'error': 'unavailable'})
            tls.assert_not_called()

    def test_status_reads_sorted_generation_and_ca_returns_only_the_root(self):
        routes = [{'host': 'test.macus.internal', 'port': 50000}]
        config = ingress.configuration(routes)
        with mock.patch.object(ingress, 'service_state', return_value=b'active'), \
                mock.patch.object(ingress, 'read_config', return_value=config), \
                mock.patch.object(ingress, 'public_ca', return_value=('root cert', object())):
            self.assertEqual(self.call({'op': 'status'}), ingress.success(routes))
            self.assertEqual(self.call({'op': 'ca'}), {'ok': True, 'pem': 'root cert'})
        config['apps']['http']['servers']['ingress']['listen'] = ['0.0.0.0:8444']
        with mock.patch.object(ingress, 'service_state', return_value=b'active'), \
                mock.patch.object(ingress, 'read_config', return_value=config), \
                mock.patch.object(ingress, 'public_ca') as ca:
            self.assertEqual(self.call({'op': 'ca'}), {'ok': False, 'error': 'unavailable'})
            ca.assert_not_called()
