#!/usr/bin/env python3
"""Explicit installed-bottle hardware phases; failures retain the isolated appliance."""
import argparse
from contextlib import closing
from datetime import datetime, timezone
import hashlib
import http.client
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import secrets
import shutil
import socket
import sqlite3
import stat
import subprocess
import sys
import time
from urllib.parse import quote

MODULE = Path(__file__).resolve().parents[2] / "Packaging/homebrew/candidate.py"
SPEC = importlib.util.spec_from_file_location("homebrew_candidate", MODULE)
candidate = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(candidate)
START = Path(__file__).resolve().parent / "start-acceptance.py"
START_SPEC = importlib.util.spec_from_file_location("start_acceptance", START)
start_acceptance = importlib.util.module_from_spec(START_SPEC)
START_SPEC.loader.exec_module(start_acceptance)


def fixture_paths(root, first=False):
    if not Path(root).is_absolute():
        raise ValueError("Use an absolute short isolated test root")
    root = candidate.safe_path(root)
    state, client = candidate.safe_path(root / "state"), candidate.safe_path(root / "client")
    candidate.safe_path(root / "hardware.json")
    if len(str(state)) > 80:
        raise ValueError("Use an absolute short isolated test root")
    if root == Path.home() or root == Path("/"):
        raise ValueError("Refusing an ordinary test root")
    if first and root.exists() and any(root.iterdir()):
        raise ValueError("First acceptance requires a fresh empty test root")
    return root, state, client


# Runtime disks and settings, compared by file identity: a booted guest rewrites their contents.
DISKS = ("runtime/root.raw", "runtime/data.raw", "runtime/efi.bin")
# Settings, server credentials and trust, compared by content. endpoint.json is rewritten by every start.
SETTINGS = ("config.json",)
CREDENTIALS = ("server/gateway.crt", "server/gateway.key", "server/gateway.json",
               "server/local-cli.token", "server/trusted-certificates.json",
               "server/trusted-docker-certificates.json")
# The JSON stores of releases before the server store. A release with the store imports them once
# into server/macus.db and renames each to NAME.imported, so they are compared by their records
# (ids, states, times, Docker engine fields), never by bytes, and never by secrets or verifiers.
STORE_FILES = ("server/bearer-tokens.json", "server/trust-tokens.json",
               "server/trust-token-redemptions.json", "server/docker.json")
STORE_DATABASE = "server/macus.db"
CONTROL_SOCKET = "server/control.sock"
SYSTEM_ACTOR = "system:macus"
DOCKER_FIELDS = ("enabled", "project", "instance", "catalog_id", "fingerprint",
                 "compose_default_native", "compose_placements", "forward_ports")
# Records the server's expiry job moves to "expired" once expires_at passes; it may lag a minute.
EXPIRING = {"bearer_tokens": ("active", "expired"), "trust_tokens": ("issued", "expired")}


def utc(value):
    """An ISO 8601 time as UTC to the second, the precision the store keeps."""
    if value is None:
        return None
    if not isinstance(value, str):
        raise ValueError("A credential record has a malformed time")
    at = datetime.fromisoformat(value)
    if at.tzinfo is None:
        at = at.replace(tzinfo=timezone.utc)
    return at.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def bearer_record(principal, scopes, state, created_at, expires_at, revoked_at):
    if not isinstance(scopes, list):
        raise ValueError("A bearer token record has malformed scopes")
    return {"principal": principal, "scopes": list(scopes), "state": state, "created_at": utc(created_at),
            "expires_at": utc(expires_at), "revoked_at": utc(revoked_at)}


def trust_record(name, scope, client_fingerprint, state, created_at, expires_at, revoked_at,
                 redeemed_at, redeemed_by):
    return {"name": name, "scope": scope, "client_fingerprint": client_fingerprint, "state": state,
            "created_at": utc(created_at), "expires_at": utc(expires_at), "revoked_at": utc(revoked_at),
            "redeemed_at": utc(redeemed_at), "redeemed_by": redeemed_by}


