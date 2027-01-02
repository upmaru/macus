# Proposal

## Why

exOS decides with two documents what an agent may do. The **baseline** is the most that any agent can ever get. The **owner grants** say what each agent has now. Macus already writes the owner grants. **Nothing writes or delivers the baseline.** Without it no agent can read or create anything through exOS, and the owner cannot approve anything.

The baseline also needs values that nobody has chosen yet: which images agents may use, and how much of the VM they may have.

## What Changes

- **Macus writes the baseline from its own store and sends it into the VM,** on the way of the seed. exOS takes it within seconds, without a restart.
- **The owner chooses the images by name,** such as `debian/13`. Macus notes the exact version. One command takes over new versions for all agents.
- **The baseline has a limit for all containers of agents together,** so that Incus and exOS keep enough memory and disk. Macus calculates it from the VM.
- **Closing a project** also makes the baseline shorter, once exOS has confirmed that no agent has the project any more. The project is closed to agents at once, as today.
- **An agent keeps its agreement** when its entry in exOS goes too far, for example after a restored data disk. Macus replaces the entry with a narrower one. Today it ends the agent's whole access.
- **Status and doctor say** whether the baseline is in force and what the owner can do if not.

## Not in this change

- How exOS reads and activates the baseline, and its report. That is the change `deliver-deployment-policy` in upmaru/exos. **This change waits for it.**
- The switch of agents to exOS. This adds one condition to it.
- How an agent asks for a project, how Macus makes it, and when a create needs no question. That is the change [`add-agent-repo-projects`](../add-agent-repo-projects/proposal.md), which builds on this one.
- Taking over new versions of images without a command.
- Images from other servers than `images.linuxcontainers.org`, OCI images and virtual machines for agents.

## Capabilities

### Modified Capabilities

- `exos-relay`: writing and sending the baseline and the images, and what the owner sees.
- `linux-appliance`: storing the baseline in the VM and passing the report of exOS on.

## Impact

- The server's store gets records for the baseline and the images. The agreement of each agent also names the images.
- `Macus.ExOS.OwnerGrantsDelivery` no longer ends an access that it can narrow. It builds on closing a project in `add-exos-incus-certificate`.
- One private route of the daemon and one more request to the guest helper.
- One new command, `macus mcp client images`. It is published with the switch.
- The limit for the disk needs opsmaru_incus 0.2.15 or later, which reports its size, also in exOS.
- A new appliance image, with the policy settings of exOS.
- **A new connection to the internet:** the server on the Mac reads the catalog of `images.linuxcontainers.org` when the owner uses `macus mcp client images`. It sends nothing about the Mac or the agents beyond the request itself.
