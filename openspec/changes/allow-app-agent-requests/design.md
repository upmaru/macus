# Design

**Status: proposed.** Nothing of it is built or was run. It was compared with Macus `9d55791`, exOS `52766f4` and opsmaru-desktop `3d7619d`.

## Context

The owner's choices are recorded in the plan of the desktop app. These three concern Macus:

| Choice, accepted on 30 December 2026 | What stands against it here |
| --- | --- |
| The app answers with the bundled `macus`, and a yes asks for Touch ID or the password of the Mac | The list of what the app may run has neither requests nor projects |
| A live topic carries requests, projects and how agents work, and no text of an agent | `/live` has no such topic |
| The app reads the details of a request only while the owner has it open | Decision 15 of `route-workloads-through-exos` says that Macus.app never gets sealed content |

How agents work while none has access was a fourth gap. It is [merged](https://github.com/upmaru/macus/pull/189) as `workload_route` in `macus mcp client list --json`.

## Goals / Non-Goals

The owner can answer in the app, and the app gets no more than that needs. No new way into Macus, no scope that approves, and no copy of a preview.

## Decisions

### 1. The way of an answer

```text
/live, topic agent-requests ──► app: "claude waits, for shop, until 14:05"
                                 │ the owner opens it
                                 ├─ macus mcp project requests ID --json ──► control socket ──► details
                                 │ the owner answers, for a yes with Touch ID
                                 └─ macus mcp project approve ID --json … ──► control socket ──► result
```

The app already runs its bundled `macus` for the access of agents. Requests go the same way. **The gateway gets no route that answers,** so no token and no certificate can approve anything.

**The app never runs `macus` by itself for this.** A new request, a change on the topic, a start of the app or a timer reads nothing. After an answer that got lost, the app may ask once what became of it. That belongs to the press that sent the answer.

### 2. What the app may run

| Command | After which action |
| --- | --- |
| `macus mcp project list`, `macus mcp project list PROJECT` | Opens the page of a project or the history, or presses **Read again** |
| `macus mcp project requests ID` | Opens a request |
| `macus mcp project approve ID`, `deny ID` | Answers it |
| `macus mcp project open`, `add`, `remove`, `address`, `close` | Confirms the card for it |

Each with `--json`. Everything else of `macus mcp project` stays in the terminal: `automatic`, and `normal` without a request.

**One set of commands answers both kinds.** `add-agent-repo-projects` plans `requests`, `approve` and `deny` for projects. Task 2.11 of `route-workloads-through-exos` plans the same for containers and names no command. A container is always asked for in a project, so `macus mcp project requests` lists both. The ID says which kind it is, and the app needs no second form.

### 3. The form with `--json`

- **It never asks in the terminal.** The values that a person would confirm are arguments. If one is missing, the command changes nothing and says which.
- **An answer names what was shown:**

  | Kind | `approve` needs |
  | --- | --- |
  | Container | `--plan` with the `plan_sha256` of the details |
  | Container, with a new normal | That, and `--normal -`. The whole normal comes on stdin, with the revision that it replaces |
  | Project | `--revision` with the revision of the request. It changes when the kind changes or another agent joins or leaves, because the owner then agrees to something else |

- **`deny` needs only the ID,** also if the details cannot be opened. It gives nobody anything. exOS wants a `plan_sha256` with every decision, so Macus takes the one of the waiting item. That is the plan that the owner saw, because a waiting request has one plan for its whole life. Another plan is another request with another ID.
- **What can change while a container request waits is the normal,** and not the plan. Then exOS refuses the new normal, and the result is `changed`. A `--plan` that does not fit the ID gives `changed` too, and nothing is decided.
- **The result** is one of `recorded`, `changed` with the present request, `normal_not_possible`, `ended` with how it ended, and `unknown`. `recorded` does not say that a container was made. The end comes from exOS.
- **`unknown` is not sent again.** Macus sends one decision to exOS for each command. exOS answers the same decision on the same plan a second time without deciding again, but the owner may have changed their mind.
- **The details go to stdout only,** which is a pipe to the app. No detail and no normal stands in an argument, because other programs can read those. The text of an agent is a JSON string, and the app shows control and direction characters visibly.

### 4. The topic `agent-requests`

One topic, read-only, versioned like the others. A join answers with the whole state, and changes follow.

| Part | Fields |
| --- | --- |
| `workload_route` | `direct` or `exos` |
| `projects` | `name`, `state`, whether Macus made it, the steps of an opening with their times, and `agents`: each with its name and whether exOS confirmed its access |
| `requests` | `id`, `kind`, `agent`, `project`, `asked_at`, `ends_at` |

- **An ended request is pushed once with its `end`** and is then gone from the list. Who was not joined finds it in the history.
- **What is left out:** the address and the name of a folder as the agent sent them, the description, the name of the container, its image and its size, what differs from the normal, and every digest. The kind says for a request to join that another agent is there, and not which one.
- **The one exception is the name of the project.** Macus makes it from the address or the folder, so a folder `shop` gives a project `shop`, and an agent has an influence on it. It has at most 63 characters of `a` to `z`, `0` to `9` and `-`. For a request it is the name that the project would get. Without it the app could not say what somebody waits for.
- **Two sources, two states.** Requests for projects and the projects are in Macus's store. Requests for containers are in exOS. If exOS does not answer, `containers` is `unavailable` with the reason, their requests are not shown as current, and the rest stays.

**Who may join.** Only the owner-local credential, as for `access`. The app has it. A certificate is not enough, also not one with the `incus` scope, and neither is any token of an agent. So a remote client does not learn which agents and projects there are.

**Where the agent and the project of a container request come from.** The waiting item of exOS names neither. Macus reads the journal entry at its `sequence`, which has both as fields, and never opens the preview for this.

**Macus then reads as the owner without a command.** Until now it signs as `macus:owner` only for the control socket and to check the journal. For this topic it also signs `GET /executions`, `GET /journal` and the join of `activity:{target}`, with the scopes of [decision 16](../route-workloads-through-exos/design.md#16-what-the-owner-may-see-and-decide-in-exos). This happens only while somebody is joined, once for all of them, and never for content or a decision. The app stays joined while it runs, because the item in the menu bar shows that something waits.

- *Rejected: the topic with the details.* They would then be in every open connection, also when nobody looks.
- *Rejected: the topic with projects only, and containers in a terminal.* A container is what has only five minutes.
- *Rejected: add this to `activity:{target}`.* That topic shows a token its own executions, and agents may join it.

### 5. The details in the app

Decision 15 of `route-workloads-through-exos` keeps its way and gets one exception. Macus opens a preview for one answer on the control socket. It cannot see whether a terminal or the app started the command, because both run as the owner. **So the limits below are a rule for the app and no barrier:**

- only a request that waits now, and only this one;
- only after the owner opened it, and as long as it is open;
- in memory only: not in a file, a log, an error, a crash report or the clipboard, unless the owner copies it.

Macus still gives sealed content to no agent, no token, `/mcp`, `/live` or the gateway port.

### 6. Touch ID

**The app asks for it, and Macus does not know about it.** It protects against somebody at an unlocked Mac and against a press by mistake. It does not protect against a program that runs as the owner, which can run `macus` itself. The guides must not say more than that.

**It does not stop an agent on this Mac either.** A coding agent in a terminal has a shell as the owner. It can run `macus mcp project approve` itself, also for its own request. Macus and exOS then see the owner and not the agent. So the rule that an agent never approves its own request is enforced only for an agent that has nothing but its token, for example on `/mcp` or in a container.

The app asks before `approve`, `open`, `add` and `address`. `deny`, `remove` and `close` take away and ask nothing.

- *Rejected for now: Macus asks for it itself.* Then a yes over SSH or in a script would no longer work, and a program that runs as the owner has other ways, such as the private keys and tokens in the owner's files. It would be a change of its own.

### 7. Amounts of a refused request

exOS ends a create without room as `not_submitted` with `capacity_exceeded`, and its plan has no amounts. The preview does not help, because this request never waited.

**The place is task 1.4 of [`add-approved-normals`](https://github.com/upmaru/exos/blob/52766f4/openspec/changes/add-approved-normals/tasks.md) in upmaru/exos.** It compares with the capacity and refuses, so it has both numbers at that moment. Its requirement "Three results for a governed create" needs one sentence, and 1.7 describes it. What Macus needs, for example:

```json
"capacity": [{"resource": "memory_bytes", "wanted": 4294967296, "left": 2147483648}]
```

- One item for each of memory and disk that did not fit. `left` is what the sum of the limits still allows, not the free memory of the machine.
- In the metadata of the entry that ends the execution, for an operator reader. **Not for the agent:** `left` says how full the Mac is and what others use. An agent that may read its own entries must not get it either. The answers, the snapshot and the feed keep only the reason.

Macus reads it with `journal.read`, shows it in the history of the project, and works out nothing itself. Without it, the history says only that there was no room.

## Texts

New words are in bold here only.

**`AGENTS.md`**, in the paragraph about the optional client. The owner or somebody whom the owner asks applies it (task 1.1):

> …sent through native `/1.0`, **and the answers to agents' requests and the changes to their projects that the owner confirmed, sent through its bundled `macus`,** it changes nothing by itself. It may run only the `macus` inside its own bundle, and each run needs an explicit owner action: checking for an installation, […] adding, listing, removing or issuing an agent's token (`add-first-run-onboarding`, decision 10)**, and showing or answering one waiting request of an agent, and listing, opening, changing or closing agents' projects (`allow-app-agent-requests`, decision 2)**.

**`openspec/config.yaml`:** "…each run after an explicit owner action listed in add-first-run-onboarding decision 10 **or allow-app-agent-requests decision 2**".

**Other changes,** corrected in this pull request:

| Where | What changes |
| --- | --- |
| `route-workloads-through-exos` design, decision 15 | The preview may reach the app through its bundled `macus`. The last row of the table no longer names the app |
| The same, decision 16 and the open question about approvals | Reads for the topic. The question has its answer: both |
| The same, `exos-relay` | "Opening sealed content for the owner", "The owner's view of executions" and "Scopes signed for agents" say the same |
| The same, task 2.11 | The commands and the `--json` form are those of decisions 2 and 3 here |
| `add-agent-repo-projects` design, decision 9, and task 3.1 | The same, one project with `list PROJECT`, and one request with `requests ID` |
| `add-first-run-onboarding` design, decision 10 | A pointer to decision 2 here |
| `add-app-distribution` task 1.2 | Its modified "Read-only boundary" must keep this exception too |

## Risks

- **An agent with a shell as the owner can approve its own request,** with the same command as the owner in a terminal. This is so without the app too, and Touch ID in the app does not change it. Against such an agent, approvals are a question that a well-behaved agent waits for, and no barrier. The journal shows its answer as the owner's. The guides say so (task 3.4).
- **Whoever controls the app can answer as the owner.** That is true of every program that runs as the owner, today too. What this change adds is a reason to press yes quickly. The app shows the details first, starts on **Deny**, and checks the answer against what it showed.
- **The topic tells which agents work on what.** A program that can read the owner-local credential can already read the access log and run `macus`.
- **Other plans change the same requirement.** A modified requirement replaces the whole text. The one here holds start, stop, restart and the creation of an instance with all their limits.
- **An older app or an older Macus.** The app sees a missing topic as `unmatched topic` and shows no requests. A command that an older `macus` lacks changes nothing.