def docker_record(fields, state):
    """The Docker engine's fields and state, or None when there is no engine."""
    if state in (None, "absent"):
        return None
    return {**{name: fields.get(name) for name in DOCKER_FIELDS}, "state": state}


def json_document(path, collection):
    """The records of one pre-store JSON store, or [] when the file is absent."""
    if path.is_symlink():
        raise ValueError(f"Refusing a linked credential store: {path.name}")
    if not path.exists():
        return []
    try:
        document = json.loads(path.read_bytes())
    except ValueError:
        raise ValueError(f"{path.name} does not parse") from None
    records = document.get(collection) if isinstance(document, dict) and document.get("schema_version") == 1 else None
    if not isinstance(records, list) or not all(isinstance(record, dict) and isinstance(record.get("id"), str)
                                                for record in records):
        raise ValueError(f"{path.name} is not a schema 1 document with a {collection} list")
    if len({record["id"] for record in records}) != len(records):
        raise ValueError(f"{path.name} repeats a record ID")
    return records


def json_records(state):
    """The records a release before the store keeps, read the way the store imports them."""
    server = state / "server"
    bearer = {record["id"]: bearer_record(record.get("principal"), record.get("scopes"),
                                          "revoked" if record.get("revoked_at") else "active",
                                          record.get("created_at"), record.get("expires_at"),
                                          record.get("revoked_at"))
              for record in json_document(server / "bearer-tokens.json", "tokens")}
    redemptions = {record["id"]: record
                   for record in json_document(server / "trust-token-redemptions.json", "redemptions")}
    trust = {}
    for record in json_document(server / "trust-tokens.json", "tokens"):
        redemption = redemptions.get(record["id"]) or {}
        scopes = record.get("scopes", ["incus"])
        if not isinstance(scopes, list) or len(scopes) != 1:
            raise ValueError("trust-tokens.json has a record without exactly one scope")
        status = "redeemed" if redemption else "revoked" if record.get("revoked_at") else "issued"
        trust[record["id"]] = trust_record(record.get("name"), scopes[0], record.get("client_fingerprint"), status,
                                           record.get("created_at"), record.get("expires_at"),
                                           record.get("revoked_at"), redemption.get("redeemed_at"),
                                           redemption.get("fingerprint"))
    docker = None
    path = server / "docker.json"
    if path.is_symlink():
        raise ValueError("Refusing a linked credential store: docker.json")
    if path.exists():
        try:
            document = json.loads(path.read_bytes())
        except ValueError:
            raise ValueError("docker.json does not parse") from None
        if not isinstance(document, dict) or not isinstance(document.get("enabled"), bool):
            raise ValueError("docker.json is not a Docker engine state record")
        docker = docker_record(document, "ready" if document["enabled"] else "stopped")
    return {"bearer_tokens": bearer, "trust_tokens": trust, "docker_engine": docker}


def store_database(state):
    """A read-only connection to the state's store; it never creates or changes macus.db."""
    path = state / STORE_DATABASE
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"The isolated server has no store at {STORE_DATABASE}")
    return sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=30)


def optional_bool(value):
    return None if value is None else bool(value)


def store_events(rows):
    events = {}
    for key, name, actor in rows:
        events.setdefault(key, []).append([name, actor])
    return events


