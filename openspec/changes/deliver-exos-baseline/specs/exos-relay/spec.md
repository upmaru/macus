# Spec Delta

## ADDED Requirements

### Requirement: Baseline written by Macus

The server SHALL write the baseline of exOS from its own store and SHALL deliver it over the private runtime socket. The baseline SHALL be for the host ID, SHALL name `macus:owner` as owner, as approver of creates in the agent projects and as operator reader for the target and the host ID, and SHALL cover only the agent projects. It SHALL let the owner add only agents of this gateway. It SHALL allow the instance reads, and creates of containers from the chosen images, within the limits of the VM and only with an approval. The owner grants SHALL give each agent only its own projects. It SHALL list no host path and no restricted setting.

- The revision SHALL rise when the content changes, and only then. It SHALL be higher than every one that Macus knows or that exOS reports as used.
- Macus SHALL NOT report that something is allowed before exOS reports the baseline as active and has taken the owner grants.
- No request through the gateway SHALL deliver, change or show the baseline.

#### Scenario: First baseline

- **WHEN** the runtime is ready for the first time and the owner has named no project
- **THEN** exOS gets a baseline that allows agents nothing, and Macus can check the journal as the owner

#### Scenario: Lost store

- **WHEN** the server starts with an empty store and exOS has used higher revisions than any that the store knows
- **THEN** the next baseline has a revision above them, and exOS takes it

#### Scenario: New root

- **WHEN** an upgrade has replaced the root of the appliance
- **THEN** the server sends the same baseline again before the seed, with the same revision

#### Scenario: Stolen signing key

- **WHEN** somebody signs a request as `macus:owner` with the key of the gateway
- **THEN** no request that they can send makes the baseline allow more

### Requirement: Wider and narrower baseline

A change that allows more SHALL need a confirmation by the owner while agents use exOS. Before that, Macus SHALL say what will be allowed and which agents it is for. The confirmation SHALL be the agreement for the agents that it names and SHALL NOT need new tokens. An agent that it does not name SHALL get nothing. A new operation SHALL still need a new agreement for each agent.

A change that allows less SHALL take effect in the owner grants first, and in the baseline once exOS has confirmed them. No change SHALL restart exOS or end a waiting request that is still allowed.

Something SHALL get into the baseline only because the owner chose it. A project or an image version SHALL stay in the baseline until exOS has confirmed owner grants in which nothing needs it any more. That includes entries that Macus did not write, and the approvers and operator readers of that document. Macus SHALL NOT change those to make the baseline shorter. It SHALL tell the owner which entry is in the way and what to do.

When a project closes, Macus SHALL take out the approver entry that it wrote for the project. It SHALL do so only in a document that it sent itself. In every other document each approver entry SHALL count as the owner's.

While exOS does not use the newest baseline yet, Macus SHALL NOT say that something is refused because of the baseline. If the owner agrees to an agent's changes then, Macus SHALL wait for the baseline for a limited time. If exOS does not use it by then, the agreement SHALL end, no token SHALL be issued, and the answer SHALL say to try again.

#### Scenario: Project closed while another request waits

- **WHEN** the owner closes `builds` while a create waits for approval in `agents`
- **THEN** agents can do nothing more in `builds`, and the create in `agents` can still be approved

#### Scenario: Another image while a request waits

- **WHEN** the owner adds an image while a create waits for approval
- **THEN** agents can use the image without a restart of exOS, and the waiting create can still be approved

#### Scenario: VM starts again before exOS has confirmed

- **WHEN** the owner closes `builds`, and the VM starts again before exOS has confirmed the narrower owner grants
- **THEN** the baseline in the VM still names `builds`, and no agent can do anything there
- **AND** an agent with changes in `agents` keeps them there, with its present token

#### Scenario: Image removed before exOS has confirmed

- **WHEN** the owner removes one of two images, and exOS starts again before it has confirmed the narrower owner grants
- **THEN** agents keep their changes with the other image

#### Scenario: Another entry names the closed project

- **WHEN** the owner closes `builds`, and an entry that Macus did not write, or the approvers in the owner's document, still name it
- **THEN** `builds` stays in the baseline and closed to agents, exOS goes on taking the documents of Macus, and status names the entry

#### Scenario: Agreement while a baseline is on its way

- **WHEN** the owner agrees to an agent's changes, exOS has not read the newest baseline, and reads it a few seconds later
- **THEN** the same command issues the token

#### Scenario: Agreement and a baseline that takes too long

- **WHEN** the owner agrees to an agent's changes, and exOS does not use the newest baseline within the time of the command
- **THEN** no token is issued, the answer says to try again in a few seconds, and nothing comes into force when exOS uses the baseline later

#### Scenario: Approver entry of Macus

- **WHEN** the owner closes `builds`, exOS has a document that Macus sent, and only Macus wrote an approver entry for `builds`
- **THEN** that entry goes, the others stay, and the baseline gets shorter

#### Scenario: Same approver entry in a document of the owner

- **WHEN** the owner closes `builds`, and exOS has a document that Macus did not send
- **THEN** Macus takes no approver entry out of it, and status names the one that still has `builds`

#### Scenario: Restart after closing

- **WHEN** exOS starts again after a project was closed, with a database from before the closing
- **THEN** the baseline does not name the project, and earlier owner grants allow nothing there

