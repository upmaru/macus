# Spec Delta

## ADDED Requirements

### Requirement: Stdio bridge

`macus mcp --token-file PATH [--state-dir DIR]` SHALL serve MCP over stdio by forwarding each request to the gateway's `/mcp` with the pinned gateway certificate, TLS 1.3 and the bearer token read from the file for that request, and writing each reply message as one line. Both paths SHALL be absolute. It SHALL add no tools, change no message, send none twice and never log message bodies. When the gateway refuses a request without naming its ID, the bridge SHALL add that ID. A notification SHALL write nothing to stdout, whatever the gateway answers, and an agent's JSON-RPC responses SHALL NOT be forwarded.

When the gateway cannot be reached the bridge SHALL answer that request with a JSON-RPC error whose data code is `macus_unavailable`, re-read the published endpoint, and keep running. The bridge SHALL NOT translate the handshake of earlier MCP versions.

#### Scenario: Search through the bridge

- **WHEN** Claude Code started with `macus mcp --token-file STATE/clients/claude.token` calls `search`
- **THEN** the gateway receives `POST /mcp` with that token and Claude Code receives the gateway's reply unchanged.

#### Scenario: Macus restarted

- **WHEN** the server restarts on a new port while the bridge runs
- **THEN** a request during the restart gets `macus_unavailable`, and the next request after the endpoint is published succeeds without restarting the bridge.

#### Scenario: Agent with an earlier MCP version

- **WHEN** an agent sends `initialize` with an MCP version that the gateway does not support
- **THEN** the agent receives the gateway's refusal, which names the supported version, with the ID of its request.

#### Scenario: Refused before the ID was read

- **WHEN** the gateway refuses a request with an error that has no ID
- **THEN** the agent receives that error with the ID of its request.

### Requirement: Bridge limits and cancellation

The bridge SHALL run at most eight requests at once and keep at most 64 more waiting. It SHALL refuse a further request at once with `too_many_requests`, and a message over 1 MiB with `message_too_large`, sending nothing in either case. When the agent sends `notifications/cancelled`, the bridge SHALL close the connection of that request, or drop it if it is still waiting, SHALL NOT forward the notification and SHALL NOT answer the request.

When the gateway has not answered `server/discover` within 2 seconds, the bridge SHALL close that connection and answer `macus_unavailable`. No other request SHALL have this limit.

#### Scenario: Cancelled request

- **WHEN** the agent cancels a request that is running
- **THEN** its connection is closed, the gateway receives no notification and the agent receives no answer to that request.

#### Scenario: Queue full

- **WHEN** eight requests run, 64 wait and the agent sends another
- **THEN** that one gets `too_many_requests` at once, and a cancellation sent after it still takes effect.

#### Scenario: Gateway hangs during the version check

- **WHEN** an agent sends `server/discover` and the gateway accepts the connection but does not answer
- **THEN** the agent gets `macus_unavailable` after 2 seconds, and the bridge keeps running.

### Requirement: Token file

The bridge SHALL NOT use a token file unless it is a regular file owned by the user with mode `0600`. Until it is, the bridge SHALL keep running, send nothing to the gateway and answer each request with `token_invalid`, naming the problem. It SHALL read the token for every request, so that a new or replaced token is used without restarting. An expired, revoked or unknown token SHALL yield `token_invalid` with the command that issues a new one: `macus mcp client add NAME` for the file of an agent client, with a note that this gives look only unless `--allow-changes` is added, and `macus server token issue` for any other file.

#### Scenario: Readable by others

- **WHEN** the token file has mode `0644`
- **THEN** each request gets `token_invalid` naming the file and its mode, and nothing is sent to the gateway.

#### Scenario: Agent started before its token exists

- **WHEN** Claude Code starts the bridge while `STATE/clients/claude.token` does not exist, and the owner then runs `macus mcp client add claude`
- **THEN** the first requests get `token_invalid` with that command, and the next request after it uses the new token without a new bridge.

#### Scenario: Token replaced

- **WHEN** `macus mcp client add claude` replaces the token while Claude Code's bridge runs
- **THEN** the next request uses the new token and the old token is refused by the gateway.

### Requirement: Agent client tokens

`macus mcp client add NAME [--allow-changes] [--expires-in DURATION] [--json]` SHALL issue a token with principal `agent:NAME` and a default expiry of 90 days, SHALL write the secret owner-only to `STATE/clients/NAME.token` and record the client without the secret in the server store, SHALL revoke the client's previous token after the new file is in place, and SHALL print which access the client now has and the command for that agent: for `claude`, `claude mcp add --scope user macus -- macus mcp --token-file <path>`; for `codex`, `codex mcp add macus -- macus mcp --token-file <path>`; for other names, the bridge command. The printed command SHALL name the state directory when it is not the default. A name SHALL have 1 to 63 lowercase letters, digits, `_` or `-` and start with a letter or digit. `macus mcp client remove NAME` SHALL revoke the token, mark the client removed and delete the token file, and `macus mcp client list` SHALL show names, access, scopes and expiry.