def database_records(state):
    """(records, events, imported): the store's records read directly, for a stopped server."""
    with closing(store_database(state)) as db:
        bearer = {row[0]: bearer_record(row[1], json.loads(row[2]), *row[3:]) for row in db.execute(
            "SELECT token_id, principal, scopes, current_state, created_at, expires_at, revoked_at FROM bearer_tokens")}
        trust = {row[0]: trust_record(*row[1:]) for row in db.execute(
            "SELECT token_id, name, scope, client_fingerprint, current_state, created_at, expires_at, revoked_at,"
            " redeemed_at, redeemed_by FROM trust_tokens")}
        row = db.execute("SELECT enabled, project, instance, catalog_id, fingerprint, compose_default_native,"
                         " compose_placements, forward_ports, current_state FROM docker_engines"
                         " WHERE key = 'engine'").fetchone()
        docker = None
        if row:
            fields = dict(zip(DOCKER_FIELDS, row[:8]))
            fields.update(enabled=bool(fields["enabled"]),
                          compose_default_native=optional_bool(fields["compose_default_native"]),
                          forward_ports=optional_bool(fields["forward_ports"]),
                          compose_placements=json.loads(fields["compose_placements"])
                          if fields["compose_placements"] is not None else None)
            docker = docker_record(fields, row[8])
        rows = []
        # The base release can be one from before all events were in one table.
        single = db.execute("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'events'").fetchone()
        for kind, parent, old, field in (
                ("bearer_tokens", "bearer_tokens", "bearer_token", "token_id"),
                ("trust_tokens", "trust_tokens", "trust_token", "token_id"),
                ("docker_engine", "docker_engines", "docker_engine", "key")):
            events = (f"events e JOIN {parent} p ON e.record = '{parent}' AND p.id = e.record_id" if single
                      else f"{old}_events e JOIN {parent} p ON p.id = e.{old}_id")
            rows += [(f"{kind}:{record}", name, actor) for record, name, actor in db.execute(
                f"SELECT p.{field}, e.name, a.key FROM {events}"
                f" JOIN actors a ON a.id = e.actor_id ORDER BY e.id")]
        imported = db.execute("SELECT value FROM store_info WHERE key = 'imported'").fetchone()
    records = {"bearer_tokens": bearer, "trust_tokens": trust, "docker_engine": docker}
    return records, store_events(rows), imported[0] if imported else None


def imported_marker(state):
    """When the store recorded its one-time import, or None without a store."""
    if not (state / STORE_DATABASE).exists():
        return None
    with closing(store_database(state)) as db:
        row = db.execute("SELECT value FROM store_info WHERE key = 'imported'").fetchone()
    return row[0] if row else None


class ControlConnection(http.client.HTTPConnection):
    """HTTP over the server's owner-only control socket."""

    def __init__(self, path, timeout=30):
        super().__init__("localhost", timeout=timeout)
        self.socket_path = path

    def connect(self):
        connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        connection.settimeout(self.timeout)
        try:
            connection.connect(str(self.socket_path))
        except OSError:
            connection.close()
            raise
        self.sock = connection


def control_socket(state):
    """The control socket path if a socket of this owner is there, None if nothing is."""
    path = state / CONTROL_SOCKET
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.getuid():
        raise ValueError(f"Refusing a {CONTROL_SOCKET} that is not this owner's socket")
    return path


def control_answers(state):
    """Whether a server with the store serves this state's control socket."""
    path = control_socket(state)
    if path is None:
        return False
    connection = ControlConnection(path, timeout=10)
    try:
        connection.connect()
    except (ConnectionRefusedError, FileNotFoundError):
        return False
    finally:
        connection.close()
    return True


def control(state, route):
    path = control_socket(state)
    if path is None:
        raise ValueError("The server does not serve its control socket")
    connection = ControlConnection(path)
    try:
        connection.request("GET", route)
        response = connection.getresponse()
        body = response.read()
    finally:
        connection.close()
    if response.status != 200:
        raise ValueError(f"The control socket answered {route.split('?')[0]} with HTTP {response.status}")
    try:
        return json.loads(body)
    except ValueError:
        raise ValueError(f"The control socket answered {route.split('?')[0]} with malformed JSON") from None


