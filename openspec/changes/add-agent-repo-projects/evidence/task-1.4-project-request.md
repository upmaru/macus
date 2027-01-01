# Task 1.4 — An agent asks for its project

The checks use isolated stores, real tokens at `/mcp` and a scripted exOS. No installation, VM, Incus, running exOS or real agent is involved.

**No agent of an installed Macus is offered this.** It exists on the exOS route alone, and every Macus refuses the switch to that route. Until tasks 1.5 and 3.1 are done, `project_requests` is one of the reasons.

| Check | Coverage |
| --- | --- |
| [`mcp_exos_test.exs`](../../../../server/test/macus_web/mcp_exos_test.exs), a request for a project | **Each answer:** `waiting` until the owner agreed, the project is made and exOS has confirmed the access, then `active` with its name, also with a new token. `denied` after a no. |
| The same part, repeated calls | Twelve at once make one request with one event. A call that ends at its limit or by a rollback says that the outcome is not known, and the next one finds out. |
| The same part, the limit | Of eight at once, three wait and five are refused. Those that wait still answer. One that ended makes room. Another agent has three of its own. |
| The same part, another agent's project | The answer is the same as for a repository without a project, while the project is made, is open and is closed again. |
| The same part, who may ask | Not found, in a search and in a call, for an agent that may only look, a token with all scopes that is no agent's, a token from before a switch or a rollback, and on the direct path. A replaced token is refused. Nothing is stored. An installed Macus without a switch is checked too. |
| The same part, the owner's answer | A token with every scope finds no operation that answers a request. A batch, further fields and invented names change nothing. |
| The same part, passwords | Twelve inputs with a password or in a wrong form, also as the name of a field, get one of five fixed answers. With logs at every level, the password is in no answer, log or file of the state. An address is in no log, event or crash report, also when the store refuses the record. |
| The same file, a create | Without a project, or with an empty one, exOS gets no request, the answer names the operation, and the key stays free. |
| The same file, the switch | Refused with `project_requests`. |
| [`project_records_test.exs`](../../../../server/test/macus/store/project_records_test.exs) | The limit with requests that end by an answer and by time. A denied address one second before a day is over and at that moment. It holds for this address and this agent only, and a project that the owner opens after a no counts. |

Each guard in the new code was broken once, 36 changes in all, and a test failed each time.

The operation documents, their generated list `docs/mcp-operations.md` and the scopes of tokens are unchanged. The result of a search fits the output schema of the tool.

## Repeat with local dependencies

From `server`:

```sh
export MIX_ENV=test HEX_OFFLINE=1
mix test --warnings-as-errors test/macus/store/project_records_test.exs test/macus_web/mcp_exos_test.exs
```

## Still open

- **Tasks 1.5 and 3.1:** nothing opens a project or shows a request to the owner yet. The tests answer in the store.
- **The name of an argument beside `input`** is checked by the MCP library before Macus sees the call. If an agent puts a link there, the error names it to this agent. It is in no log, and that holds for every operation.
- **A bare token** that an agent sends as the name of a folder is stored with the request. Macus cannot tell it from a name.
- A real agent that reads the description: task 4.1.