When the previous token cannot be revoked, `add` SHALL fail and say so, both tokens SHALL stay listed, and the next `add` or `remove` of that client SHALL revoke them. Only `macus mcp client add` SHALL issue a token with a principal `agent:NAME`.

#### Scenario: Add Codex

- **WHEN** the owner runs `macus mcp client add codex`
- **THEN** `STATE/clients/codex.token` exists with mode `0600`, the stored client holds no secret, and the output says that Codex may only look and gives `codex mcp add macus -- macus mcp --token-file <path>`.

#### Scenario: Remove

- **WHEN** the owner runs `macus mcp client remove codex`
- **THEN** Codex's bridge gets `token_invalid` on its next request, the client is `removed` and the token file is gone.

#### Scenario: Earlier token not revoked

- **WHEN** the server stops after the new token is in the file and before the previous one is revoked
- **THEN** `macus mcp client add` ends with an error, `macus mcp client list` shows both tokens, and the next `macus mcp client add` of that client leaves only its newest token valid.

### Requirement: Agent client output for programs

With `--json`, the commands SHALL print these objects and never a token's secret:

- `add`: `{"client": {…}, "replaced": BOOL}`. `client` has `name`, `allow_changes`, `scopes`, `token_id`, `token_state`, `created_at`, `expires_at`, `last_used_at`, `token_file`, `command` (the text for the owner to run) and `bridge` (the bridge command as a list of arguments, starting with `macus`). `replaced` says whether the client had a token.
- `list`: `{"clients": […]}` with the same fields except `command` and `bridge`, and with `in_token_file`, which says whether the client's file holds this token.
- `remove`: `{"removed": NAME}`.

`allow_changes` SHALL be `true` exactly when the token allows changes. Without `--json`, the access SHALL be shown as `Look only` or `Changes allowed`.

#### Scenario: App adds an agent

- **WHEN** the app runs `macus mcp client add codex --allow-changes --json`
- **THEN** `client.allow_changes` is `true`, `client.scopes` has the four scopes of that access, and the output holds no secret.

#### Scenario: File without the listed token

- **WHEN** the owner deleted `STATE/clients/codex.token` and runs `macus mcp client list --json`
- **THEN** the entry for `codex` has `in_token_file` `false`.

### Requirement: Access of agent clients

An agent client token SHALL carry exactly the scopes of one of two accesses:

- **look only:** `runtime.read` and `incus.read`;
- **changes allowed:** `runtime.read`, `incus.read`, `incus.write` and `incus.exec`.

`macus mcp client add NAME` SHALL issue look only unless `--allow-changes` is given for that token, also when the client had changes allowed before. Allowing changes for one client SHALL NOT alter another. `macus mcp client` and onboarding SHALL NOT issue any other scope, on first issuance or rotation, in particular `runtime.write`, `runtime.delete`, `incus.delete` or any `incus.native.*` scope. Only `macus server token issue --scope` SHALL issue those. A later change to the accesses offered SHALL NOT alter existing tokens.

#### Scenario: Look only by default

- **WHEN** the owner runs `macus mcp client add claude` for the first time
- **THEN** the token has exactly `runtime.read` and `incus.read`, and the output says that Claude Code may only look.

#### Scenario: Changes allowed for one agent

- **WHEN** `claude` and `codex` are look only and the owner runs `macus mcp client add claude --allow-changes`
- **THEN** the token of `claude` has exactly `runtime.read`, `incus.read`, `incus.write` and `incus.exec`, and the output says that changes are allowed
- **AND** the token of `codex` is unchanged and still look only.

#### Scenario: Back to look only

- **WHEN** `claude` has changes allowed and the owner runs `macus mcp client add claude`
- **THEN** the new token has exactly `runtime.read` and `incus.read`, the output says that Claude Code may only look, and the gateway refuses the old token.

#### Scenario: Look-only agent tries to act

- **WHEN** a look-only agent executes `incus_instance_exec` or `incus_instance_state_update`
- **THEN** `execute` answers `not_found`, `search` lists neither, and the instance is unchanged.

#### Scenario: Delete refused

- **WHEN** an agent with changes allowed executes `incus_instance_delete`
- **THEN** `execute` answers `not_found` and `search` never listed it.

#### Scenario: Mac folders out of reach

- **WHEN** that agent executes `macus_runtime_config_update` to share a folder of the Mac
- **THEN** `execute` answers `not_found` and the runtime's configuration is unchanged.
