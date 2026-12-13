# Spec Delta

## ADDED Requirements

### Requirement: Stdio bridge

`macus mcp --token-file PATH [--state DIR]` SHALL serve MCP over stdio by forwarding each message to the gateway's `/mcp` with the pinned gateway certificate, TLS 1.3 and the bearer token read from the file for that request, and writing each reply message as one line. It SHALL add no tools, change no message, keep the 1 MiB body limit, and never log message bodies. When the gateway cannot be reached it SHALL answer that request with a JSON-RPC error whose data code is `macus_unavailable`, re-read the published endpoint, and keep running.

#### Scenario: Search through the bridge

- **WHEN** Claude Code started with `macus mcp --token-file STATE/clients/claude.token` calls `search`
- **THEN** the gateway receives `POST /mcp` with that token and Claude Code receives the gateway's reply unchanged.

#### Scenario: Macus restarted

- **WHEN** the server restarts on a new port while the bridge runs
- **THEN** a request during the restart gets `macus_unavailable`, and the next request after the endpoint is published succeeds without restarting the bridge.

### Requirement: Token file

The bridge SHALL refuse to start unless the token file is a regular file owned by the user with mode `0600`, and SHALL read the token for every request, so that a replaced token is used without restarting. An expired, revoked or unknown token SHALL yield `token_invalid` with the command that issues a new one.

#### Scenario: Readable by others

- **WHEN** the token file has mode `0644`
- **THEN** `macus mcp` exits with an error naming the file and its mode, and sends nothing.

#### Scenario: Token replaced

- **WHEN** `macus mcp client add claude` replaces the token while Claude Code's bridge runs
- **THEN** the next request uses the new token and the old token is refused by the gateway.

### Requirement: Agent client tokens

`macus mcp client add NAME [--expires-in DURATION] [--json]` SHALL issue a token with principal `agent:NAME`, the `delegation` profile and a default expiry of 90 days, SHALL write the secret owner-only to `STATE/clients/NAME.token` and record the client without the secret in the server store, SHALL revoke the client's previous token after the new file is in place, and SHALL print the command for that agent: for `claude`, `claude mcp add macus -- macus mcp --token-file <path>`; for `codex`, `codex mcp add macus -- macus mcp --token-file <path>`; for other names, the bridge command. `macus mcp client remove NAME` SHALL revoke the token, mark the client removed and delete the token file, and `macus mcp client list` SHALL show names, scopes and expiry.

#### Scenario: Add Codex

- **WHEN** the owner runs `macus mcp client add codex`
- **THEN** `STATE/clients/codex.token` exists with mode `0600`, the stored client holds no secret, and the output is `codex mcp add macus -- macus mcp --token-file <path>`.

#### Scenario: Remove

- **WHEN** the owner runs `macus mcp client remove codex`
- **THEN** Codex's bridge gets `token_invalid` on its next request, the client is `removed` and the token file is gone.

### Requirement: Delegation scope profile

The base `delegation` profile SHALL contain exactly `runtime.read`, `incus.read`, `models.read`, `instance.mounts`, `agents.provision` and `agents.tasks`, and SHALL NOT contain `runtime.write`, `runtime.delete`, `incus.write`, `incus.exec`, `incus.delete` or any `incus.native.*` scope.

At issuance or rotation, Macus SHALL extend the base only with `policy.read` and `policy.propose` when `add-policy-drafts` is enabled and independently with `sites.preview` when previews in `add-network-map` are enabled. Changing either setting SHALL NOT alter existing credentials. No combination SHALL include skill scopes, toolchain scopes or owner decisions.

#### Scenario: Preview scope follows issuance

- **WHEN** a client receives a delegation token with previews disabled and the owner later enables previews
- **THEN** the existing token still lacks `sites.preview` and a newly issued or rotated token includes it
- **AND** tokens issued after previews are disabled omit that scope, regardless of the policy drafts setting.

#### Scenario: Optional skill scopes stay explicit

- **WHEN** onboarding issues or rotates a `delegation` credential, including on a host supporting upmaru/macus#93
- **THEN** the token carries neither `skills.read` nor `skills.install`
- **AND** only explicit owner issuance can add these scopes to a separate credential, subject to ExOS grants, without authorizing source mutations.

#### Scenario: No exec

- **WHEN** an agent with a `delegation` token executes `incus_instance_exec`
- **THEN** `execute` answers `not_found` and `search` never listed it.
