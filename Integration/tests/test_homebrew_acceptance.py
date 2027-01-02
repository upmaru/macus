import importlib.util
from contextlib import closing
from pathlib import Path
import http.server
import socketserver
import sqlite3
import subprocess
import sys
import tempfile
import threading
import unittest
import hashlib
import json
import os
import plistlib
from urllib.parse import parse_qs, urlsplit
from unittest.mock import patch

FILE = Path(__file__).resolve().parents[1] / "scripts/homebrew-acceptance.py"
SPEC = importlib.util.spec_from_file_location("homebrew_acceptance", FILE)
acceptance = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(acceptance)


class HomebrewAcceptanceTests(unittest.TestCase):
    def test_isolated_state_gets_its_own_gateway_port(self):
        with tempfile.TemporaryDirectory() as root:
            state = Path(root) / 'state'
            port = acceptance.isolated_gateway_port(state)
            self.assertNotEqual(port, 8443)
            config = json.loads((state / 'server/gateway.json').read_text())
            self.assertEqual(config, {'schema_version': 1, 'port': port})
            self.assertEqual(acceptance.isolated_gateway_port(state), port)
            (state / 'server/gateway.json').write_text(json.dumps({'schema_version': 1, 'port': 8443}))
            with self.assertRaises(SystemExit):
                acceptance.isolated_gateway_port(state)

    def test_retry_completes_owned_marker_without_duplicate_launch(self):
        state = Path('/tmp/owned-test/state')
        value = {'name': 'macus-brew-marker', 'status': 'Running',
                 'config': {'user.macus.homebrew-acceptance': hashlib.sha256(str(state).encode()).hexdigest()}}
        with patch.object(acceptance, 'execute', side_effect=[json.dumps([value]), '']) as command:
            acceptance.ensure_marker('/incus', 'macus-brew:macus-brew-marker', {}, {}, state)
            calls = [args.args[0] for args in command.call_args_list]
            self.assertEqual(calls[0], ['/incus', 'list', 'macus-brew:', '--format=json'])
            self.assertFalse(any('launch' in call for call in calls))
            self.assertEqual(calls[-1][1], 'exec')
        value['config'] = {}
        with patch.object(acceptance, 'execute', return_value=json.dumps([value])) as command:
            with self.assertRaisesRegex(ValueError, 'unrelated'):
                acceptance.ensure_marker('/incus', 'macus-brew:macus-brew-marker', {}, {}, state)
            self.assertEqual(command.call_count, 1)

    def test_resume_requires_stop_unload_and_new_candidate(self):
        with self.assertRaisesRegex(ValueError, 'stop and unload'):
            acceptance.require_upgrade({'checks': {}}, {'version': 'new'})
        report = {'checks': {'stopped_and_unloaded': True}, 'stopped_version': 'old'}
        with self.assertRaisesRegex(ValueError, 'different installed'):
            acceptance.require_upgrade(report, {'version': 'old'})
        acceptance.require_upgrade(report, {'version': 'new'})

    def test_launchd_label_matches_platform_aliases(self):
        self.assertEqual(acceptance.service_label(Path('/private/tmp/macus-brew/state')),
                         acceptance.service_label(Path('/tmp/macus-brew/state')))
        self.assertEqual(acceptance.service_label(Path('/private/var/macus-brew/state')),
                         acceptance.service_label(Path('/var/macus-brew/state')))
        self.assertNotEqual(acceptance.service_label(Path('/tmp/macus-brew/state')),
                            acceptance.service_label(Path('/tmp/other/state')))

    def test_refuses_without_opt_in_before_creating_state(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
            root = Path(directory) / "fresh"
            result = subprocess.run([sys.executable, str(FILE), "--root", str(root),
                "--candidate", "/missing", "--phase", "start"], capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("explicit --opt-in --hardware", result.stderr)
            self.assertFalse(root.exists())

    def test_refuses_ordinary_existing_and_relative_roots(self):
        with self.assertRaises(ValueError):
            acceptance.fixture_paths(Path.home(), first=True)
        with self.assertRaises(ValueError):
            acceptance.fixture_paths(Path("relative"), first=True)
        with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
            root = Path(directory)
            (root / "sentinel").write_text("preserve")
            with self.assertRaises(ValueError):
                acceptance.fixture_paths(root, first=True)
            self.assertEqual((root / "sentinel").read_text(), "preserve")

    def test_refuses_symlink_state_client_and_report(self):
        for name in ("state", "client", "hardware.json"):
            with self.subTest(name=name), tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
                root = Path(directory)
                (root / name).symlink_to(root / "outside")
                with self.assertRaisesRegex(ValueError, "symlink"):
                    acceptance.fixture_paths(root)


    def fixture(self, root):
        """An isolated state after start: disks, settings, credentials, both owned plists and a client."""
        state, client = root / "state", root / "client"
        for name in acceptance.DISKS + acceptance.SETTINGS + acceptance.CREDENTIALS:
            (state / name).parent.mkdir(parents=True, exist_ok=True)
            (state / name).write_bytes(f"secret-{hashlib.sha256(name.encode()).hexdigest()}".encode())
        (state / "server/endpoint.json").write_text('{"pid": 1}')
        (client / "servercerts").mkdir(parents=True)
        for name in ("config.yml", "client.crt", "client.key", "servercerts/macus-brew.crt"):
            (client / name).write_text(f"secret-{hashlib.sha256(name.encode()).hexdigest()}")
        runtime, server = acceptance.service_labels(state)
        (state / "launchd").mkdir()
        self.plist(state, runtime, {"ProgramArguments": ["/brew/opt/macus/bin/macus", "serve", "--state-dir", str(state)]})
        self.plist(state, server, {"ProgramArguments": ["/brew/opt/macus/libexec/macus/bin/macus", "start"],
                                   "EnvironmentVariables": {"MACUS_STATE_DIR": str(state), "MACUS_EXPECTED_REVISION": "a" * 40}})
        (state / "launchd/com.example.other.plist").write_bytes(plistlib.dumps({"Label": "com.example.other"}))
        return state, client, (runtime, server)

    def plist(self, state, label, data):
        (state / "launchd" / f"{label}.plist").write_bytes(plistlib.dumps({"Label": label, **data}))

    def stop(self, state, client, labels, transition, status="stopped"):
        report = {"checks": {}}
        replies = {"status": json.dumps({"state": status})}
        commands = []

        def execute(arguments, env, report_):
            commands.append(arguments)
            return replies["status"] if arguments[-1] == "status" else ""

        with patch.object(acceptance, "execute", side_effect=execute), \
                patch.object(acceptance, "loaded", return_value=True), \
                patch.object(acceptance, "wait_unloaded"):
            acceptance.stop_and_unload("/brew/opt/macus/bin/macus", state, client, labels, transition, {}, report)
        return report, commands

    def test_both_labels_share_the_state_hash(self):
        runtime, server = acceptance.service_labels(Path("/tmp/macus-brew/state"))
        self.assertEqual(runtime, acceptance.service_label(Path("/tmp/macus-brew/state")))
        self.assertEqual(server, runtime.replace("com.upmaru.macus.", "com.upmaru.macus.server."))

    def test_stop_unloads_the_server_then_the_runtime_and_removes_only_owned_plists(self):
        for transition, removed in (("upgrade", {1}), ("removal", {0, 1})):
            with self.subTest(transition=transition), tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
                state, client, labels = self.fixture(Path(directory))
                report, commands = self.stop(state, client, labels, transition)
                bootouts = [arguments[-1].rsplit("/", 1)[1] for arguments in commands if "bootout" in arguments]
                self.assertEqual(bootouts, [labels[1], labels[0]])
                self.assertEqual([arguments[-1] for arguments in commands[:2]], ["stop", "status"])
                for index, label in enumerate(labels):
                    self.assertEqual((state / "launchd" / f"{label}.plist").exists(), index not in removed)
                self.assertTrue((state / "launchd/com.example.other.plist").exists())
                self.assertEqual((report["transition"], report["checks"]["stopped_and_unloaded"]), (transition, True))
                # Retention evidence never carries a secret or a plain digest of one.
                text = json.dumps(report)
                for name in ("server/gateway.key", "server/local-cli.token", "client/client.key"):
                    path = state / name if name.startswith("server") else client / name.removeprefix("client/")
                    self.assertNotIn(path.read_text(), text)
                    self.assertNotIn(hashlib.sha256(path.read_bytes()).hexdigest(), text)
                self.assertNotIn("server/endpoint.json", report["retained"]["content"])
                self.assertIn("client/servercerts/macus-brew.crt", report["retained"]["content"])

    def test_owned_plists_match_the_standardized_state_path(self):
        """macus records /private/tmp states as /tmp: those plists are this state's own."""
        with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
            state, client, labels = self.fixture(Path(directory))
            self.assertTrue(str(state).startswith("/private/tmp/"))
            recorded = acceptance.standardized(state)
            self.assertEqual(recorded, str(state).removeprefix("/private"))
            self.plist(state, labels[0], {"ProgramArguments": ["/brew/opt/macus/bin/macus", "serve",
                                                               "--state-dir", recorded]})
            self.plist(state, labels[1], {"ProgramArguments": ["/brew/opt/macus/libexec/macus/bin/macus", "start"],
                                          "EnvironmentVariables": {"MACUS_STATE_DIR": recorded}})
            for label in labels:
                self.assertIsNotNone(acceptance.owned_plist(state, label))
            self.plist(state, labels[1], {"EnvironmentVariables": {"MACUS_STATE_DIR": "/tmp/other/state"}})
            with self.assertRaisesRegex(ValueError, "not this state"):
                acceptance.owned_plist(state, labels[1])

    def test_stop_refuses_a_running_runtime_or_a_foreign_plist_before_unloading(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
            state, client, labels = self.fixture(Path(directory))
            with self.assertRaisesRegex(ValueError, "did not stop"):
                self.stop(state, client, labels, "upgrade", status="running")
            self.plist(state, labels[1], {"EnvironmentVariables": {"MACUS_STATE_DIR": "/other/state"}})
            with self.assertRaisesRegex(ValueError, "not this state"):
                self.stop(state, client, labels, "upgrade")
            self.assertTrue(all((state / "launchd" / f"{label}.plist").exists() for label in labels))

    def test_transitions_must_retain_disks_settings_credentials_and_client(self):
        def replaced_disk(state, client):
            disk = state / "runtime/data.raw"
            copy = disk.with_suffix(".new")
            copy.write_bytes(disk.read_bytes())
            os.replace(copy, disk)

        changes = {
            "replaced disk": replaced_disk,
            "resized disk": lambda state, client: (state / "runtime/root.raw").write_bytes(b"grown root disk"),
            "settings": lambda state, client: (state / "config.json").write_text("{}"),
            "gateway key": lambda state, client: (state / "server/gateway.key").write_text("new key"),
            "gateway certificate": lambda state, client: (state / "server/gateway.crt").write_text("new certificate"),
            "token removed": lambda state, client: (state / "server/local-cli.token").unlink(),
            "trust": lambda state, client: (state / "server/trusted-certificates.json").write_text("[]"),
            "client certificate": lambda state, client: (client / "client.crt").write_text("other"),
            "remote": lambda state, client: (client / "servercerts/macus-brew.crt").unlink(),
        }
        with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
            state, client, labels = self.fixture(Path(directory))
            report, _ = self.stop(state, client, labels, "upgrade")
            # A booted guest rewrites its disks in place, and every start rewrites endpoint.json.
            with (state / "runtime/data.raw").open("r+b") as disk:
                disk.write(b"D")
            (state / "server/endpoint.json").write_text('{"pid": 2}')
            (client / "cache").mkdir()
            acceptance.require_retained(report, state, client)
        for label, change in changes.items():
            with self.subTest(change=label), tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
                state, client, labels = self.fixture(Path(directory))
                report, _ = self.stop(state, client, labels, "upgrade")
                change(state, client)
                with self.assertRaisesRegex(ValueError, "did not retain|no server|no gateway"):
                    acceptance.require_retained(report, state, client)
        with self.assertRaisesRegex(ValueError, "No retained data"):
            acceptance.require_retained({}, Path("/tmp/state"), Path("/tmp/client"))

    def test_resume_requires_the_server_job_registered_for_the_new_revision(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
            state, client, labels = self.fixture(Path(directory))
            manifest = {"source_commit": "b" * 40}
            with self.assertRaisesRegex(ValueError, "registered again"):
                acceptance.require_reregistered(state, labels[1], manifest)
            (state / "launchd" / f"{labels[1]}.plist").unlink()
            with self.assertRaisesRegex(ValueError, "registered again"):
                acceptance.require_reregistered(state, labels[1], manifest)
            self.plist(state, labels[1], {"EnvironmentVariables": {"MACUS_STATE_DIR": str(state),
                                                                   "MACUS_EXPECTED_REVISION": "b" * 40}})
            acceptance.require_reregistered(state, labels[1], manifest)
        report = {"checks": {"stopped_and_unloaded": True}, "stopped_version": "old", "transition": "removal"}
        with self.assertRaisesRegex(ValueError, "upgrade or rollback"):
            acceptance.require_upgrade(report, {"version": "new"})

    def test_removal_leaves_no_job_or_owned_plist_and_keeps_the_data(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
            state, client, labels = self.fixture(Path(directory))
            upgrade, _ = self.stop(state, client, labels, "upgrade")
            with patch.object(acceptance, "loaded", return_value=False):
                with self.assertRaisesRegex(ValueError, "stop for removal"):
                    acceptance.require_removed(upgrade, state, client, labels)
            self.plist(state, labels[1], {"EnvironmentVariables": {"MACUS_STATE_DIR": str(state)}})
            report, _ = self.stop(state, client, labels, "removal")
            with patch.object(acceptance, "loaded", return_value=True):
                with self.assertRaisesRegex(ValueError, "still loaded"):
                    acceptance.require_removed(report, state, client, labels)
            with patch.object(acceptance, "loaded", return_value=False):
                acceptance.require_removed(report, state, client, labels)
                self.plist(state, labels[0], {"ProgramArguments": ["macus", "serve", "--state-dir", str(state)]})
                with self.assertRaisesRegex(ValueError, "owned plist remains"):
                    acceptance.require_removed(report, state, client, labels)
                (state / "launchd" / f"{labels[0]}.plist").unlink()
                (state / "server/trusted-certificates.json").write_text("{}")
                with self.assertRaisesRegex(ValueError, "did not retain"):
                    acceptance.require_removed(report, state, client, labels)


# The records a state before the server store keeps, with their secrets' verifiers, which neither
# the report nor a failure may ever carry.
VERIFIER = "ab" * 32
OTHER_VERIFIER = "cd" * 32
FINGERPRINT = "ef" * 32
STOP = "2026-12-12T10:00:00Z"
LATER = "2026-12-13T10:00:00Z"
BEARER = [
    {"id": "1111111111111111", "verifier": VERIFIER, "principal": "local-cli", "scopes": ["*"],
     "created_at": "2026-12-01T09:00:00.123456Z", "expires_at": None, "revoked_at": None,
     "last_used_at": "2026-12-12T09:59:00Z"},
    {"id": "2222222222222222", "verifier": OTHER_VERIFIER, "principal": "ci", "scopes": ["incus"],
     "created_at": "2026-12-01T09:00:00Z", "expires_at": "2027-01-01T00:00:00Z",
     "revoked_at": "2026-12-02T09:00:00Z"},
    # Expires between the stop and the check: the store's expiry job may or may not have run.
    {"id": "3333333333333333", "verifier": OTHER_VERIFIER, "principal": "short", "scopes": ["incus"],
     "created_at": "2026-12-01T09:00:00Z", "expires_at": "2026-12-12T12:00:00+00:00", "revoked_at": None},
]
TRUST = [
    {"id": "4444444444444444", "verifier": VERIFIER, "name": "laptop", "created_at": "2026-12-01T09:00:00Z",
     "expires_at": "2027-01-01T00:00:00Z", "revoked_at": None},
    {"id": "5555555555555555", "verifier": OTHER_VERIFIER, "name": "docker", "scopes": ["docker"],
     "client_fingerprint": FINGERPRINT, "created_at": "2026-12-01T09:00:00Z",
     "expires_at": "2027-01-01T00:00:00Z", "revoked_at": None},
    {"id": "6666666666666666", "verifier": "01" * 32, "name": "gone", "created_at": "2026-12-01T09:00:00Z",
     "expires_at": "2027-01-01T00:00:00Z", "revoked_at": "2026-12-03T09:00:00Z"},
]
REDEMPTIONS = [{"id": "5555555555555555", "redeemed_at": "2026-12-04T09:00:00Z", "fingerprint": FINGERPRINT}]
DOCKER = {"schema_version": 1, "enabled": True, "project": "macus-docker", "instance": "engine",
          "catalog_id": "docker-engine-29.10.0-1", "fingerprint": "12" * 32,
          "compose_placements": {"web": "native"}, "forward_ports": True}
IMPORTED = "2026-12-13T09:00:00Z"
SCHEMA = """
CREATE TABLE actors (id INTEGER PRIMARY KEY, kind TEXT, key TEXT UNIQUE, display_name TEXT);
CREATE TABLE store_info (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE bearer_tokens (id INTEGER PRIMARY KEY, token_id TEXT UNIQUE, verifier TEXT, principal TEXT,
  scopes TEXT, created_at TEXT, expires_at TEXT, revoked_at TEXT, last_used_at TEXT, current_state TEXT);
CREATE TABLE trust_tokens (id INTEGER PRIMARY KEY, token_id TEXT UNIQUE, verifier TEXT, name TEXT, scope TEXT,
  client_fingerprint TEXT, created_at TEXT, expires_at TEXT, revoked_at TEXT, redeemed_at TEXT,
  redeemed_by TEXT, current_state TEXT);
CREATE TABLE docker_engines (id INTEGER PRIMARY KEY, key TEXT UNIQUE, enabled INTEGER, project TEXT,
  instance TEXT, catalog_id TEXT, fingerprint TEXT, compose_default_native INTEGER, compose_placements TEXT,
  forward_ports INTEGER, current_state TEXT);
CREATE TABLE events (id INTEGER PRIMARY KEY, record TEXT, record_id INTEGER, actor_id INTEGER,
  name TEXT, domain TEXT, metadata TEXT);
"""
# Moves the events to one table for each kind of record, as releases before had them.
SPLIT_EVENTS = "".join(f"""
CREATE TABLE {record}_events (id INTEGER PRIMARY KEY, {record}_id INTEGER, actor_id INTEGER,
  name TEXT, domain TEXT, metadata TEXT);
INSERT INTO {record}_events ({record}_id, actor_id, name)
  SELECT record_id, actor_id, name FROM events WHERE record = '{record}s' ORDER BY id;
""" for record in ("bearer_token", "trust_token", "docker_engine")) + "DROP TABLE events;"


def ecto_time(value):
    """How ecto_sqlite3 keeps a :utc_datetime: ISO 8601 text to the second."""
    return acceptance.utc(value)


class ControlFixture(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    """The server's control socket, answering the read routes from a fixture store database."""
    daemon_threads = True

    def __init__(self, state):
        self.state = state
        path = state / "server/control.sock"
        super().__init__(str(path), Handler)
        os.chmod(path, 0o600)
        self.thread = threading.Thread(target=self.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        self.thread.start()

    def close(self):
        self.shutdown()
        self.server_close()
        (self.state / "server/control.sock").unlink(missing_ok=True)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *arguments):
        pass

    def do_GET(self):
        route = urlsplit(self.path)
        db = sqlite3.connect(self.server.state / "server/macus.db")
        try:
            body = self.answer(db, route.path, {key: value[0] for key, value in parse_qs(route.query).items()})
        finally:
            db.close()
        data = json.dumps(body).encode()
        self.send_response(200 if body is not None else 404)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def answer(self, db, path, query):
        if path == "/control/tokens":
            return {"tokens": [{"id": row[0], "principal": row[1], "scopes": json.loads(row[2]), "state": row[3],
                                "created_at": row[4], "expires_at": row[5], "revoked_at": row[6],
                                "last_used_at": None} for row in db.execute(
                "SELECT token_id, principal, scopes, current_state, created_at, expires_at, revoked_at FROM bearer_tokens")]}
        if path == "/control/trust-tokens":
            names = ("id", "name", "scope", "client_fingerprint", "state", "created_at", "expires_at", "revoked_at",
                     "redeemed_at", "redeemed_by")
            return {"tokens": [dict(zip(names, row)) for row in db.execute(
                "SELECT token_id, name, scope, client_fingerprint, current_state, created_at, expires_at,"
                " revoked_at, redeemed_at, redeemed_by FROM trust_tokens")]}
        if path == "/control/docker":
            row = db.execute("SELECT enabled, project, instance, catalog_id, fingerprint, compose_placements,"
                             " forward_ports, current_state FROM docker_engines").fetchone()
            if not row:
                return {"engine": None}
            engine = {"enabled": bool(row[0]), "project": row[1], "instance": row[2], "catalog_id": row[3],
                      "fingerprint": row[4], "state": row[7]}
            if row[5] is not None:
                engine["compose_placements"] = json.loads(row[5])
            if row[6] is not None:
                engine["forward_ports"] = bool(row[6])
            return {"engine": engine}
        if path == "/control/events":
            parent, field = {
                "bearer_token": ("bearer_tokens", "token_id"),
                "trust_token": ("trust_tokens", "token_id"),
                "docker_engine": ("docker_engines", "key")}[query["record"]]
            return {"events": [{"name": name, "actor": actor} for name, actor in db.execute(
                f"SELECT e.name, a.key FROM events e JOIN {parent} p ON e.record = '{parent}' AND p.id = e.record_id"
                f" JOIN actors a ON a.id = e.actor_id WHERE p.{field} = ? ORDER BY e.id", (query["id"],))]}
        return None


class CredentialRecordTests(unittest.TestCase):
    """The retained-credentials check compares records, not bytes, across every kind of transition."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory(dir="/private/tmp")
        self.addCleanup(directory.cleanup)
        self.state = self.base = Path(directory.name) / "state"
        (self.state / "server").mkdir(parents=True, mode=0o700)
        self.salt = "00" * 32
        self.control = None
        self.addCleanup(lambda: self.control and self.control.close())

    def write_json_stores(self, bearer=BEARER, trust=TRUST, redemptions=REDEMPTIONS, docker=DOCKER):
        server = self.state / "server"
        (server / "bearer-tokens.json").write_text(json.dumps({"schema_version": 1, "tokens": bearer}))
        (server / "trust-tokens.json").write_text(json.dumps({"schema_version": 1, "tokens": trust}))
        (server / "trust-token-redemptions.json").write_text(
            json.dumps({"schema_version": 1, "redemptions": redemptions}))
        if docker is not None:
            (server / "docker.json").write_text(json.dumps(docker))

    def import_into_store(self, expire=False, imports=1, importer="system:macus"):
        """What the first start with the store does: one transaction, an import event per record by
        system:macus, then each JSON store renamed to NAME.imported."""
        db = sqlite3.connect(self.state / "server/macus.db")
        db.executescript(SCHEMA)
        db.execute("INSERT INTO actors VALUES (1, 'system', 'system:macus', 'Macus')")
        db.execute("INSERT INTO actors VALUES (2, 'owner', 'owner:501', 'Owner')")
        actor = 1 if importer == "system:macus" else 2
        db.execute("INSERT INTO store_info VALUES ('imported', ?)", (IMPORTED,))
        records = acceptance.json_records(self.state)
        for index, record in enumerate(BEARER, 1):
            state = records["bearer_tokens"][record["id"]]["state"]
            db.execute("INSERT INTO bearer_tokens VALUES (?,?,?,?,?,?,?,?,?,?)",
                       (index, record["id"], record["verifier"], record["principal"], json.dumps(record["scopes"]),
                        ecto_time(record["created_at"]), ecto_time(record["expires_at"]),
                        ecto_time(record["revoked_at"]), None, state))
            for _ in range(imports):
                db.execute("INSERT INTO events (record, record_id, actor_id, name) VALUES ('bearer_tokens',?,?,?)",
                           (index, actor, "import"))
            if expire and state == "active" and record["expires_at"]:
                db.execute("UPDATE bearer_tokens SET current_state = 'expired' WHERE id = ?", (index,))
                db.execute("INSERT INTO events (record, record_id, actor_id, name) VALUES ('bearer_tokens',?,1,'expire')",
                           (index,))
        for index, record in enumerate(TRUST, 1):
            value = records["trust_tokens"][record["id"]]
            db.execute("INSERT INTO trust_tokens VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
                       (index, record["id"], record["verifier"], value["name"], value["scope"],
                        value["client_fingerprint"], value["created_at"], value["expires_at"], value["revoked_at"],
                        value["redeemed_at"], value["redeemed_by"], value["state"]))
            db.execute("INSERT INTO events (record, record_id, actor_id, name) VALUES ('trust_tokens',?,?,?)",
                       (index, actor, "import"))
        db.execute("INSERT INTO docker_engines VALUES (1,'engine',1,?,?,?,?,NULL,?,1,'ready')",
                   (DOCKER["project"], DOCKER["instance"], DOCKER["catalog_id"], DOCKER["fingerprint"],
                    json.dumps(DOCKER["compose_placements"])))
        db.execute("INSERT INTO events (record, record_id, actor_id, name) VALUES ('docker_engines',1,?,'import')",
                   (actor,))
        db.commit()
        db.close()
        for name in acceptance.STORE_FILES:
            path = self.state / name
            if path.exists():
                path.rename(path.with_name(path.name + ".imported"))

    def serve_control(self):
        self.control = ControlFixture(self.state)

    def stop(self):
        return {"retention_salt": self.salt, "store": acceptance.store_snapshot(self.state, self.salt)}

    def resume(self, report, first_marker=IMPORTED, now=LATER):
        return acceptance.require_store(report, self.state, "resume", first_marker=first_marker, now=now)

    def store(self, sql, *values):
        db = sqlite3.connect(self.state / "server/macus.db")
        db.execute(sql, values)
        db.commit()
        db.close()

    def test_the_first_start_with_the_store_imports_every_record_once(self):
        self.write_json_stores()
        report = self.stop()
        self.assertEqual(report["store"]["source"], "json")
        self.assertEqual(report["store"]["records"]["trust_tokens"]["5555555555555555"]["state"], "redeemed")
        self.assertEqual(report["store"]["records"]["bearer_tokens"]["2222222222222222"]["state"], "revoked")
        for expire in (False, True):
            with self.subTest(expire=expire):
                for name in acceptance.STORE_FILES:
                    imported = self.state / (name + ".imported")
                    if imported.exists():
                        imported.rename(self.state / name)
                (self.state / "server/macus.db").unlink(missing_ok=True)
                self.import_into_store(expire=expire)
                self.serve_control()
                # Whether or not the expiry job has run, a token whose expiry passed is expired.
                self.assertTrue(self.resume(report))
                self.control.close()
                self.control = None
        # The report never carries a secret's verifier, a secret, or a plain digest of a store.
        text = json.dumps(report)
        for secret in (VERIFIER, OTHER_VERIFIER, "01" * 32):
            self.assertNotIn(secret, text)
        bytes_ = (self.state / "server/bearer-tokens.json.imported").read_bytes()
        self.assertNotIn(hashlib.sha256(bytes_).hexdigest(), text)

    def failure(self, report, **arguments):
        with self.assertRaisesRegex(ValueError, "did not keep the credential records") as caught:
            self.resume(report, **arguments)
        for secret in (VERIFIER, OTHER_VERIFIER):
            self.assertNotIn(secret, str(caught.exception))
        return str(caught.exception)

    def test_import_evidence_is_required(self):
        cases = {
            "a changed state": (lambda: self.store("UPDATE trust_tokens SET current_state = 'revoked'"
                                                   " WHERE token_id = '4444444444444444'"),
                                "trust_tokens 4444444444444444 changed state"),
            "a lost record": (lambda: self.store("DELETE FROM trust_tokens WHERE token_id = '6666666666666666'"),
                              "trust_tokens 6666666666666666 is missing"),
            "a new record": (lambda: self.store("INSERT INTO bearer_tokens VALUES (9,'9999999999999999','x','p',"
                                                "'[]','2026-12-13T00:00:00Z',NULL,NULL,NULL,'active')"),
                             "bearer_tokens 9999999999999999 is new"),
            "a changed expiry": (lambda: self.store("UPDATE bearer_tokens SET expires_at = '2028-01-01T00:00:00Z'"
                                                    " WHERE token_id = '2222222222222222'"),
                                 "bearer_tokens 2222222222222222 changed expires_at"),
            "a changed engine": (lambda: self.store("UPDATE docker_engines SET forward_ports = 0"),
                                 "docker_engine changed forward_ports"),
            "a changed imported copy": (lambda: (self.state / "server/trust-tokens.json.imported").write_text("{}"),
                                        "trust-tokens.json.imported"),
            "a store left in place": (lambda: (self.state / "server/docker.json").write_text("{}"),
                                      "server/docker.json"),
            "a missing import event": (lambda: self.store("DELETE FROM events WHERE record = 'docker_engines'"),
                                       "docker_engine:engine does not have exactly one import event"),
        }
        for label, (change, message) in cases.items():
            with self.subTest(change=label), tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
                self.state = Path(directory) / "state"
                (self.state / "server").mkdir(parents=True)
                self.write_json_stores()
                report = self.stop()
                self.import_into_store()
                change()
                self.serve_control()
                try:
                    self.assertIn(message, self.failure(report))
                finally:
                    self.control.close()
                    self.control = None

    def test_import_events_are_by_system_macus_exactly_once_and_never_repeated(self):
        for arguments, message in (({"imports": 2}, "exactly one import event"),
                                   ({"importer": "owner"}, "exactly one import event by system:macus")):
            with self.subTest(**arguments), tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
                self.state = Path(directory) / "state"
                (self.state / "server").mkdir(parents=True)
                self.write_json_stores()
                report = self.stop()
                self.import_into_store(**arguments)
                self.serve_control()
                try:
                    self.assertIn(message, self.failure(report))
                finally:
                    self.control.close()
                    self.control = None
        self.state = self.base
        self.write_json_stores()
        report = self.stop()
        self.import_into_store()
        self.serve_control()
        # The second start found another import time: it imported again.
        self.assertIn("a second start recorded the one-time import again",
                      self.failure(report, first_marker="2026-12-13T08:00:00Z"))
        self.store("DELETE FROM store_info")
        self.assertIn("no record of its one-time import", self.failure(report))

    def test_both_releases_before_the_store_compare_their_json_records(self):
        self.write_json_stores(docker=None)
        report = self.stop()
        self.assertEqual(report["store"]["records"]["docker_engine"], None)
        # A release before the store rewrites its stores: other formatting and fields are not a change.
        rewritten = [dict(record, last_used_at="2026-12-13T09:00:00Z") for record in reversed(BEARER)]
        (self.state / "server/bearer-tokens.json").write_text(json.dumps({"tokens": rewritten, "schema_version": 1},
                                                                         indent=2))
        self.assertFalse(self.resume(report, first_marker=None))
        revoked = [dict(record, revoked_at="2026-12-13T00:00:00Z") for record in BEARER]
        (self.state / "server/bearer-tokens.json").write_text(json.dumps({"schema_version": 1, "tokens": revoked}))
        self.assertIn("bearer_tokens 1111111111111111 changed revoked_at, state",
                      self.failure(report, first_marker=None))

    def test_both_releases_with_the_store_compare_the_store_records(self):
        self.write_json_stores()
        self.import_into_store()
        report = self.stop()
        self.assertEqual((report["store"]["source"], report["store"]["imported"]), ("store", IMPORTED))
        self.assertIn("server/trust-tokens.json.imported", report["store"]["files"])
        self.assertNotIn(VERIFIER, json.dumps(report))
        self.serve_control()
        self.assertFalse(self.resume(report))
        self.store("INSERT INTO events (record, record_id, actor_id, name) VALUES ('trust_tokens', 1, 1, 'import')")
        self.assertIn("trust_tokens:4444444444444444 was imported again", self.failure(report))
        self.store("DELETE FROM events WHERE id = (SELECT MAX(id) FROM events)")
        self.store("UPDATE store_info SET value = '2026-12-14T00:00:00Z'")
        self.assertIn("recorded its one-time import again", self.failure(report))

    def test_the_events_of_a_release_with_a_table_for_each_kind_of_record_are_read_too(self):
        self.write_json_stores()
        self.import_into_store(expire=True)
        records, events, imported = acceptance.database_records(self.state)
        self.assertEqual(events["docker_engine:engine"], [["import", "system:macus"]])
        with closing(sqlite3.connect(self.state / "server/macus.db")) as db:
            db.executescript(SPLIT_EVENTS)
        self.assertEqual(acceptance.database_records(self.state), (records, events, imported))

    def test_a_rollback_to_a_release_before_the_store_is_refused(self):
        self.write_json_stores()
        self.import_into_store()
        report = self.stop()
        with self.assertRaisesRegex(ValueError, "does not serve the server store"):
            self.resume(report)

    def test_removal_reads_the_stopped_store_without_changing_it(self):
        self.write_json_stores()
        self.import_into_store()
        report = self.stop()
        before = (self.state / "server/macus.db").read_bytes()
        self.assertFalse(acceptance.require_store(report, self.state, "removed", now=LATER))
        self.assertEqual((self.state / "server/macus.db").read_bytes(), before)
        self.assertFalse((self.state / "server/macus.db-wal").exists())
        self.store("UPDATE bearer_tokens SET current_state = 'revoked' WHERE token_id = '1111111111111111'")
        with self.assertRaisesRegex(ValueError, "bearer_tokens 1111111111111111 changed state"):
            acceptance.require_store(report, self.state, "removed", now=LATER)

    def test_refuses_a_foreign_control_socket_and_a_missing_record(self):
        (self.state / "server/control.sock").write_text("not a socket")
        with self.assertRaisesRegex(ValueError, "not this owner's socket"):
            acceptance.control_answers(self.state)
        (self.state / "server/control.sock").unlink()
        self.assertFalse(acceptance.control_answers(self.state))
        with self.assertRaisesRegex(ValueError, "run --phase stop with this script"):
            acceptance.require_store({"retention_salt": self.salt}, self.state, "resume")

    def test_stop_records_the_credential_records(self):
        """The stop phase records them next to the retained files, keyed by the report's salt."""
        with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
            tests = HomebrewAcceptanceTests()
            state, client, labels = tests.fixture(Path(directory))
            self.state = state
            self.write_json_stores()
            report, _ = tests.stop(state, client, labels, "upgrade")
            self.assertEqual(sorted(report["store"]["records"]["bearer_tokens"]), [r["id"] for r in BEARER])
            self.assertEqual(set(report["store"]["files"]), set(acceptance.STORE_FILES))
            self.assertNotIn(VERIFIER, json.dumps(report))


if __name__ == "__main__":
    unittest.main()
