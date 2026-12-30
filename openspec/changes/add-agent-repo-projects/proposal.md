# Proposal

## Why

Agents work in repositories. Until now the plan was that the owner makes one project in Incus for all agents, before they move to exOS. Then the containers of every repository would lie in one place, every agent would see those of all others, and another project would need a way back to the direct path.

The owner would also have to approve every single create. After the tenth of the same kind nobody reads them any more.

## What Changes

- **One project for each repository.** An agent says which repository it works in, for example `upmaru/macus`. If there is no project for it, the owner gets one request. After a yes Macus makes the project `macus` with its disk, network and images, and the agent can ask for creates there.
- **A project belongs to the agent that asked.** Other agents see nothing of it. The owner can add them.
- **It works while agents use exOS,** without a restart, and waiting requests stay.
- **The owner can approve a create once, or make it the new normal** for this agent in this project. The request shows exactly what goes beyond the normal so far.
- **Creates inside the normal can run without a question.** This stays off until the test with a real agent has passed. Then the owner turns it on for each project.

## Not in this change

- How exOS compares, counts and records. That is `add-approved-normals` in upmaru/exos. **This change waits for it,** and for `record-journal-namespaces` there.
- The way of the baseline into the VM, the images and the limits of the VM. That is [`deliver-exos-baseline`](../deliver-exos-baseline/proposal.md). **This change builds on it.**
- The screens of the app. They get a change of their own in upmaru/opsmaru-desktop.
- Stopping or deleting containers by agents.
- Checking that an agent really works in the repository that it names.
- A network of its own for each project.

## Capabilities

### Modified Capabilities

- `exos-relay`: asking for a project, opening it, who has it, and decisions with a normal.

## Impact

- The server's store gets records for requests, and for which agent has which project. The projects themselves get an address and one more state.
- One new operation for agents, `macus_project_request`, and one new command, `macus mcp project`. Both exist only on the exOS route.
- The limit of 16 agent projects rises to 64. That is the most that the list for the Incus certificate can have.
- It changes what [`route-workloads-through-exos`](../route-workloads-through-exos/design.md) and [`add-exos-incus-certificate`](../add-exos-incus-certificate/design.md) say about naming and opening projects. Both are corrected here.