def control_records(state):
    """(records, events): what the running server serves through its control socket."""
    bearer = {token["id"]: bearer_record(token.get("principal"), token.get("scopes"), token.get("state"),
                                         token.get("created_at"), token.get("expires_at"), token.get("revoked_at"))
              for token in control(state, "/control/tokens")["tokens"]}
    trust = {token["id"]: trust_record(token.get("name"), token.get("scope"), token.get("client_fingerprint"),
                                       token.get("state"), token.get("created_at"), token.get("expires_at"),
                                       token.get("revoked_at"), token.get("redeemed_at"), token.get("redeemed_by"))
             for token in control(state, "/control/trust-tokens")["tokens"]}
    engine = control(state, "/control/docker")["engine"]
    docker = docker_record(engine, engine.get("state")) if engine else None
    records = {"bearer_tokens": bearer, "trust_tokens": trust, "docker_engine": docker}
    rows = []
    for kind, record, ids in (("bearer_tokens", "bearer_token", bearer), ("trust_tokens", "trust_token", trust),
                              ("docker_engine", "docker_engine", ["engine"] if docker else [])):
        for identifier in ids:
            events = control(state, f"/control/events?record={record}&id={quote(identifier, safe='')}")["events"]
            rows += [(f"{kind}:{identifier}", event.get("name"), event.get("actor")) for event in events]
    return records, store_events(rows)


def store_files(state, salt):
    """Keyed digests of the JSON stores and their imported copies that are present."""
    files = {}
    for name in STORE_FILES:
        for path_name in (name, name + ".imported"):
            path = state / path_name
            if path.is_symlink():
                raise ValueError(f"Refusing a linked credential store: {path_name}")
            if path.is_file():
                files[path_name] = keyed(salt, path.read_bytes())
    return files


def store_snapshot(state, salt):
    """The credential records a stopped state keeps, from its JSON stores or from its store."""
    json_present = any((state / name).exists() or (state / name).is_symlink() for name in STORE_FILES)
    if json_present or not (state / STORE_DATABASE).exists():
        source, records, imported = "json", json_records(state), None
    else:
        source = "store"
        records, _, imported = database_records(state)
    return {"source": source, "records": records, "imported": imported, "files": store_files(state, salt)}


def effective(kind, record, now):
    """A record with an expiry that has passed counts as expired, whether or not the job ran yet."""
    states = EXPIRING.get(kind)
    if states and record.get("state") in states and record.get("expires_at") and record["expires_at"] <= now:
        return {**record, "state": "expired"}
    return record


def record_differences(recorded, current, now):
    """What changed between two record sets, by kind, ID and field name only: never a value."""
    differences = []
    for kind in ("bearer_tokens", "trust_tokens"):
        before, after = recorded[kind], current[kind]
        for identifier in sorted(set(before) | set(after)):
            if identifier not in after:
                differences.append(f"{kind} {identifier} is missing")
            elif identifier not in before:
                differences.append(f"{kind} {identifier} is new")
            else:
                old, new = effective(kind, before[identifier], now), effective(kind, after[identifier], now)
                fields = sorted(name for name in set(old) | set(new) if old.get(name) != new.get(name))
                if fields:
                    differences.append(f"{kind} {identifier} changed {', '.join(fields)}")
    before, after = recorded["docker_engine"], current["docker_engine"]
    if (before is None) != (after is None):
        differences.append("docker_engine is " + ("missing" if after is None else "new"))
    elif before is not None:
        fields = sorted(name for name in set(before) | set(after) if before.get(name) != after.get(name))
        if fields:
            differences.append(f"docker_engine changed {', '.join(fields)}")
    return differences


def record_keys(records):
    keys = [f"{kind}:{identifier}" for kind in ("bearer_tokens", "trust_tokens") for identifier in records[kind]]
    return keys + (["docker_engine:engine"] if records["docker_engine"] else [])


