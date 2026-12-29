# Proposal

## Why

exOS reaches Incus through its provider `exos-incus`. The provider signs in with a client certificate, because on the Unix socket of Incus everybody is an administrator. Nothing makes this certificate today, nothing tells Incus which projects it covers, and Incus in the appliance has no listener that takes it. Task 2.6 of [`route-workloads-through-exos`](../route-workloads-through-exos/tasks.md) lists these points as open.

No agent uses exOS yet. This has to work before the first one does.

## What Changes

- **The appliance makes the certificate itself**, in one step as root, before the provider starts. The private key stays on the data disk and in its backups.
- **The certificate covers only the projects that the owner opened to agents.** The list is the one that Macus already keeps. Macus sends it to the appliance, and only the guest helper changes it in Incus. After each start of the appliance the certificate covers nothing until the list has arrived.
- **The owner can close a project at any time**, also while agents use exOS. Today the list is fixed from the switch on.
- **Incus listens on one loopback address of the appliance.** Neither the Mac nor another machine can reach it.
- **Status and doctor say** whether exOS can reach Incus, in which projects, and what the owner can do if not.
- **`macus exos incus-certificate replace`** makes a new certificate when the owner wants one.

The [design](design.md) starts with the choices that the owner accepts by merging, and names what belongs to upmaru/exos and upmaru/macus-appliance.

## Why a change of its own

`keep-exos-state-on-data-disk` is about state that an upgrade must not lose. `route-workloads-through-exos` is about how requests travel. This change is about what exOS may do in Incus. It uses the directory of the first and the list of projects of the second. It corrects one requirement of the second, which forbids closing a project while agents use exOS.

## Not in this change

- The switch of agents to exOS. Nothing here changes a path.
- Opening another project while agents use exOS. That also needs another baseline policy and a new agreement for each agent that may make changes.
- Making the project for agents or restricting it. The owner does that in Incus.
- The access of the later `exos-incus-gateway` and `exos-containers-gateway`. They need other rights and get their own plan.

## Capabilities

### Modified Capabilities

- `linux-appliance`: the certificate, its entry in Incus, the listener, and what health reports.
- `exos-relay`: sending the list of projects, closing a project, replacing the certificate, and what the owner sees.

## Impact

- A new guest script, `bridge.py`, the embedded payload and their fixture tests.
- Two private routes of the daemon, the exOS part of health, status and doctor.
- The server's store gets two kinds of records, and `macus mcp client projects` can close projects on the exOS route.
- A new appliance image with the provider and one more unit. Today's images have neither.
