# Task 1.1: the guest helper's exOS side

Fixture evidence only. exos-router does not exist yet, so a plain Unix socket stands in for it, and socket pairs stand in for vsock. No appliance, VM, exOS process or real Incus took part. Nothing on the Mac uses the new ports. Task 1.1 stays open because of the gaps below.

The helper is `Integration/guest/bridge.py`, which the seed delivers. The base image needs no change for it.

| Part of the task | Tests (`Integration/tests/test_exos_bridge.py`) |
| --- | --- |
| Flow-controlled relay on 8446 to `/run/exos-router/router.sock`, CID 2 only | `ExosRelayTests`: peer refusal, half-close, a stalled reader, a router that is absent, stale or appears later |
| Health advertises it, and a guest without a router stays healthy | `ExosHealthTests`, and `test_bridge.py` for the listener gate |
| A failed listener ends the helper | `ListenerFailureTests`, with the real `main` in its own process |
| Read-only inventory | `InventoryTests`: names only, refusal of every other request without contacting Incus, no partial list |
| Gateway public keys from the seed | `ExosSeedTests`: the shared `gateway-assertions` vector's seed, rotation, older seeds, malformed records, private fields refused |

## Choices to confirm

- **Inventory port and request.** The specs ask for a distinct fixed port and name none. This uses vsock 8448 and `GET /inventory HTTP/1.1` without a body, because 8447 is planned for the model relay.
- **Seed record.** Replaced by [task 2.16](task-2.16-seed-delivery.md). The guest reads one exOS seed document (version 1) from `/etc/macus-exos-seed.json` and installs it as `/var/lib/exos-seed/seed.json`, the example path of exOS's `services.exos.seedFile`. The optional `reader` key is refused for now, because this task covers gateway keys only.

## Open

- No seed writer on the Mac creates the record. The creation seed is cached and shared between states, while the key belongs to one state, and nothing creates the key or chooses `host_id`, `domain` and `targets` yet.
- exOS must read the installed path, and its unit must start after the helper has written the file.
- The upgrade also waits for running Incus operations. The inventory returns names only, so task 1.2 and stage 3 need another source for that.
- exOS task 7.1 plans the same relay and inventory endpoint in its own guest module. One of the two should own them.
- A run on a real appliance with a real router.
