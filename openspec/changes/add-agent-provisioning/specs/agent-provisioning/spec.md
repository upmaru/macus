# Spec Delta

## ADDED Requirements

### Requirement: Provisioning through MCP

Macus SHALL expose ExOS `agents.provision`, `agents.access.enable`, `agents.access.disable`, `agents.sign_in.start` and `agents.revoke` through its MCP `search` and `execute`, subject to ExOS policy. A request naming a relayed provider that is not registered and provisioned in Macus SHALL be refused with `provider_not_configured` before it reaches ExOS.

#### Scenario: External agent requests Codex

- **WHEN** an external agent executes `agents.provision` for Codex on a registered OpenAI model
- **THEN** ExOS returns a plan awaiting the owner's approval.

#### Scenario: Unconfigured provider

- **WHEN** the request names a provider the owner has not added
- **THEN** Macus refuses with `provider_not_configured` and ExOS receives nothing.

### Requirement: Provisioning approval

The approval for an `agents.provision` plan SHALL show the program, the model and provider or subscription account, the instance, the budgets, the optional task and the requesting agent.

#### Scenario: Owner reviews

- **WHEN** the owner opens a pending provisioning plan
- **THEN** every listed field is shown before approval.

### Requirement: Sign-in requests

Macus SHALL show each `agents.sign_in_required` event in Waiting for you with the instance, program, account kind, code and expiry. Opening the sign-in SHALL open the verification URL in the owner's browser only when its host is on the program's allowlist, and SHALL be refused otherwise. The request SHALL clear when ExOS reports the account linked or the request expires. Macus SHALL NOT read, store or copy subscription tokens, and SHALL NOT copy the Mac's own credentials into an instance.

#### Scenario: Owner signs in Codex

- **WHEN** the owner chooses Open sign-in for a Codex request
- **THEN** the OpenAI verification page opens in their browser with the code shown
- **AND** the request clears when ExOS journals `agent_account_linked`.

#### Scenario: Non-allowlisted link

- **WHEN** a sign-in request carries a URL whose host is not on the program's allowlist
- **THEN** Macus refuses to open it and reports the refusal.

#### Scenario: Paste-code login

- **WHEN** the program asks for a pasted code
- **THEN** Open terminal opens the instance terminal on the login session.

### Requirement: Provisioned agents on the Agents graph

The Agents graph SHALL show each provisioned agent with its program, model or subscription account, spend today, home instance and requesting agent.

#### Scenario: Lineage

- **WHEN** Claude on the Mac provisions pi in `agents-sandbox/pi-1`
- **THEN** the graph shows pi homed in `pi-1` with a requested-by link to Claude.

### Requirement: Revocation

`macus agents revoke <instance>` SHALL execute `agents.revoke` as the owner, ending the instance agent's MCP access, model access and stored subscription sign-in.

#### Scenario: Revoke

- **WHEN** the owner revokes `agents-sandbox/codex-1`
- **THEN** its relay and MCP requests fail and its linked account is removed from the Models page.
