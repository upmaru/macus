# Spec Delta

## ADDED Requirements

### Requirement: Agent projects delivered to the appliance

The agent projects in the server's store SHALL be the only source for the projects that the certificate of exOS covers in Incus. The server SHALL sign the whole list in the format of exOS with its key for exOS, and SHALL send it over the private runtime socket whenever the appliance reports another one, on every route of the agents. The daemon SHALL pass it on unchanged and SHALL refuse it while the runtime is not ready or an upgrade, a rollback or another operation runs. The gateway SHALL NOT publish this route.

- The server SHALL sign the list for the start of the VM that the full report names, and again after each start.
- The server SHALL store each list before it sends it, and SHALL raise its number when the projects, the generation or the revoked certificates change, and only then.
- The list SHALL revoke every earlier certificate that the server knows, up to the newest 64, and never the present one.

#### Scenario: After a start

- **WHEN** the runtime becomes ready and reports that no list is in force
- **THEN** the server signs the present list for this start, sends it with the same number and makes no new record

#### Scenario: Projects named before the switch

- **WHEN** the owner names the projects while agents use the direct path
- **THEN** the certificate covers them, and no request of an agent changes its path

#### Scenario: During an upgrade

- **WHEN** an upgrade runs and is not committed
- **THEN** the new root gets no list

#### Scenario: Lost answer

- **WHEN** the answer to a list is lost
- **THEN** the server reads the full report and sends again only if the list is not in force

#### Scenario: Replaced certificate comes back

- **WHEN** a restored backup brings back a certificate that the owner had replaced
- **THEN** the list asks for the present generation, and that certificate is replaced before it covers a project

#### Scenario: Certificate was lost

- **WHEN** the full report names a new certificate that nobody asked for
- **THEN** the next list revokes the earlier one, and doctor says that there is a new one

### Requirement: Closing a project to agents

The owner SHALL be able to close agent projects at any time with `macus mcp client projects`, also the last one and also while agents use exOS. A project that Macus made SHALL close with the command that `add-agent-repo-projects` defines. Opening a project while agents use exOS SHALL follow `add-agent-repo-projects`, and SHALL be refused until that is built.

- Closing SHALL take the project off the certificate and off the grants of all agents. Neither SHALL wait for the other. What agents may do in other projects SHALL stay without a new agreement.
- Macus SHALL say that a project is closed only when Incus and exOS have confirmed it. Until then it SHALL say which one has not, and SHALL keep trying.
- A create that Incus has accepted SHALL finish. Closing SHALL NOT wait for it. If exOS did not learn its end before, its execution SHALL end as `indeterminate`. No later request SHALL change anything in the project.
- When the owner closes a project, Macus SHALL say that exOS cannot report the end of a create that was running there, and where to look for the instance.
- Closing SHALL NOT stop, change or delete an instance.

#### Scenario: Closed while agents use exOS

- **WHEN** agents may use `agents` and `builds`, and the owner closes `builds`
- **THEN** reads and requests for creates in `builds` are refused, and `agents` works as before

#### Scenario: Create under way

- **WHEN** Incus has accepted a create in a project that the owner then closes
- **THEN** the instance is made and belongs to the owner, and the execution ends as `indeterminate`, unless exOS learned the end before
- **AND** the owner has read where to look for the instance, and the agent is not told that nothing was created

#### Scenario: Approved and not submitted

- **WHEN** a create was approved and its project is closed before the provider sends it
- **THEN** nothing is made, and the execution ends as `not_submitted`

#### Scenario: Waiting for approval

- **WHEN** a create waits for the owner and its project is closed
- **THEN** it can no longer be approved, and nothing is made

#### Scenario: exOS does not answer

- **WHEN** the owner closes a project while exOS is down
- **THEN** Incus refuses exOS there at once, and Macus says that exOS has not confirmed yet

#### Scenario: Incus does not answer in the VM

- **WHEN** the owner closes a project, and the report has the number of the new list but still names that project or gives `incus_unavailable`
- **THEN** Macus says that Incus has not confirmed yet, also in `macus mcp client list`, and says that the project is closed only after a report without both

#### Scenario: Runtime is off

- **WHEN** the owner closes a project while the VM is off
- **THEN** after the next start exOS never reaches that project

#### Scenario: Opening another project

- **WHEN** the owner names a new project while agents use exOS, and `add-agent-repo-projects` is not built yet
- **THEN** Macus refuses it, changes nothing and says why

### Requirement: Replacing the exOS certificate