def require_store(report, state, phase, first_marker=None, now=None):
    """Require the credential records the stop recorded, and for the first start with the store
    the evidence of its one-time import. Returns whether this transition imported the JSON stores."""
    recorded = report.get("store")
    if not recorded or not report.get("retention_salt"):
        raise ValueError("No credential records were recorded at stop; run --phase stop with this script")
    now = now or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    if phase == "removed":
        # Nothing runs after a removal stop: the state must hold what the stopped release kept.
        source = recorded["source"]
    else:
        source = "store" if control_answers(state) else "json"
    if recorded["source"] == "store" and source == "json":
        raise ValueError("The installed release does not serve the server store the stopped release used")
    if source == "json":
        records, events, imported = json_records(state), {}, None
    elif phase == "removed":
        records, events, imported = database_records(state)
    else:
        records, events = control_records(state)
        imported = imported_marker(state)
    importing = recorded["source"] == "json" and source == "store"
    differences = record_differences(recorded["records"], records, now)
    if source == "store":
        # The store never rewrites the JSON stores: the first start renames each, unchanged, to
        # NAME.imported, and from then on they stay as they are. A release before the store may
        # rewrite its own JSON stores, so there only the records count.
        expected = ({(name if name.endswith(".imported") else name + ".imported"): digest
                     for name, digest in recorded["files"].items()} if importing else recorded["files"])
        current = store_files(state, report["retention_salt"])
        changed = sorted(name for name in set(expected) | set(current) if expected.get(name) != current.get(name))
        if changed:
            differences.append(f"the credential store files {changed} were not kept as "
                               + ("their unchanged imported copies" if importing else "they were"))
        if not imported:
            differences.append("the store has no record of its one-time import")
        elif recorded["imported"] and imported != recorded["imported"]:
            differences.append("the store recorded its one-time import again")
        elif phase == "resume" and first_marker != imported:
            differences.append("a second start recorded the one-time import again")
        for key in record_keys(recorded["records"] if importing else records):
            imports = [event for event in events.get(key, []) if event[0] == "import"]
            if importing and (len(imports) != 1 or events[key][0] != ["import", SYSTEM_ACTOR]):
                differences.append(f"{key} does not have exactly one import event by {SYSTEM_ACTOR} first")
            elif not importing and (len(imports) > 1 or any(event[1] != SYSTEM_ACTOR for event in imports)):
                differences.append(f"{key} was imported again")
    if differences:
        raise ValueError("The package transition did not keep the credential records: " + "; ".join(differences))
    return importing


def standardized(state):
    """The state path as macus records it: Foundation standardizes Darwin's /private/tmp and
    /private/var aliases to /tmp and /var."""
    path = str(state)
    for alias in ("/private/tmp/", "/private/var/"):
        if path.startswith(alias):
            return path.removeprefix("/private")
    return path


def service_label(state):
    return "com.upmaru.macus." + hashlib.sha256(standardized(state).encode()).hexdigest()[:12]


def service_labels(state):
    """(runtime, server): the two jobs macus start owns for an isolated state, one hash on both."""
    runtime = service_label(state)
    return runtime, runtime.replace("com.upmaru.macus.", "com.upmaru.macus.server.", 1)


def isolated_gateway_port(state):
    """This state's own gateway port in STATE/server/gateway.json, never the default 8443.

    Without it the isolated server would bind the default port, which an ordinary runtime on the
    same host already holds, and crash-loop on eaddrinuse instead of serving the isolated state.
    """
    return start_acceptance.gateway_port(state, None)


def owned_plist(state, label):
    """The plist of one of this state's two jobs, only if it is that job for this state."""
    path = candidate.safe_path(state / "launchd" / f"{label}.plist")
    if not path.exists():
        return None
    data = plistlib.loads(path.read_bytes())
    arguments = data.get("ProgramArguments") or []
    # macus records the standardized path; a plist written by hand may name either spelling.
    spellings = {str(state), standardized(state)}
    targets = (data.get("EnvironmentVariables") or {}).get("MACUS_STATE_DIR") in spellings or (
        "--state-dir" in arguments and any(spelling in arguments for spelling in spellings))
    if data.get("Label") != label or not targets:
        raise ValueError(f"Refusing a plist that is not this state's {label}")
    return path


