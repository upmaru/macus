# Spec Delta

## ADDED Requirements

### Requirement: A person confirms what gives an agent more

Macus SHALL carry out the following only after a person at the Mac confirmed exactly this one with Touch ID or the password. The account that a command runs under SHALL NOT be enough.

- An approval of a waiting container, with or without a new normal, and of a request for a project.
- Opening a project, letting an agent in, and giving a project another address.
- A larger normal. A normal is larger if a number in it is larger or a list has something new.
- Turning automatic approval on, once that is offered.
- Applying a policy draft that exOS marks as widening, once drafts are offered.
- Connecting an agent with changes allowed, or giving it a new token with them, on either route once the confirmation is set up. On the exOS route it SHALL always be needed.
- Once the confirmation is set up: issuing a token by hand, and issuing an enrollment token for a certificate, also for the app of this Mac.

Looking, denying, taking an agent out, closing a project, canceling an opening, a smaller or no normal, turning automatic approval off, rejecting a draft, removing an agent and every revocation SHALL need no confirmation, and SHALL work without a key, a screen or the app. The gateway, `/mcp` and `/live` SHALL have no route that confirms. Automatic approval SHALL stay off, and one confirmation SHALL never count for a second action.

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

For each confirmation the server SHALL write a statement from its own store and from exOS, and SHALL NOT take a value for it from the command other than to compare it. Every statement SHALL have its random ID, the installation, the action and its end. Beyond that it SHALL have exactly what its action is about, and a statement with a field too many or too few SHALL be refused:

- **an approval of a container:** the agent, the project, and the request with its target, step and `plan_sha256`. With a new normal also the revision that it replaces and a digest of all of it;
- **an approval of a request for a project:** the agent, the project, and the request with its revision;
- **opening a project or letting an agent in:** the agent and the project, and for opening the address;
- **another address, or automatic approval:** the project and no agent, and the address if it changes;
- **a larger normal:** the agent, the project and the normal as above;
- **an agent that gets changes allowed:** the agent, the route, the operations and the end of the token, and no project;
- **a token by hand:** its name, its scopes and its end, and neither an agent nor a project;
- **an enrollment token for a certificate:** its name, its scope, the fingerprint of the certificate or that any may use it, and its end, and neither an agent nor a project;
- **a policy draft:** the agent that wrote it, and its ID, revision and digest, and no project.

A project SHALL be given by its number, revision and name, and one that does not exist yet by the name that it gets. `macus` SHALL compare the statement with what it showed or with its arguments and SHALL ask nothing if they differ.

The question of macOS SHALL say in fixed words what is given, and for a token or certificate how much, as worked out from the statement. It SHALL put the names of the agent, the project, the token or the client in quotation marks. The name of a new token or client SHALL be marked as one that was only chosen for it, and SHALL NOT be shown as proof of who asks. Nothing else that an agent or the caller wrote SHALL be in the question.

#### Scenario: App enrolls after the setup

- **WHEN** the confirmation is set up, and the owner presses **Connect to workloads** in the app
- **THEN** the statement has the name, scope, fingerprint and end of the enrollment token and neither an agent nor a project, one question of macOS appears, and after the owner's yes the app is enrolled

#### Scenario: Client with a misleading name

- **WHEN** a program asks for an enrollment token with the name `Macus.app` and full access to Incus
- **THEN** the question says that a new client called "Macus.app" would use all of Incus, and does not say that the app asks

#### Scenario: Token by hand

- **WHEN** the owner issues a token for `ci` that may change instances
- **THEN** the question names "ci" and that it can change instances, and a signature for it does not issue a token with other scopes

#### Scenario: Another address

- **WHEN** the owner gives the project `shop`, which two agents use, another address
- **THEN** the statement has the project and the new address and no agent, and the question names "shop"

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
- **THEN** nothing is approved, the result is `not_confirmed` with `not_set_up`, and `macus` names the command that sets it up
- **AND** the app shows that command for a terminal and does not run it

### Requirement: One use, and an end

A confirmation SHALL last two minutes at most, and never longer than the request if it is for one. It SHALL be a governed record. It SHALL be marked as used before anything is changed or sent, and only one caller SHALL be able to do that.

- It SHALL end without an effect if the owner cancels, if its time runs out, if the server restarts, if the request ends, changes or is denied, or if the key is replaced. One for a project SHALL also end if the number or revision of the project is another one, one that names an agent if that agent is removed or loses its last token meanwhile, whatever the action is, and one for a draft if the draft is revised or decided.
- The change of a project and the use of its confirmation SHALL be one transaction.
- Macus SHALL send a decision for a container to exOS at most once for each confirmation. If the answer is lost, the result SHALL be `unknown`. Macus MAY then read what became of it and SHALL NOT send it again.
- The same signature sent again SHALL give the first result and decide nothing. A token SHALL NOT be given a second time.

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

#### Scenario: Agent loses its access while macOS asks

- **WHEN** the owner opens a project for `claude` without a request, and the last token of `claude` is revoked before the owner answers
- **THEN** the signature is refused, and no project is opened

#### Scenario: Server stops after the use

- **WHEN** the server stops after it marked a confirmation as used and before exOS answered
- **THEN** after its start it sends no decision, and says that the result is unknown until exOS shows it

### Requirement: Confirming without the app

The owner SHALL be able to confirm everything with `macus` in a terminal on the Mac while no app is installed or running. Where macOS can ask nobody, such as in a script or an SSH session, the result SHALL be `not_confirmed` with the reason, and nothing SHALL change. `macus` SHALL NOT offer another way to confirm there.

#### Scenario: Terminal, no app

- **WHEN** no app is installed, and the owner approves a waiting request in a terminal and answers the question of macOS
- **THEN** the approval is recorded in the same way as one that was made in the app, and the record does not say which of the two was used

#### Scenario: Script

- **WHEN** a job without a person runs the approval
- **THEN** it ends with `not_confirmed` and does not wait for input in the terminal

### Requirement: What is recorded of a confirmation

For each confirmation the audit trail SHALL have the action, the ID of the public key, how it ended and why, and as far as the action has them the ID of the request, execution or draft, the number and revision of the project, the agent, and the ID of the issued token. For a container, exOS's journal SHALL stay the source for the decision, and Macus's record SHALL name the same execution.

The record, the events, the logs and the errors SHALL NOT have the statement, the signature, the secret of a token, a digest of a plan or normal, an address, or the name, image, size or description of a container. The guides SHALL say that a confirmation protects Macus's commands, sockets and gateway, and does not separate two programs of the same account that use Macus's own files or the owner's `incus` command.

#### Scenario: Approved container in the audit trail

- **WHEN** the owner confirmed a container and exOS recorded the approval
- **THEN** Macus's record says so with the execution ID, and a search of the store and the logs finds neither its name nor its address or digest

#### Scenario: Canceled in the audit trail

- **WHEN** the owner cancels a confirmation
- **THEN** the record says that it was canceled and that nothing was decided
