# Proposal

## Why

exOS signs in to Incus with a client certificate. Which projects it covers has to follow what the owner opened to agents. Task 2.6 of [`route-workloads-through-exos`](../route-workloads-through-exos/tasks.md) lists this as open.

The owner decided that the part with administrator's access to Incus belongs to exOS, because other hosts of exOS need the same. upmaru/exos plans it in [`add-incus-access-program`](https://github.com/upmaru/exos/tree/develop/openspec/changes/add-incus-access-program): a small program, `exos-incus-access`, makes the certificate in the VM and sets its projects to those of a signed list. **This change waits for that one.** It has only what is particular to Macus.

## What Changes

- **Macus signs the list of agent projects and sends it to the program in the VM**, after each start of the VM and after each change.
- **The owner can close a project at any time**, also while agents use exOS. Today the list is fixed from the switch on.
- **Status and doctor say** whether exOS can reach Incus, in which projects, and what the owner can do if not.
- **`macus exos incus-certificate replace`** asks the program for a new certificate.
- **The appliance runs the program** and lets Incus listen on one loopback address, which nothing outside the VM can reach.

## Why a change of its own

`keep-exos-state-on-data-disk` is about state that an upgrade must not lose, and `route-workloads-through-exos` about how requests travel. This one is about what exOS may do in Incus. It corrects one requirement of the second, which forbids closing a project while agents use exOS.

## Not in this change

- The certificate itself, its checks, its entry in Incus and the format of the list. They belong to exOS.
- The switch of agents to exOS. Nothing here changes a path.
- Opening another project while agents use exOS. That also needs another baseline policy and a new agreement for each agent that may make changes.
- Making the project for agents or restricting it. The owner does that in Incus.

## Capabilities

### Modified Capabilities

- `exos-relay`: sending the list, closing a project, replacing the certificate, and what the owner sees.
- `linux-appliance`: where the program and the listener of Incus are, and what health reports.

## Impact

- `bridge.py` and the embedded payload: one more request, and one more part of health. No new guest script.
- One private route of the daemon, status and doctor.
- The server's store gets two kinds of records, and `macus mcp client projects` can close projects on the exOS route.
- A new appliance image. Today's has neither the program nor the provider.
