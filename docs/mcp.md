# MCP: search and execute

Connect an agent to Macus and it can manage your containers, virtual machines and the Linux system they run on. You decide what each agent may do.

First [start Macus](../README.md#start-macus). Then add your agent:

```bash
macus mcp client add claude
```

This makes a token for the agent and prints one more command. Run that command, and the agent is connected. The agent can look at everything and change nothing. That includes the settings of your instances, so it can see a password you stored there.

## Connecting

There are two ways to connect. Use the bridge if your agent starts MCP servers as commands, as Claude Code and Codex do. Use the address if your agent connects to a URL.

### With the bridge

`macus mcp client add NAME` prints what to run next:

| Name | It prints |
| --- | --- |
| `claude` | `claude mcp add --scope user macus -- macus mcp --token-file PATH` |
| `codex` | `codex mcp add macus -- macus mcp --token-file PATH` |
| Any other name | `macus mcp --token-file PATH`, the command to give to your agent |

Macus doesn't change your agent's settings itself. Both agents then use Macus in all your projects. To use it only in the project folder you are in, leave out `--scope user` for Claude Code.

You choose what the agent may do each time you add it:

| Command | What the agent can do |
| --- | --- |
| `macus mcp client add claude` | Look only. It gets the scopes `runtime.read` and `incus.read` |
| `macus mcp client add claude --allow-changes` | Also create, change and stop instances, and run commands in them. It gets `incus.write` and `incus.exec` too |

With `--allow-changes`, Macus doesn't ask you before each step. Neither choice lets the agent use the delete operations, change the Linux system or use the native Incus operations. For those, [issue a token yourself](#with-your-own-token).

- **Replace a token.** Add the client again. The old token stops working, and the next request uses the new one. You don't have to restart the agent. Say `--allow-changes` again if the agent should keep it: without it, the new token can only look.
- **Expiry.** A token works for 90 days. Choose another time with `--expires-in`, such as `7d`.
- **See your agents.** `macus mcp client list` shows each agent, its access and when its token expires.
- **Stop an agent.** `macus mcp client remove claude` revokes the token and deletes its file.

The agent starts the bridge itself and talks to it over stdio. You don't copy the token, and there is no certificate to trust: the bridge accepts only the certificate that your Macus server published. If you restart Macus, the bridge finds it again by itself.

Your agent must use MCP version `2026-07-28` over stdio. If it uses only an earlier version, it reports an "unsupported protocol version" and doesn't connect. Start Macus before the agent, because an agent chooses the version when it connects.

These versions should connect with their default settings:

| Agent | From version | If it's older |
| --- | --- | --- |
| Claude Code | 2.1.292 | It may not connect. Update it |
| Codex | 0.173.0 | It doesn't connect, because the feature `mcp_connection_sharing` is off |

The versions come from Claude Code's changelog and Codex's source code. We haven't tested the connection with either agent yet. If Claude Code doesn't connect, check that `MCP_PROTOCOL_NEGOTIATION` isn't set to `legacy`.

[How the bridge works](#the-bridge) has the details.

#### With your own token

To choose the scopes yourself, issue a token and give its file to the bridge:

```bash
macus server token issue --principal agent --scope incus.read --scope incus.delete \
  --expires-in 7d --output "$HOME/agent.token"
macus mcp --token-file "$HOME/agent.token"
```

The token is in the new file `agent.token`. Macus never shows it again. If you use another state directory, add `--state-dir` and its full path.

- Only you may be able to read the token file. `macus server token issue` makes it that way (mode `0600`). The bridge uses no other file, and no links. It then answers every request with `token_invalid` and says what is wrong.
- To replace the token, remove the file and issue a new token with the same `--output`. Then revoke the old one.

### With the address

[Issue a token](#with-your-own-token), then give your MCP client three things:

| Setting | Value |
| --- | --- |
| Address | `https://127.0.0.1:8443/mcp`, using MCP Streamable HTTP |
| Header | `Authorization: Bearer TOKEN`, with the token from the file |
| Certificate to trust | `~/.tama/incus-mac/server/gateway.crt` |

Macus makes its own certificate, so your client must be told to trust it. If you [set up another address or certificate](server.md#lan-or-remote-https), use those instead. If you use another state directory, look for `server/gateway.crt` there.

To stop an agent, find its token's ID and revoke it:

```bash
macus server token list
macus server token revoke ID
```

Requests that are still running end within 5 seconds.

## Scopes decide what an agent sees

A scope is a permission. [`macus mcp client add`](#with-the-bridge) chooses the scopes for you. With `macus server token issue`, repeat `--scope` to give an agent more than one. An agent can only find and run the operations its scopes allow. For any other operation, Macus answers `not_found`.

| Scope | What the agent can do |
| --- | --- |
| `runtime.read` | See the Linux system's status, progress, health, capabilities and configuration |
| `runtime.write` | Create, start, stop and restart the Linux system, and replace its configuration |
| `runtime.delete` | Force the Linux system to stop, or delete it. Needs confirmation |
| `incus.read` | See the server, projects, instances, images, networks, storage and operations |
| `incus.write` | Change instances, their state, images and snapshots, and cancel an operation |
| `incus.exec` | Run one command at a time in an instance you name |
| `incus.delete` | Delete workloads, and restore over existing data. Needs confirmation |
| `incus.native.read`, `incus.native.write`, `incus.native.delete`, `incus.native.admin` | Use the native Incus operations directly. An agent gets these only when you name them. No other scope includes them |

An *instance* is a container or a virtual machine.

A scope doesn't skip an operation's own checks. For example, a delete still needs its confirmation value, and Macus still applies its rules about projects and image sources. Some changes need the Linux system to be stopped first.

## What the agent gets

Macus gives an agent exactly two tools: `search`, to find an operation, and `execute`, to run it. The [operation list](mcp-operations.md) shows everything they can do.

Operations come in two groups, called *cassettes*. `macus` holds the operations for the Linux system itself. `opsmaru_incus` holds the operations for Incus.

The rest of this page is for people who write agents or MCP clients.

## `search`

Finds operations. All arguments are optional.

| Argument | Meaning | Bounds |
| --- | --- | --- |
| `query` | Words to look for in operation IDs, summaries, tags, descriptions and input fields. Each word matches the start of a word, and all must match. Leave it out to list operations | At most 512 characters |
| `cassette` | Only this cassette: `macus` or `opsmaru_incus` | |
| `source` | Only this source: `macus`, `opsmaru_incus` or `opsmaru_incus_native` | |
| `tags` | Only operations that have every tag | At most 16 |
| `limit` | How many results to return | 1 to 20, default 5 |
| `include_schemas` | Include the input schema of each result | Default `true` |

```json
{"name": "search", "arguments": {"query": "instance list", "limit": 3}}
```

The response is `{"results": [...], "truncated": bool}`. Results from both cassettes are ranked together. Each result has:

- `cassette`, `cassette_version`, `operation_id` and `source`
- `summary`, `description` and `tags`
- `scopes`, `destructive` and `bounds`
- `confirmation`, which is `null` or `{field, description}`
- `input_schema`, unless you left schemas out

The whole response stays within 64 KiB. When there is too much to return:

1. Descriptions longer than 1024 characters are cut and marked `description_truncated`.
2. Input schemas are dropped, starting with the lowest-ranked results, and marked `schema_omitted`.
3. Results are dropped from the end, and `truncated` is `true`.

A bad argument returns `invalid_arguments`. While the operations are still loading, you get `not_ready`.

## `execute`

Runs one operation that `search` found. All three arguments are required.

| Argument | Meaning |
| --- | --- |
| `cassette` | Copy it from the search result |
| `operation_id` | Copy it from the search result |
| `input` | A JSON object that matches the result's `input_schema`, with its confirmation field if it has one. At most 1 MiB |

This deletes the instance `c1`:

```json
{
  "name": "execute",
  "arguments": {
    "cassette": "opsmaru_incus",
    "operation_id": "incus_instance_delete",
    "input": {"name": "c1", "confirm": "c1"}
  }
}
```

A success is `{"cassette", "operation_id", "source", "result"}`. `result` is the operation's own output.

Macus checks the input before it runs the operation. It runs the operation at most once.

### Errors and `dispatched`

Every error says whether the operation ran:

- `dispatched: false` means nothing happened. You can fix the call and try again.
- `dispatched: true` means the operation may have changed something. Check with a read operation before you try again. Macus never retries a change by itself.

| Error | `dispatched` | Meaning |
| --- | --- | --- |
| `batch_too_large` | false | The batch has more than 32 calls |
| `batch_refused` | false | A step in the batch failed its checks. `details` names the step |
| `mixed_sources` | false | The steps of the batch don't all use one source |
| `not_batchable` | false | Macus runs one operation per `execute` call. It refuses a batch and runs none of it |
| `not_found` | false | There is no such cassette or operation, or your scopes hide it |
| `not_ready` | false | The operations, or this cassette, are still loading. Try again shortly |
| `no_executor` | false | Nothing can run operations from this source |
| `invalid_input` | false | `input` is not an object, is larger than 1 MiB, or doesn't match the schema. `details` lists up to 16 JSON pointers that failed |
| `confirmation_required` | false | The confirmation field is missing or empty |
| `operation_error` (in place of `error`) | true | The operation returned its own error. Examples are a wrong confirmation value, a rule that refused it, or an Incus error with its code |
| `dispatch_failed` | true | Something failed while the operation ran, or it gave no result within the [time limit](#connection-limits) |
| `invalid_output` | true | The operation ran, but its result didn't match its schema. `details` has the identity fields Macus knows |

Errors with `dispatched: true` are returned as MCP tool errors.

### Long-running work

Each call waits for a limited time. There are no MCP tasks or task handles.

- **Incus changes** return an `operation_id` with the `status` `completed`, `running`, `failed` or `uncertain`. Follow a `running` one with `incus_operation_get` or `incus_operation_wait`. Cancel it with `incus_operation_cancel`.
- **Starting, stopping or restarting the Linux system** waits up to 25 seconds. If it takes longer, you get `status: "uncertain"` and the work goes on. Follow it with `macus_runtime_progress` or `macus_runtime_status`.
- **`incus_instance_exec`** runs one command that needs no typing. It stops the command after 30 seconds, or after the `timeout_seconds` you set, at most 300, and returns the output so far with `timed_out: true`. Your MCP client must wait that long too, and up to 30 seconds more. If it disconnects first, the command is stopped. It takes up to 64 KiB of `stdin` as a string. It returns up to 64 KiB each of output and errors, and marks longer output as truncated.

### Readiness

The server loads its operations each time it starts. Until a cassette is loaded, calls that name it answer `not_ready`. If one cassette can't be loaded, the error tells you how to repair it and the other keeps working.

This is separate from the Linux system: an agent can search while Linux is stopped. The operations come with Macus. It never downloads them at startup.

## Connection limits

| | |
| --- | --- |
| Request | `POST` to `/mcp` only, MCP protocol `2026-07-28` (stateless). `GET` returns 405. Longer paths return 404 |
| Token | Needed on every request. A missing, unknown, expired or revoked token returns 401 with `Bearer error="invalid_token"`, before any tool runs |
| Body | At most 1 MiB. A larger one returns 413 |
| Time | 30 seconds per call. A call that runs a command gets the command's timeout plus 30 seconds |
| Connections | At most 1024 at once, shared with the runtime API and Incus clients |
| Ended access | Revoking a token, or letting it expire, ends its running requests within 5 seconds |

See [Bearer tokens](server.md#bearer-tokens) for more about tokens.

## The bridge

`macus mcp` reads one JSON-RPC message per line from stdin and writes one per line to stdout. Each message becomes one `POST /mcp`, unchanged. The headers that Streamable HTTP needs come from the message. The bridge adds no tools, and the scopes and limits on this page apply to it too.

- **Replies.** A JSON reply is one line. An event stream is one line for each message, written as it arrives. A notification writes nothing. The gateway's early refusals have no `id`, so the bridge adds the request's.
- **Parallel requests.** Up to 8 requests run at once. Up to 64 more wait in the bridge, and it refuses the next one with `too_many_requests`.
- **Checking the version.** If Macus doesn't answer `server/discover` within 2 seconds, the bridge answers with `macus_unavailable` and keeps running. No other request has this limit. Agents may treat a server that gives no answer as one with an earlier MCP version.
- **Cancelling.** `notifications/cancelled` closes the connection of that request, which is how MCP cancels over HTTP. The gateway then stops the work. The notification itself isn't sent.
- **Ending.** When the agent closes stdin or ends the process, the running requests are closed.
- **Privacy.** Stdout holds only MCP messages. Stderr holds only connection problems, never a message or a token. The bridge writes no files.

The bridge never sends a message twice. When it answers a request itself, it uses a JSON-RPC error with these fields in `data`:

| `code` | Meaning |
| --- | --- |
| `macus_unavailable` | The bridge can't reach the server, the certificate is wrong, or the connection ended without an answer. Later requests try again |
| `token_invalid` | The token is expired, revoked or unknown, or its file can't be used. `command` shows how to issue a new one. For an agent client it is `macus mcp client add`, which gives look-only access unless you add `--allow-changes` |
| `too_many_requests` | 8 requests are running and 64 are waiting. Try again when one is done |
| `message_too_large` | The message is larger than 1 MiB |
| `parse_error`, `invalid_message` | The line isn't JSON, or isn't one JSON object |

`dispatched` means the same as [in `execute`](#errors-and-dispatched): `false` if nothing ran, `true` if the request may have run.

## Not provided

Macus leaves these out on purpose:

- A separate MCP tool for each operation. The list of operations can grow without changing the tools.
- MCP tasks, notifications, subscriptions, resources, resource templates, prompts and completions. These methods answer "method not found".
- A second MCP address. [The bridge](#the-bridge) is a stdio client of the same one.
- Interactive commands, terminals, consoles and streamed input. Use the `incus` command for those.
- A shell on your Mac, or requests to any address the agent chooses. An agent can't pick another backend, socket, owner or cluster.