def loaded(label):
    return subprocess.run(["/bin/launchctl", "print", f"gui/{os.getuid()}/{label}"],
                          capture_output=True, timeout=10).returncode == 0


def wait_unloaded(labels, seconds=60):
    deadline = time.monotonic() + seconds
    while any(loaded(label) for label in labels):
        if time.monotonic() > deadline:
            raise ValueError("A Macus job is still loaded after bootout")
        time.sleep(1)


def keyed(salt, data):
    """A digest only this fixture can reproduce: the report never holds a secret or a plain hash of one."""
    return hashlib.blake2b(data, key=bytes.fromhex(salt), digest_size=32).hexdigest()


def retained(state, client, salt):
    """What every package transition must keep: disks, settings, credentials and client configuration."""
    snapshot = {"disks": {}, "content": {}}
    for name in DISKS:
        path = state / name
        if not path.is_file() or path.is_symlink():
            raise ValueError(f"The isolated runtime has no {name}")
        info = path.stat()
        snapshot["disks"][name] = [info.st_ino, info.st_size]
    if not (state / "server/gateway.crt").is_file():
        raise ValueError("The isolated server has no gateway identity")
    files = [state / name for name in SETTINGS + CREDENTIALS]
    # The client's configuration, identity and pinned server certificates, not caches it may add.
    files += [client / name for name in ("config.yml", "client.crt", "client.key")]
    files += sorted((client / "servercerts").glob("*.crt"))
    for path in files:
        if path.is_symlink():
            raise ValueError(f"Refusing a linked retained file: {path}")
        if path.is_file():
            label = str(path.relative_to(state)) if path.is_relative_to(state) else "client/" + str(path.relative_to(client))
            snapshot["content"][label] = keyed(salt, path.read_bytes())
    certificate = (state / "server/gateway.crt").read_bytes()
    snapshot["gateway_certificate_sha256"] = hashlib.sha256(certificate).hexdigest()
    return snapshot


def require_retained(report, state, client):
    recorded = report.get("retained")
    if not recorded or not report.get("retention_salt"):
        raise ValueError("No retained data was recorded at stop")
    current = retained(state, client, report["retention_salt"])
    changed = sorted(name for kind in ("disks", "content")
                     for name in set(recorded[kind]) | set(current[kind])
                     if recorded[kind].get(name) != current[kind].get(name))
    if changed or recorded["gateway_certificate_sha256"] != current["gateway_certificate_sha256"]:
        raise ValueError(f"The package transition did not retain {changed or ['the gateway certificate']}")


def stop_and_unload(binary, state, client, labels, transition, env, report):
    """Stop the runtime, unload the server job and then the runtime job, and remove only owned plists."""
    execute([binary, "--state-dir", str(state), "--json", "runtime", "stop"], env, report)
    status = json.loads(execute([binary, "--state-dir", str(state), "--json", "runtime", "status"], env, report))
    if status.get("state") != "stopped":
        raise ValueError("Runtime did not stop before package change")
    runtime, server = labels
    plists = {label: owned_plist(state, label) for label in labels}
    for label in (server, runtime):
        if loaded(label):
            execute(["/bin/launchctl", "bootout", f"gui/{os.getuid()}/{label}"], env, report)
    wait_unloaded(labels)
    # The server plist names the package revision; the runtime plist names the stable opt path.
    for label in ((server, runtime) if transition == "removal" else (server,)):
        if plists[label]:
            plists[label].unlink()
    report["retention_salt"] = report.get("retention_salt") or secrets.token_hex(32)
    report["retained"] = retained(state, client, report["retention_salt"])
    report["store"] = store_snapshot(state, report["retention_salt"])
    report["checks"]["stopped_and_unloaded"] = True
    report["transition"] = transition


def require_upgrade(report, manifest):
    stopped = report.get("stopped_version")
    if not report.get("checks", {}).get("stopped_and_unloaded") or not stopped:
        raise ValueError("Resume requires a recorded successful stop and unload")
    if report.get("transition", "upgrade") != "upgrade":
        raise ValueError("Resume requires a stop recorded for an upgrade or rollback")
    if stopped == manifest["version"]:
        raise ValueError("Resume requires a different installed package candidate")


