# Spec Delta

## ADDED Requirements

### Requirement: Project for a repository

On the exOS route, an agent with changes allowed SHALL be able to ask for the project of the repository or folder that it works in. If it does not have that project, Macus SHALL make one request to the owner and answer that it waits. The same call SHALL NOT make a second request while one waits or within a day after a denial.

- Macus SHALL show the address as a claim of the agent that it cannot check.
- If another agent has the project, the request SHALL ask whether this agent may join it, and SHALL say that it can then see what is in it. The answer to the agent SHALL NOT say that the project exists.
- Macus SHALL refuse an address that is a link or could contain a password. It SHALL NOT repeat, store or log it.
- At most three requests of one agent SHALL wait, each for at most a day. A further one SHALL be refused.
- Macus SHALL name the project to the agent only when the agent can use it.
- An agent that uses the direct path, has no changes allowed or has a token from before the last change of the path SHALL neither find the operation nor be able to run it.
- A create without a project SHALL be refused before anything is sent, and the answer SHALL name the operation.
- The switch of agents to exOS SHALL be refused as long as Macus cannot open a project that an agent asked for, or the owner cannot answer.
- Only the owner SHALL be able to answer, over the control socket. No gateway route, operation or token SHALL. A yes SHALL need the confirmation of a person at the Mac (`owner-confirmation`).

#### Scenario: First request for a repository

- **WHEN** `claude` asks for the project of `upmaru/macus` and there is none
- **THEN** the owner sees one request to open `macus` for `upmaru/macus` to `claude`, marked as a claim, and the agent is told that it waits

#### Scenario: Denied

- **WHEN** the owner denies it and the agent asks again at once
- **THEN** the agent is told that it was denied, the owner gets no new request, and nothing was made in Incus

#### Scenario: Repository of another agent

- **WHEN** `codex` asks for the project of `upmaru/macus`, which `claude` has
- **THEN** the owner is asked whether `codex` may join, `codex` is told only that it waits, and it sees nothing of the project until the owner agrees

#### Scenario: Fourth request

- **WHEN** three requests of `claude` wait and it asks for a fourth repository
- **THEN** it is told that three wait already, and the owner gets no new request

#### Scenario: Create without a project

- **WHEN** an agent asks for a create and names no project
- **THEN** exOS gets no request, and the agent is told to ask with `macus_project_request`

#### Scenario: Link with a password

- **WHEN** an agent sends a link with a token in it as the address
- **THEN** it is refused, and the token is in no answer, log or record

### Requirement: Opening a project while agents use exOS

After the owner's yes, Macus SHALL make a restricted project in Incus with a disk, the network and the allowed images. It SHALL then extend the list for the certificate, the baseline and the owner grants of this agent, in this order, and SHALL wait for each to be in force. It SHALL tell the agent only then that it can use the project.

- Opening SHALL NOT restart exOS and SHALL NOT end a waiting request.
- After an interruption Macus SHALL go on without asking the owner again, and SHALL NOT make a second project.
- Macus SHALL NOT use or change a project of the same name that it did not make.
- No other agent SHALL get more.
- At most 64 projects SHALL be open. Macus SHALL close none by itself.

#### Scenario: Opened while a create waits

- **WHEN** the owner approves a new project while a create waits in another one
- **THEN** the agent can use the new project, exOS was not restarted, and the waiting create can still be approved

#### Scenario: Server stops in the middle

- **WHEN** the server stops after it made the project in Incus and starts again
- **THEN** it finishes the opening with the same project, and the owner is not asked again

#### Scenario: Create too early

- **WHEN** an agent asks for a create in a project whose opening is not finished
- **THEN** nothing is admitted, and Incus gets no request

### Requirement: Projects of each agent

An agent SHALL be able to look and ask for creates only in the projects that the owner gave to this agent. The owner SHALL be able to add an agent to a project and to take it out, without a new token. Such a change SHALL name the number and revision of the project that the owner saw, and SHALL change nothing if the project has others now. An agent without a project SHALL see no instance.

