# Spec Delta

## ADDED Requirements

### Requirement: A person confirms what gives an agent more

Macus SHALL carry out the following only after a person at the Mac confirmed exactly this one with Touch ID or the password. The account that a command runs under SHALL NOT be enough.

- An approval of a waiting container, with or without a new normal, and of a request for a project.
- Opening a project, letting an agent in, and giving a project another address.
- A larger normal. A normal is larger if a number in it is larger or a list has something new.
- Connecting an agent with changes allowed, or giving it a new token with them, on either route once the confirmation is set up. On the exOS route it SHALL always be needed.
- Once the confirmation is set up: issuing a token by hand, and issuing an enrollment token for a certificate, also for the app of this Mac.

Looking, denying, taking an agent out, closing a project, canceling an opening, a smaller or no normal, removing an agent and every revocation SHALL need no confirmation, and SHALL work without a key, a screen or the app. The gateway, `/mcp` and `/live` SHALL have no route that confirms. Automatic approval SHALL stay off, and one confirmation SHALL never count for a second action.

#### Scenario: Agent in a terminal

- **WHEN** an agent runs `macus mcp project approve` for its own request under the owner's account, and no person answers the question of macOS
- **THEN** nothing is approved, exOS gets no decision, and the request goes on waiting

#### Scenario: Agent uses the control socket

- **WHEN** a process of the owner's account sends an approval to the control socket without a confirmation, or with a signature of another key
- **THEN** it is refused and nothing changes

#### Scenario: Denied over SSH

- **WHEN** the owner denies a request in an SSH session, where macOS can show no question
- **THEN** the request is denied

#### Scenario: Smaller normal

- **WHEN** the owner lowers the memory of a normal and leaves the rest
- **THEN** the change is made without a question of macOS

### Requirement: What a confirmation covers

For each confirmation the server SHALL write a statement from its own store and from exOS, and SHALL NOT take a value for it from the command other than to compare it. The statement SHALL name its random ID, the installation, the action, the agent, the project with its number, revision and name, its end, and as far as they exist:

- the request, with the target, the step and `plan_sha256` of a container, or the revision of a request for a project;
- the proposed normal, by the revision that it replaces and a digest of all of it;
- the address or the access that is given without a request.

A project that does not exist yet SHALL be named by the name that it gets. `macus` SHALL compare the statement with what it showed or with its arguments and SHALL ask nothing if they differ. The question of macOS SHALL name the action, the agent and the project, and nothing else that an agent wrote.

#### Scenario: Other normal

- **WHEN** the owner confirmed an approval with a new normal, and the answer arrives with a normal that has one other number
- **THEN** nothing is approved

#### Scenario: Another installation

- **WHEN** a signature that was made for one state directory arrives at the server of another one
- **THEN** it is refused, also if both have a project of the same name and number

#### Scenario: Shown something else

- **WHEN** the app names a `plan_sha256` that is not the one of the waiting request
- **THEN** no question of macOS appears, and the result is `changed`

### Requirement: The key of the owner

The confirmation SHALL be a signature with a private key in the Secure Enclave of this Mac that macOS uses only after Touch ID or the password. The server SHALL accept only the public key in a file that belongs to root. It SHALL use this file only if nobody but root can write it or a folder above it, if it is no link, and if it has exactly one key.

- Making and replacing the key SHALL be one explicit command of the owner, with the password of an administrator. As administrator it SHALL run no program that the owner's account can replace.
- Installing and starting Macus SHALL stay possible without this. The switch of agents to exOS SHALL be refused without a usable key.
- If the key is missing or not safe, everything that needs a confirmation SHALL be refused. There SHALL be no way around it. `macus doctor` SHALL say what is wrong.
- The server SHALL need no app, no window and no framework of macOS to check a confirmation.

#### Scenario: Key replaced by a program

- **WHEN** a program without administrator rights puts another public key in the owner's files
- **THEN** the server goes on accepting only the key in the file of root

#### Scenario: Unsafe file

- **WHEN** the file with the public key belongs to the owner's account
- **THEN** no approval is possible, a denial still is, and `macus doctor` names the file

#### Scenario: Not set up

- **WHEN** the owner approves a request before there is a key
- **THEN** nothing is approved, and `macus` names the command that sets it up

### Requirement: One use, and an end

A confirmation SHALL last two minutes at most and never longer than the request that it is for. It SHALL be a governed record. It SHALL be marked as used before anything is changed or sent, and only one caller SHALL be able to do that.

- It SHALL end without an effect if the owner cancels, if its time runs out, if the server restarts, if the request ends, changes or is denied, if the number or revision of its project is another one, if the agent is removed or loses its last token, or if the key is replaced.
- The change of a project and the use of its confirmation SHALL be one transaction.
- Macus SHALL send a decision for a container to exOS at most once for each confirmation. If the answer is lost, the result SHALL be `unknown`. Macus MAY then read what became of it and SHALL NOT send it again.
- The same signature sent again SHALL give the first result and decide nothing.

#### Scenario: Canceled

- **WHEN** the owner cancels the question of macOS
- **THEN** the result is `not_confirmed`, and the request goes on waiting

#### Scenario: Nobody answers

- **WHEN** nobody answers the question for two minutes
- **THEN** the question is gone, the result is `not_confirmed`, and a signature that arrives later is refused

#### Scenario: Answer lost

- **WHEN** the connection to exOS ends after the decision was sent and before its answer
- **THEN** the result is `unknown`, exOS has received one decision, and a second try of the same confirmation sends none

#### Scenario: Request changed while macOS asks

- **WHEN** another agent joins a project while the owner is asked about a request to join it
- **THEN** the signature is refused, nothing changes, and the owner sees the present request

#### Scenario: Server stops after the use

- **WHEN** the server stops after it marked a confirmation as used and before exOS answered
- **THEN** after its start it sends no decision, and says that the result is unknown until exOS shows it

### Requirement: Confirming without the app

The owner SHALL be able to confirm everything with `macus` in a terminal on the Mac while no app is installed or running. Where macOS can ask nobody, such as in a script or an SSH session, the result SHALL be `not_confirmed` with the reason, and nothing SHALL change. `macus` SHALL NOT offer another way to confirm there.

#### Scenario: Terminal, no app

- **WHEN** no app is installed, and the owner approves a waiting request in a terminal and answers the question of macOS
- **THEN** the approval is recorded as from the app

#### Scenario: Script

- **WHEN** a job without a person runs the approval
- **THEN** it ends with `not_confirmed` and does not wait for input in the terminal

### Requirement: What is recorded of a confirmation

For each confirmation the audit trail SHALL have the action, the ID of the request or execution, the number and revision of the project, the agent, the ID of the public key, how it ended and why. For a container, exOS's journal SHALL stay the source for the decision, and Macus's record SHALL name the same execution.

The record, the events, the logs and the errors SHALL NOT have the statement, the signature, a digest of a plan or normal, an address, or the name, image, size or description of a container. The guides SHALL say that a confirmation protects Macus's commands, sockets and gateway, and does not separate two programs of the same account that use Macus's own files or the owner's `incus` command.

#### Scenario: Approved container in the audit trail

- **WHEN** the owner confirmed a container and exOS recorded the approval
- **THEN** Macus's record says so with the execution ID, and a search of the store and the logs finds neither its name nor its address or digest

#### Scenario: Canceled in the audit trail

- **WHEN** the owner cancels a confirmation
- **THEN** the record says that it was canceled and that nothing was decided