def require_reregistered(state, server, manifest):
    path = owned_plist(state, server)
    revision = plistlib.loads(path.read_bytes())["EnvironmentVariables"].get("MACUS_EXPECTED_REVISION") if path else None
    if revision != manifest["source_commit"]:
        raise ValueError("The server job was not registered again for the installed revision")


def require_removed(report, state, client, labels):
    if report.get("transition") != "removal" or not report.get("checks", {}).get("stopped_and_unloaded"):
        raise ValueError("Removal requires a recorded stop for removal")
    if any(loaded(label) for label in labels):
        raise ValueError("A Macus job is still loaded after removal")
    if any(owned_plist(state, label) for label in labels):
        raise ValueError("An owned plist remains after removal")
    if not any(client.iterdir()):
        raise ValueError("Removal did not preserve the Incus client configuration")
    require_retained(report, state, client)
    require_store(report, state, "removed")


def execute(arguments, env, report, timeout=1800):
    result = subprocess.run(arguments, env=env, text=True, capture_output=True, timeout=timeout)
    report.setdefault("commands", []).append({"tool": Path(arguments[0]).name,
        "arguments": arguments[1:], "exit_code": result.returncode,
        "stdout": result.stdout[-4000:], "stderr": result.stderr[-4000:]})
    if result.returncode:
        raise ValueError(f"{Path(arguments[0]).name} failed; inspect retained hardware report")
    return result.stdout.strip()