Whatever makes Macus write an agent's grants again, such as a new token, a new connection, a lost policy or a new switch, SHALL give the agent only its own projects. An agent with active access SHALL be able to get another project while the earlier ones keep working. An agent that was removed SHALL have no project when it is added again. `macus mcp client list` SHALL show each agent's own projects. The switch of agents to exOS SHALL be refused as long as this does not hold.

#### Scenario: Two agents

- **WHEN** `claude` has `macus` and `codex` has `exos`
- **THEN** neither can see or ask for anything in the other's project

#### Scenario: Connected again

- **WHEN** `claude` has `macus`, `codex` has `exos`, and the owner gives `claude` a new token
- **THEN** `claude` can use `macus` and nothing in `exos`

#### Scenario: Second project

- **WHEN** `claude` has active access to `macus`, and the owner approves `exos` for it
- **THEN** it can use both with its present token, and `macus` worked all the time

#### Scenario: Project replaced meanwhile

- **WHEN** the owner is about to add `codex` to `builds`, and `builds` is closed and named again before the change arrives
- **THEN** `codex` is not added, and the owner sees the present `builds`

#### Scenario: Agent added by the owner

- **WHEN** the owner adds an agent that may only look to `macus`
- **THEN** it can look at the instances there with its present token, and cannot ask for a create

### Requirement: Closing a project that Macus made

A project that Macus made SHALL close only by a command that names this one project. `macus mcp client projects` SHALL name and close only projects that the owner made themselves, and SHALL say that others stay open. If it names a project that Macus made, it SHALL change nothing and say which command to use. The server SHALL refuse it too.

#### Scenario: Project opened a moment ago

- **WHEN** the owner has just approved `macus` for `claude`, and runs `macus mcp client projects builds`
- **THEN** `macus` stays open, and the output says that projects made by Macus are not changed

### Requirement: Names of projects

A project SHALL have the name of its repository, made to fit the rules of Incus and at most 63 characters. If that is taken, it SHALL have the owner's name before it, and after that a number. `default`, the projects of Macus itself and every project that Incus has SHALL count as taken. A name SHALL stay with its address and SHALL NOT be given to another one, also after closing. Macus SHALL show the address beside the name.

#### Scenario: Same name, other owner

- **WHEN** `upmaru/macus` has the project `macus`, and a project for `other/macus` is opened
- **THEN** it is called `other-macus`

#### Scenario: Reserved name

- **WHEN** a project for the repository `someone/default` is opened
- **THEN** it is called `someone-default`, and the project `default` of Incus is not touched

#### Scenario: Renamed repository

- **WHEN** the owner gives a project the new address of its repository
- **THEN** the project keeps its name, its containers and its agents, and the new address leads to it

### Requirement: Decision with an approved normal

For a waiting create Macus SHALL show the owner what goes beyond the normal of this agent in this project, with both values, and why exOS asks if nothing does. The owner SHALL be able to deny, approve once, or approve and make this the new normal. Before the third, Macus SHALL show the whole new normal. Macus SHALL NOT keep a copy of a normal, and SHALL NOT set or change one without the owner.

Automatic approval SHALL be off until the test with a real agent has passed. After that it SHALL stay off in each project until the owner turns it on there. What a normal approved SHALL be shown as approved by that normal and never as approved by a person.

#### Scenario: Larger than normal

- **WHEN** the normal has 1 GiB of memory for a container, and the agent asks for 2 GiB
- **THEN** the owner sees the memory with both values as the only difference, and the three choices

#### Scenario: Changed by somebody else

- **WHEN** the normal changes while the owner looks at a request, and they choose the new normal
- **THEN** nothing is approved, and Macus shows the request again with the present normal

#### Scenario: Turned on too early

- **WHEN** the owner turns automatic approval on before it is available
- **THEN** nothing changes, and Macus says that every create still needs an approval