#### Scenario: Not confirmed

- **WHEN** a command that allows more runs without a terminal and without `--confirm`
- **THEN** it changes nothing and says what would happen

### Requirement: Entry narrowed instead of access ended

Macus SHALL compare each entry that it wrote for an agent with what the owner agreed to for that agent, as its store has it. If the entry goes further, or the baseline does not allow it, Macus SHALL replace it with a narrower one, and the agent SHALL keep its token and its agreement. The new entry SHALL have no operation, project or image name that the earlier entry or the agreement does not have, and no higher limit than the earlier entry or the baseline. It SHALL have only versions of images that the owner has confirmed. It SHALL name the same agent as the earlier entry and the agreement, and nobody else.

Macus SHALL do this only while its store has the agreement in force for the present route, the agent has a valid token for it, and exOS has an entry of it with all its operations. If no project stays, Macus SHALL take the entry out, and the agent SHALL keep its agreement without a project. In every other case it SHALL end the access, and the owner SHALL have to agree again.

#### Scenario: Restored data disk

- **WHEN** the owner closed `builds`, and the data disk of the VM is restored from before that
- **THEN** agents can do nothing in `builds`
- **AND** Macus replaces the old entry with one for `agents`, and the agent keeps its changes there without a new agreement

#### Scenario: Restored from before the agreement

- **WHEN** the data disk is from before the owner allowed changes to an agent, so exOS has no entry of that agreement
- **THEN** Macus writes none by itself, ends the access to changes and says that the owner has to agree again

#### Scenario: Agent removed since

- **WHEN** the restored owner grants name an agent whose access has ended since
- **THEN** Macus takes it out of them and signs nothing for it

#### Scenario: Entry of the owner beyond the baseline

- **WHEN** the restored document has an entry that Macus did not write and that names the closed project
- **THEN** the baseline does not get longer, no agent gets more, and status names the entry that the owner has to correct

### Requirement: Images chosen by name

The owner SHALL choose the images for agents by their names on `images.linuxcontainers.org`. Macus SHALL ask that server itself, over a verified connection, for the exact version, and SHALL put only exact versions into the policy. It SHALL NOT take a version from an alias in Incus, from an agent or from exOS. Macus SHALL take a new version only when the owner asks for it. One command SHALL then be enough for all images, agent projects and agents that may already create.

- Macus SHALL let Incus add the version to every agent project before the policy names it.
- Macus SHALL NOT move an alias or delete an image that it did not make.
- Macus SHALL connect to the image server only for a command of the owner about images.
- The lookup SHALL NOT need `opsmaru_incus` or another Incus client, so that it still works when Macus has none.

#### Scenario: New version

- **WHEN** three agents may create from `debian/13`, a new version exists and the owner runs `macus mcp client images update`
- **THEN** all three can ask for creates from the new version under the same name, with their present tokens, and the owner is asked about the first one of each agent in each project

#### Scenario: No command

- **WHEN** the image server has new versions and the owner does nothing
- **THEN** agents go on with the version that they have

#### Scenario: Moved alias

- **WHEN** somebody points the alias `debian/13` in an agent project to another image
- **THEN** exOS refuses a create from it

#### Scenario: Failed copy

- **WHEN** Incus cannot add a new version to one of the projects
- **THEN** the policy stays as it was, and agents go on with the earlier version

### Requirement: Limits of the VM

The baseline SHALL say how much memory and disk the containers of agents may have together. That SHALL be the memory of the VM without 1 GiB, or half of it if the VM has less than 2 GiB, and three quarters of the data disk. One container SHALL be able to have at most that, and at most the CPUs of the VM. Macus SHALL write these numbers again when the VM has changed. The baseline SHALL also say that 512 MiB of memory and 4 GiB of disk should stay free.

A create above the limits SHALL be refused without asking the owner. A create below them SHALL need the owner's approval, unless an approved normal gives it. A create that does not state its CPUs, memory and disk SHALL be refused.

#### Scenario: Large container in the default VM

- **WHEN** the VM has 4 GiB, no container of an agent runs, and an agent asks for one with 2 GiB
- **THEN** the owner is asked and can approve it

#### Scenario: No room left

- **WHEN** containers with 2 GiB run in one project, and an agent asks for 2 GiB in another one
- **THEN** exOS refuses the create without asking the owner, and the agent can read that the VM has no room

#### Scenario: Larger VM

- **WHEN** the owner gives the VM 8 GiB and it has started
- **THEN** the containers of agents may have 7 GiB together, and no agent needs a new token

### Requirement: Baseline shown to the owner

Status and doctor SHALL say whether the present baseline is in force, and what the owner can do otherwise. When the owner names a project that Macus did not make, Macus SHALL check that its profile has a disk and a network that the policy allows, and SHALL show the commands that are missing. The switch of agents to exOS SHALL be refused until the present baseline is active and covers every agent project. No answer to a bearer token SHALL contain these details.

#### Scenario: New project without a disk

- **WHEN** the owner names a project of their own whose profile is empty
- **THEN** Macus says that agents cannot create there and shows the commands for the disk and the network

#### Scenario: Switch too early

- **WHEN** the owner starts the switch and exOS has not taken the present baseline
- **THEN** the switch is refused, no running request is interrupted, and the answer names the baseline
