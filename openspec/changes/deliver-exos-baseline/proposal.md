# Proposal

## Why

exOS decides with two documents what an agent may do. The **baseline** is the most that any agent can ever get. The **owner grants** say what each agent has now. Macus already writes the owner grants. **Nothing writes or delivers the baseline.** Without it no agent can read or create anything through exOS, and the owner cannot approve anything.

The baseline also needs values that nobody has chosen yet: which images agents may use, and how large an instance may be.

## What Changes

- **Macus writes the baseline from its own store and sends it into the VM,** on the way of the seed. exOS activates it when it starts.
- **The owner chooses the images by name,** such as `debian/13`. Macus notes the exact version. One command takes over new versions for all agents.
- **The owner chooses the size of one instance.** The default fits the VM of every Mac.
- **Closing a project** also makes the baseline shorter, once exOS has confirmed that no agent has the project any more. That applies from the next start of exOS. The project is closed to agents at once, as today.
- **An agent keeps its agreement** when its entry in exOS goes too far, for example after a restored data disk. Macus replaces the entry with a narrower one. Today it ends the agent's whole access.
- **Status and doctor say** whether the baseline is in force and what the owner can do if not.

## Not in this change

- How exOS reads and activates the baseline, and its report. That is the change `deliver-deployment-policy` in upmaru/exos. **This change waits for it.**
- The switch of agents to exOS. This adds one condition to it.
- Opening another project while agents use exOS. That stays refused.
- Taking over new versions of images without a command.
- Images from other servers than `images.linuxcontainers.org`, OCI images and virtual machines for agents.
- Making the project for agents, restricting it or setting up its profile. The owner does that in Incus, and Macus checks it.

## Capabilities

### Modified Capabilities

- `exos-relay`: writing and sending the baseline, the images and the size, and what the owner sees.
- `linux-appliance`: storing the baseline in the VM and passing the report of exOS on.

## Impact

- The server's store gets records for the baseline, the images and the size. The agreement of each agent also names them.
- `Macus.ExOS.AgentAccess` no longer ends an access that it can narrow. It builds on closing a project in `add-exos-incus-certificate`.
- One private route of the daemon and one more request to the guest helper.
- Two new commands, `macus mcp client images` and `macus mcp client size`. They are published with the switch.
- A new appliance image, with the policy settings of exOS.
- **A new connection to the internet:** the server on the Mac reads the catalog of `images.linuxcontainers.org` when the owner uses `macus mcp client images`. It sends nothing about the Mac or the agents beyond the request itself.
