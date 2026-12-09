# Tasks

## 1. Qualify the data path

- [x] 1.1 On fresh opt-in Macus state with a disposable managed engine, record dockerd's actual IPv4 publication data for explicit loopback, default binding, multiple mappings and an ephemeral port. Confirm the nested engine's loopback is reachable from within its namespace and use an independent non-loopback interface to confirm the Mac-side listener is not exposed.
- [x] 1.2 Prototype a numeric, loopback-only TCP dial with the exec bridge's framing and measure connection setup and sustained transfer. Check both half-close directions, an idle database connection, a paused reader, simultaneous independent Incus and Docker API requests, and relay teardown. Record measurements and the accepted latency and connection budget. Revise the design before production work if the prototype cannot meet those bounds.

## 2. Reconcile and relay

- [x] 2.1 Add owner-local persisted enablement and parse engine-reported active mappings with fixtures for multiple ports, dynamic allocation, duplicate claims, unsupported bindings, stopped containers, and malformed data.
- [x] 2.2 Implement the supervised subscription and snapshot reconciler. Verify subscribe-before-snapshot races, fallback after missed events, an occupied port becoming free, dropped or unhealthy engine sessions, and stale responses after engine replacement.
- [ ] 2.3 Ship the qualified, versioned engine helper and the bounded host listeners. Test two-way streams, binary data, close and half-close, dialing only confirmed mappings, backpressure, limit exhaustion, cleanup on disable or restart and compatibility with the existing Unix-socket bridge. Verify helper provenance against the measured engine image.
- [x] 2.4 Wire setup, Docker status and doctor to the listener state. Verify disabled, unsupported, conflict, unavailable and ready output, including JSON. Document how to enable forwarding, the addresses supported and how to recognize a Mac port collision separately from a Docker error.

## 3. Deployment acceptance

- [x] 3.1 Run `Integration/scripts/check.sh` and `mise run spec:validate`.
- [x] 3.2 On the qualified exOS appliance with opt-in isolated state and a separate Docker context, run a nested Compose Postgres fixture and query it from the Mac at `127.0.0.1:55432` if free. If the existing OrbStack service holds 55432, leave it serving, record the collision, and run the successful query on a recorded isolated port. Confirm stop, restart, and removal of the listener after Compose down. Record the fixed-port query, engine and appliance versions and cleanup separately from fixture tests.
- [x] 3.3 Repeat with an existing published container across a Macus restart, an ephemeral TCP mapping, and a paused stream concurrent with independent Docker and Incus traffic. Verify another process continues serving an occupied port and that no forwarding listener or relay remains after the test.