`macus exos incus-certificate replace` SHALL replace the certificate of exOS after the owner has confirmed it. It SHALL say before that a create under way can end as not known. It SHALL do so by asking the program in the appliance for a higher generation in a signed list. Macus SHALL NOT raise the generation by itself, and SHALL warn from 90 days before the end of the certificate. A certificate that was replaced SHALL stay recorded as replaced. An agent, a bearer token, `/mcp` and the gateway SHALL NOT be able to replace it.

#### Scenario: Owner replaces it

- **WHEN** the owner confirms the replacement
- **THEN** exOS uses a new certificate with the same projects, and the store has the old one as `replaced`

#### Scenario: Incus can still have the old one

- **WHEN** the full report names the new certificate, but Incus has not confirmed the list that revokes the old one
- **THEN** Macus says that the replacement is outstanding, and a second call replaces nothing

#### Scenario: Lost certificate restored before replacement

- **WHEN** a backup restores a lost certificate that Incus had previously removed, and the owner replaces it
- **THEN** Macus waits for Incus to confirm a new list revoking that fingerprint, even if 64 other certificates were used since it was first made

#### Scenario: A backup restores an already replaced certificate

- **WHEN** a backup restores a certificate the owner replaced and its trust entry in Incus
- **THEN** it stays replaced, its return counts once among the newest 64, and Macus waits for a new confirmed revocation even if Incus had confirmed an earlier one

#### Scenario: Unverified running appliance

- **WHEN** the host of the running appliance's data disk is unknown or differs from the store
- **THEN** Macus uses no certificate report from it, refuses replacement and the switch, and shows no working project access

#### Scenario: Not confirmed

- **WHEN** the command runs without a confirmation, or with `--json` and without `--confirm`
- **THEN** nothing is changed

#### Scenario: Server stops in between

- **WHEN** the server stops after it has sent the list
- **THEN** after its start it sends the same generation, and the new certificate is not replaced again

#### Scenario: Runtime is off

- **WHEN** the owner confirms the replacement while the VM is off
- **THEN** Macus says that it is outstanding, and it happens after the next start

#### Scenario: Damaged files and a new store

- **WHEN** the files in the VM are damaged, the store has no certificate, and the owner confirms the replacement
- **THEN** the store has the request, the list asks for a generation above every earlier one, and exOS uses a new certificate

#### Scenario: Near its end

- **WHEN** the certificate ends in less than 90 days
- **THEN** status and doctor give the date and the command

### Requirement: Access of exOS to Incus shown

`macus runtime status` and `macus doctor` SHALL say if exOS cannot use Incus or one of the agent projects, why, and what the owner can do. They SHALL report a change that was made by hand in Incus and put back. The health that the gateway publishes SHALL have only the state and the reason of this access, each one of a fixed set of words. The status that the gateway publishes SHALL say nothing about this access. Neither SHALL have a project, a fingerprint, the address of the listener or a text of the guest about it. The full report SHALL be only on a private route of the daemon. The gateway SHALL refuse that route for every token and method, and no MCP operation SHALL use it.

- While agents use exOS, `look` and `create` in `project_access` SHALL be `working` only in a project that the certificate covers. A project that was left out SHALL be `refused`, one that the list has not reached yet `waiting`, and one that the appliance does not report `unknown`.
- Macus SHALL refuse the switch of agents to exOS until the access is `ready` and covers every agent project.
- Every list and every certificate SHALL be a record whose state changes only through Eventful, with who changed it and why. No record, log or answer SHALL contain the private key.

#### Scenario: Project is not restricted

- **WHEN** the owner has named a project that is not restricted in Incus
- **THEN** doctor names it and the reason, `project_access` has `refused` there, and the switch is refused

#### Scenario: Look-only agent reads the runtime status

- **WHEN** an agent with `runtime.read` reads the public status and the public health of the runtime
- **THEN** the status says nothing about this access, the health has only its state and its reason, and neither has a name of a project, a fingerprint, the address of the listener or a text of the guest about it

#### Scenario: Guest sends an unknown reason or field

- **WHEN** the guest reports a reason that Macus does not know, or a new field
- **THEN** public health says `other` for the reason, and does not have the field

#### Scenario: Agent asks for the full report

- **WHEN** a client with every scope asks the gateway for the private route, with `GET` or `PUT`
- **THEN** it is refused, and the daemon gets no request

#### Scenario: Host verification is interrupted

- **WHEN** the host comparison fails and then succeeds while the server waits for an answer
- **THEN** the earlier answer is discarded and any minute of waiting before a startup warning begins again with a fresh observation

#### Scenario: Guest stops answering

- **WHEN** the server asks for the full report, and the guest or the program does not answer
- **THEN** it gets an error or `unavailable`, and never an earlier report

#### Scenario: Put back after a change by hand

- **WHEN** the appliance reports that the entry in Incus was corrected
- **THEN** doctor says when, and the record of the list has the events for the change and the correction