def ensure_marker(incus, instance, env, report, state):
    token = hashlib.sha256(str(state).encode()).hexdigest()
    key = "user.macus.homebrew-acceptance"
    # `incus list` takes the remote alone ("remote:"), then filters; "remote:name" is read as a
    # filter on the default remote, which an isolated client configuration does not have.
    remote, _, name = instance.partition(":")
    instances = json.loads(execute([incus, "list", remote + ":", "--format=json"], env, report))
    matches = [value for value in instances if value.get("name") == name]
    if matches:
        if len(matches) != 1 or matches[0].get("config", {}).get(key) != token:
            raise ValueError("Refusing an unrelated existing marker instance")
        if matches[0].get("status") == "Stopped":
            execute([incus, "start", instance], env, report)
    else:
        execute([incus, "launch", "images:alpine/3.24", instance, "-c", "boot.autostart=true",
                 "-c", key + "=" + token], env, report)
    execute([incus, "exec", instance, "--", "sh", "-c",
             "printf macus-brew-persistence > /root/macus-marker"], env, report)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--phase", choices=["start", "retry-start", "stop", "resume", "removed"], required=True)
    parser.add_argument("--transition", choices=["upgrade", "removal"], default="upgrade",
                        help="for --phase stop: upgrade/rollback keeps the runtime plist, removal removes both")
    parser.add_argument("--opt-in", action="store_true")
    parser.add_argument("--hardware", action="store_true")
    args = parser.parse_args()
    if not args.opt_in or not args.hardware:
        raise ValueError("Requires explicit --opt-in --hardware before any mutation")
    root, state, client = fixture_paths(args.root, first=args.phase == "start")
    _, manifest = candidate.load(args.candidate)
    labels = service_labels(state)
    label = labels[0]
    if args.phase == "start":
        root.mkdir(parents=True, exist_ok=True, mode=0o700)
        client.mkdir(mode=0o700)
        report = {"schema_version": 3, "hardware_ran": True, "state": str(state),
                  "incus_conf": str(client), "service_label": label, "server_label": labels[1], "checks": {}}
        report["gateway_port"] = isolated_gateway_port(state)
    else:
        report = json.loads((root / "hardware.json").read_text())
        identity = (report.get("state"), report.get("incus_conf"), report.get("service_label"), report.get("server_label"))
        if identity != (str(state), str(client), label, labels[1]):
            raise ValueError("Hardware report does not match isolated fixture identity")
        if report.get("gateway_port") != isolated_gateway_port(state):
            raise ValueError("Hardware report does not match the isolated gateway port")
    if args.phase == "resume":
        require_upgrade(report, manifest)
    env = dict(os.environ, INCUS_CONF=str(client), MACUS_STATE_DIR=str(state), HOMEBREW_NO_AUTO_UPDATE="1")
    remote = "macus-brew"
    instance = remote + ":macus-brew-marker"
    incus = shutil.which("incus")
    if not incus:
        raise ValueError("Install the standard Incus client before hardware acceptance")
    report.setdefault("candidate_history", []).append({"phase": args.phase, "version": manifest["version"],
                                                       "source_commit": manifest["source_commit"]})
    try:
        if args.phase == "removed":
            installed = subprocess.run(["brew", "list", "--versions", "macus"], capture_output=True, text=True)
            if installed.returncode == 0 and installed.stdout.strip():
                raise ValueError("Macus is still installed")
            require_removed(report, state, client, labels)
            report["checks"]["uninstall_preserves_data"] = True
        else:
            stamp = time.strftime("%Y%m%d%H%M%S", time.gmtime())
            candidate.verify(args.candidate, report=f"package-verify-{args.phase}-{stamp}.json")
            prefix = Path(candidate.run(["brew", "--prefix", candidate.FORMULA])).resolve(strict=True)
            binary = str(prefix / "bin/macus")
            report["installed_binary"] = binary
            if args.phase in ("start", "retry-start", "resume"):
                command = [binary, "--state-dir", str(state), "--json", "--progress", "none",
                           "--incus", incus, "start", "--remote", remote]
                # Two starts: the first after a package change may import the JSON stores, the second
                # must find the import recorded and not import again.
                first_marker = None
                for attempt in range(2):
                    result = json.loads(execute(command, env, report))
                    if (result.get("ready") is not True or result.get("connected") is not True
                            or result.get("service_label") != label or result.get("server_label") != labels[1]):
                        raise ValueError("Installed startup did not reach isolated live readiness")
                    endpoint = (result.get("server_endpoint") or {}).get("url", "")
                    if not endpoint.rstrip("/").endswith(f":{report['gateway_port']}"):
                        raise ValueError("Installed startup did not serve the isolated gateway port")
                    if attempt == 0:
                        first_marker = imported_marker(state)
                report["checks"]["isolated_gateway_port"] = True
                execute([incus, "list", remote + ":", "--format=json"], env, report)
                if args.phase in ("start", "retry-start") and not report["checks"].get("first_and_repeated_start"):
                    ensure_marker(incus, instance, env, report, state)
                    report["checks"]["first_and_repeated_start"] = True
                marker = execute([incus, "exec", instance, "--", "cat", "/root/macus-marker"], env, report)
                if marker != "macus-brew-persistence":
                    raise ValueError("Workload marker did not survive package transition")
                report["checks"]["marker_" + args.phase] = True
                if args.phase == "resume":
                    require_retained(report, state, client)
                    report["checks"]["imported_json_stores"] = require_store(report, state, "resume", first_marker)
                    report["checks"]["retained_credential_records"] = True
                    require_reregistered(state, labels[1], manifest)
                    report["checks"]["retained_disks_and_credentials"] = True
            else:
                stop_and_unload(binary, state, client, labels, args.transition, env, report)
                report["stopped_version"] = manifest["version"]
        report["last_phase_success"] = True
        # A retried phase that now succeeds must not carry the earlier attempt's failure.
        report.pop("failure", None)
    except Exception as error:
        report["last_phase_success"] = False
        report["failure"] = str(error)
        raise
    finally:
        candidate.write_text(root / "hardware.json", json.dumps(report, indent=2) + "\n")
    print(root / "hardware.json")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.SubprocessError, KeyError) as error:
        raise SystemExit(str(error))
