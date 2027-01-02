# Design

**Status: proposed.** Nothing of it is built or was run. It was compared with Macus `9d55791`, exOS `52766f4` and opsmaru-desktop `3d7619d`. Decisions 6 and 8 to 11 came later, for [#196](https://github.com/upmaru/macus/issues/196) and [#199](https://github.com/upmaru/macus/issues/199). They were compared with Macus `fa99eeb`, exOS `ef2c418`, opsmaru-desktop `6550912` and the headers of the macOS 27.2 SDK. No question of macOS was shown for them, so [what they assume about macOS](#what-has-to-be-tried-first) is marked.

## What the owner still has to choose

**These are open.** The text below follows the recommendations, and merging this plan does not answer them. Task 1.3 records the answers and corrects the text. Nothing of decisions 9 to 11 is built before that.

| # | Question | Options | Recommendation | What it costs |
| --- | --- | --- | --- | --- |
| 1 | Who asks for your finger or password before a yes? | **a)** Macus itself, each time, for the app and the terminal. **b)** Only the app, as planned until now | **a.** With b, an agent that can use a terminal on your Mac can say yes to its own request | One touch or password for each yes. A script cannot say yes any more |
| 2 | Who protects the key that proves it was you? | **a)** You type the administrator password once, and only an administrator can change the key after that. **b)** Nobody. Macus takes the first key that it sees | **a.** With b, a program under your account can bring its own key | The administrator password once for each Mac, and again if the key is lost |
| 3 | You are not at the Mac, for example over SSH. Can you say yes? | **a)** No. You can say no from there, and yes only on the screen of the Mac, also through Screen Sharing. **b)** Yes, with the administrator password in the terminal. That is more to build, and weaker | **a** first. b can follow if you miss it | A container waits only five minutes, so some requests will end without you |
| 4 | Connecting an agent that may change things needs your touch too. What about access that you make by hand: tokens, and certificates for other computers? | **a)** Those too. **b)** Not those | **a.** With b, a program under your account can make itself an access that asks nobody | Your scripts that make such access need you at the Mac |
| 5 | Macus has no Apple signature yet. Until it has one, another program on your Mac can show the same question with other words | **a)** Start now, and tie the key to the signature when there is one. **b)** Wait for the signature | **a.** The rule for you is simple: only say yes to a question that you asked for | Until then you have to notice a question that comes from nowhere |

## Context

The owner's choices are recorded in the plan of the desktop app. These three concern Macus:

| Choice, accepted on 30 December 2026 | What stands against it here |
| --- | --- |
| The app answers with the bundled `macus`, and a yes asks for Touch ID or the password of the Mac | The list of what the app may run has neither requests nor projects |
| A live topic carries requests, projects and how agents work, and no text of an agent | `/live` has no such topic |
| The app reads the details of a request only while the owner has it open | Decision 15 of `route-workloads-through-exos` says that Macus.app never gets sealed content |

How agents work while none has access was a fourth gap. It is [merged](https://github.com/upmaru/macus/pull/189) as `workload_route` in `macus mcp client list --json`.

## Goals / Non-Goals

The owner can answer in the app, and the app gets no more than that needs. No new way into Macus, no scope that approves, and no copy of a preview. A yes counts only if a person at the Mac confirmed exactly this one, in the app or in a terminal, and only for the project that they saw.

## Decisions

### 1. The way of an answer

```text
/live, topic agent-requests ──► app: "claude waits, for shop, until 14:05"
                                 │ the owner opens it
                                 ├─ macus mcp project requests ID --json ──► control socket ──► details
                                 │ the owner answers
                                 └─ macus mcp project approve ID --json … ──► control socket ──► result
                                      └─ for a yes, this macus asks for Touch ID (decision 9)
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

Each with `--json`. Everything else of `macus mcp project` stays in the terminal: `automatic`, and `normal` without a request. So do `macus confirmation setup` and `status`: the app runs neither. If an answer is `not_confirmed` with `not_set_up`, it shows `macus confirmation setup` to copy into a terminal.

**One set of commands answers both kinds.** `add-agent-repo-projects` plans `requests`, `approve` and `deny` for projects. Task 2.11 of `route-workloads-through-exos` plans the same for containers and names no command. A container is always asked for in a project, so `macus mcp project requests` lists both. The ID says which kind it is, and the app needs no second form.

### 3. The form with `--json`

- **It never asks in the terminal.** The values that a person would confirm are arguments. If one is missing, the command changes nothing and says which. The question of macOS for a yes is a window of the system and still comes (decision 9).
- **An answer names what was shown:**

  | Kind | `approve` needs |
  | --- | --- |
  | Container | `--plan` with the `plan_sha256` of the details |
  | Container, with a new normal | That, and `--normal -`. The whole normal comes on stdin, with the revision that it replaces |
  | Project | `--revision` with the revision of the request. It changes when the kind changes, when another agent joins or leaves, and with each new revision of the project that it is about, because the owner then agrees to something else |

- **A change of a project names the project that was shown:** `add`, `remove`, `address` and `close` need `--number` and `--revision` of the project ([decision 8](#8-which-project-is-meant)). `open` has no project yet and needs neither.

- **`deny` needs only the ID,** also if the details cannot be opened. It gives nobody anything. exOS wants a `plan_sha256` with every decision, so Macus takes the one of the waiting item. That is the plan that the owner saw, because a waiting request has one plan for its whole life. Another plan is another request with another ID.
- **What can change while a container request waits is the normal,** and not the plan. Then exOS refuses the new normal, and the result is `changed`. A `--plan` that does not fit the ID gives `changed` too, and nothing is decided.
- **The result** is one of `recorded`, `changed` with the present request or project, `not_confirmed` with the reason, `normal_not_possible`, `ended` with how it ended, and `unknown`. `recorded` does not say that a container was made. The end comes from exOS.
- **`unknown` is not sent again.** Macus sends one decision to exOS for each command. exOS answers the same decision on the same plan a second time without deciding again, but the owner may have changed their mind.
- **The details go to stdout only,** which is a pipe to the app. No detail and no normal stands in an argument, because other programs can read those. The text of an agent is a JSON string, and the app shows control and direction characters visibly.

### 4. The topic `agent-requests`

One topic, read-only, versioned like the others. A join answers with the whole state, and changes follow.

| Part | Fields |
| --- | --- |
| `installation` | The ID of the store ([decision 8](#8-which-project-is-meant)) |
| `workload_route` | `direct` or `exos` |
| `projects` | `number`, `revision`, `name`, `state`, whether Macus made it, the steps of an opening with their times, and `agents`: each with its name and whether exOS confirmed its access |
| `requests` | `id`, `kind`, `agent`, `project`, `project_number` or `null` if there is no project yet, `asked_at`, `ends_at` |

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

**The first plan, accepted on 30 December 2026:** the app asks for Touch ID or the password before `approve`, `open`, `add` and `address`, and Macus does not know about it. That stops somebody at an unlocked Mac and a press by mistake. It does not stop a program that runs as the owner, because such a program can run `macus` itself. That includes a coding agent in a terminal, also for its own request. Macus and exOS then see the owner and not the agent.

**[#196](https://github.com/upmaru/macus/issues/196) asks for more:** the account of the owner alone must not be enough. So `macus` asks instead of the app, and the server checks the answer (decision 9, choice 1). The owner sees one question and not two. The app has no question of its own any more. `deny`, `remove` and `close` take away and still ask nothing.

exOS says the same to a gateway: "[Sign `approvals.decide` only for a person whom you authenticated for this decision](https://github.com/upmaru/exos/blob/ef2c418/docs/execution-intake.md#decide-a-governed-write)".

### 7. Amounts of a refused request

exOS ends a create without room as `not_submitted` with `capacity_exceeded`, and its plan has no amounts. The preview does not help, because this request never waited.

**The place is task 1.4 of [`add-approved-normals`](https://github.com/upmaru/exos/blob/52766f4/openspec/changes/add-approved-normals/tasks.md) in upmaru/exos.** It compares with the capacity and refuses, so it has both numbers at that moment. Its requirement "Three results for a governed create" needs one sentence, and 1.7 describes it. What Macus needs, for example:

```json
"capacity": [{"resource": "memory_bytes", "wanted": 4294967296, "left": 2147483648}]
```

- One item for each of memory and disk that did not fit. `left` is what the sum of the limits still allows, not the free memory of the machine.
- In the metadata of the entry that ends the execution, for an operator reader. **Not for the agent:** `left` says how full the Mac is and what others use. An agent that may read its own entries must not get it either. The answers, the snapshot and the feed keep only the reason.

Macus reads it with `journal.read`, shows it in the history of the project, and works out nothing itself. Without it, the history says only that there was no room.

### 8. Which project is meant

A name is not enough. A project that the owner named by hand can be closed, and the same name given again. That is another record, and maybe another project in Incus ([#199](https://github.com/upmaru/macus/issues/199)).

**Three values say which project in which condition:**

| Value | What it is | What it promises |
| --- | --- | --- |
| `installation` | A random ID that the store gets once and keeps | Two state directories never have the same. A new store has a new one, also if it takes over an old data disk. That is why the host ID of exOS does not serve here |
| `number` | The number of the project's record, `agent_projects.id`. It exists today | The same record. SQLite never gives it twice in a store, because the table counts on with `AUTOINCREMENT` and refuses to delete a row |
| `revision` | **New.** Counts the changes that the owner agrees to | The same condition of this project |

**The number alone is not enough.** A project that Macus made keeps its record when it is closed and opened again for the same address ([`add-agent-repo-projects`](../add-agent-repo-projects/design.md#8-records), decision 8). The revision tells these two apart.

| The revision goes up | It stays |
| --- | --- |
| Opened, also again. Closed. Another address. An agent is let in or taken out | A new reading. A step of an opening, and its end. What exOS has confirmed. The use, a normal, a container. A new token for the same access. Any change of another project |

It goes up in the transaction of the change. It is not the `lock_version` of the record, because that also counts the end of an opening, and does not count an agent that is let in or taken out.

**The rules:**

- The topic, the details of a project and each statement of decision 9 about a project all carry the three values. A name is only there to be read.
- **Details that arrive late:** the app shows them only if `installation` and `number` are those that the topic has now for the open page. If only the revision is older, it says that they are old and offers **Read again**. After another installation or a lost connection it drops what it had.
- **A change:** the server compares number and revision in the transaction that changes the project. If one differs, nothing changes, and the result is `changed` with the present project. The owner has to look and press again. That also holds for `remove` and `close`, which need no confirmation. So a late **Close** never closes a replacement.
- In a terminal without `--json` the owner gives the name. `macus` reads the project, shows it, and sends the number and revision that it showed.
- **The request has a revision of its own.** The two are never compared with each other.

**A container that was asked for before its project was closed.** exOS knows only the name, and checks the grants again at the decision. If the project was closed and opened again within the five minutes, it would accept an approval of the old request. So Macus has to tell the requests from before the closing from those after it.

**The revision of the owner grants does that.** exOS writes into the journal entry of each request [which revision was in force](https://github.com/upmaru/exos/blob/ef2c418/docs/deployment-policy.md#at-admission), as `policy.owner_grants_revision`, in the same transaction in which it checks the grants. Macus sends these documents itself, and their revisions only go up.

- When exOS has confirmed the end of an agent's access to a project, Macus keeps the revision of the document that it confirmed, with the ended access. The same agent gets access to a project of this name again only after that.
- Before an approval Macus reads the entry of the request, which it does anyway for the agent and the project. If this agent had an access to a project of this name that ended, and the request has a **lower** revision than that end, Macus sends no approval and answers `changed`. The owner can still deny it.
- An equal or higher revision is from after the closing. Between the closing and the next opening exOS admits nothing from this agent there, so such a request belongs to the new access. That also holds if it arrives in the moment before Macus has noted that the access is active.
- An entry without the revision gets no approval.

*Rejected: the `sequence` of a checkpoint after the opening.* A request between the opening and the checkpoint would be refused, and would stay refused.

**What stays open.** After a restored backup of `macus.db`, a number can be given a second time in the same installation. The server restarts for it, so every open question ends and the app reads again. Macus also does not notice if somebody deletes a project in Incus by hand and makes another one of that name.

- *Rejected: a random ID for each project.* It would only help after a restored backup, and the number is already the mark in Incus.
- *Rejected: the name with the time of opening.* Clocks change, and a request would have to carry it too.

### 9. The owner's confirmation

*Choices 1 to 5.*

**What can show that a person was there.** On a Mac this is a private key in the Secure Enclave that macOS uses only after Touch ID or the password (`kSecAccessControlUserPresence`). A signature with it is something that the server can check. The simple question of LocalAuthentication is not: it answers yes or no to the program that asked, and nobody else can check that.

```text
macus (from the app or a terminal)              server                     exOS
 │ start: approve this request, plan 9c1f… ────►│ looks it up itself
 │◄──────── statement, valid for two minutes ───│ keeps it in memory
 │ is it what was shown? then macOS asks        │
 │ statement signed by the Secure Enclave ─────►│ checks, uses it up
 │                                              │── approve, once ────────►│
 │◄──────────────── recorded ───────────────────│◄─────────────────────────│
```

**What is signed.** The server writes the statement from its own store and from exOS, and never from what the command says. The command only names what the owner saw. The signature covers the word `macus-confirmation/1`, a zero byte and the exact bytes of the statement:

| In every statement | Content |
| --- | --- |
| `id` | 128 random bits, for one use |
| `installation` | As in decision 8, so a signature for one state directory is worth nothing in another |
| `action` | One of the table below |
| `expires_at` | Two minutes from now, and never later than the end of the request, if there is one |

**Not every action has an agent or a project.** Each one has exactly these further fields:

| `action` | Further fields | The question of macOS, for example |
| --- | --- | --- |
| `approve_container` | `agent`, `project`, `request`, and `normal` if one is proposed | Allow a container for "claude" in "shop". With a normal: …and make it the new normal |
| `approve_project` | `agent`, `project`, `request` | Open "shop" for "claude". Or: Let "codex" into "shop" |
| `open_project` | `agent`, `project`, `address` | Open "shop" for "claude" |
| `add_agent` | `agent`, `project` | Let "codex" into "shop" |
| `change_address` | `project`, `address`. No agent | Give "shop" another repository |
| `raise_normal` | `agent`, `project`, `normal` | Raise the normal of "claude" in "shop" |
| `automatic_on` | `project`. No agent, because it holds for all in it | Stop asking inside the normals of "shop" |
| `connect_agent` | `agent`, `access`. No project | Allow changes for "claude" |
| `issue_token` | `access`. No agent, no project | Make a token called "ci" that can change instances |
| `enroll_certificate` | `access`. No agent, no project | Let a new client called "laptop" use all of Incus. Or: …use Docker |
| `apply_draft` | `agent` that wrote the draft, `draft`. No project | Apply a policy draft of "claude" that gives more |

| Field | Content |
| --- | --- |
| `agent` | Its name |
| `project` | Number, revision and name. For a project that does not exist yet only the name that it gets |
| `request` | Its ID. For a container also target, step and `plan_sha256`. For a project the revision of the request |
| `normal` | The revision that it replaces and the SHA-256 of the whole new normal |
| `address` | The one that the project gets |
| `access` | What is given, in full. For an agent: the route, the operations and the end of the token. For a token: its name, all scopes and its end. For a certificate: the name, the scope (`incus` or `docker`), the fingerprint of the certificate or that any may use it, and the end of the enrollment token |
| `draft` | ID, revision and digest ([`add-policy-drafts`](../add-policy-drafts/design.md#2-deciding-is-local-only)) |

A statement with a field too many or too few is refused on both sides. `macus` compares it with what it showed, or with its arguments. If they differ, it asks nothing.

**What the question may say.** Its words are fixed, and what is given is in Macus's own words, worked out from `access`. Every name stands in quotation marks. A name has only letters, digits and `.`, `_`, `@`, `-`, and one with more than 63 characters is cut with `…`. Nothing else in it comes from an agent or from whoever ran the command: no address, no description, no name of a container. The name of a new token or client is one that the command chose, so the question says "called", and never that it is the app or somebody known. `macus` and the app show the rest before.

**What needs it:**

| Needs a confirmation | Needs none |
| --- | --- |
| Approve a container, once or with a new normal | Look, deny |
| Approve a project or a join. `open`, `add`, `address` | `remove`, `close`, cancel an opening |
| A larger normal, and turning automatic approval on, when that exists | A smaller normal, taking it away, turning automatic approval off |
| Connect an agent with changes allowed, or give it such a token again. On both routes, once the key is set up | Connect an agent that may only look, remove an agent, revoke anything |
| Choice 4: a token issued by hand, and each enrollment token for a certificate, once the key is set up. That includes the enrollment of the app and of `incus` or Docker on this Mac, because the server cannot tell who asks | The token that `macus start` makes for the CLI. It reaches the runtime and no workload |
| Apply a policy draft that exOS marks as widening, when drafts exist | Reject a draft, or apply one that only takes away |

A normal is smaller only if no number is larger and no list has something new. Everything else counts as larger. The switch of the route and its rollback ask nothing here, because they give no agent anything that the owner has not given it before. Naming a project of the owner's own with `macus mcp client projects` asks nothing either, because no agent gets it before `add`.

**The key.** `macus confirmation setup` makes it, once for each Mac and user:

1. It makes the key in the Secure Enclave. What it saves in the owner's files works only in this Secure Enclave, and only after Touch ID or the password.
2. It shows one command with `sudo` that copies the **public** key to `/Library/Application Support/Macus/owner-keys/UID.json`, which belongs to root. The command runs only a program of macOS, never one that the owner's account can replace.
3. It reads the file again, compares it with its own key and asks for one signature as a test. If something differs, it says so and what to do.

The server reads this file for each confirmation. It accepts it only if the file and each folder above it belong to root and nobody else can write there, if it is no link, and if it holds exactly one key. If it is missing or not safe, nothing that needs a confirmation works, and `macus doctor` says why. There is no way around it, also not with `--json`. A new key needs the same step again. macOS offers no proof to others that a key is in a Secure Enclave. The server trusts it because an administrator put it there.

This is the only step with `sudo`. Installing and starting Macus stay without it, and the switch of agents to exOS asks for it. The server needs no window, no app and no framework of macOS for this. It checks a signature.

**Without the app** the owner uses `macus mcp project requests` and `approve ID` in a terminal, with the same question.

| Where | A yes |
| --- | --- |
| The app, or a terminal on the Mac | Touch ID or the password. A Mac without Touch ID asks for the password |
| Screen Sharing | The password, on the shared screen |
| SSH, a script, a launchd job, a locked screen | `not_confirmed` with `unavailable`. A no works everywhere. If macOS shows the question on the screen of the Mac instead, that is right too, because only a person there can answer |
| Another computer with a certificate, `/mcp`, any token | No route, as before |
| Nobody there | Nothing is approved. A normal that approves by itself stays off |

- *Rejected: a yes over SSH with a key that only root can read* (choice 3 b). It works with `sudo` alone. But `sudo` can remember the password for some minutes, and some people have it without one.
- *Rejected: a password of Macus.* Every program that sees the terminal could see it too, and it says nothing about what it is for.
- *Rejected: one yes for the next ten minutes.* An agent only has to wait for it.
- *Later: exOS checks the statement itself.* Then not even the server could approve without the owner. The form of the statement allows it. It needs a change in upmaru/exos.

### 10. When a confirmation ends

A confirmation is a governed record of its own and changes only through Eventful:

| From | To |
| --- | --- |
| `waiting` | `confirmed`, or `ended` with `cancelled`, `expired`, `changed`, `wrong_signature` or `restarted` |
| `confirmed` | `recorded`, `refused`, or `unknown` |
| `unknown` | `recorded` or `refused`, once exOS has shown what became of it |

**`confirmed` is written before anything is sent.** Only one caller can make this step, so a signature works once. For a project, the change and `recorded` are in the same transaction. For a container, the decision goes to exOS once, and exOS's journal says what was decided. Macus only notes what exOS answered.

| What happens | What follows |
| --- | --- |
| The owner cancels | `not_confirmed`, `cancelled`. The request goes on waiting |
| Nobody answers for two minutes | `not_confirmed`, `expired`. `macus` closes the question |
| There is no usable key | `not_confirmed`, `not_set_up`. No question comes |
| `macus`, the app or the connection ends before the signature arrived | Nothing is decided. The confirmation ends by its time |
| The connection ends after that | `unknown`. `macus` asks once by the ID of the confirmation, and sends nothing again |
| The same signature arrives again | The result of the first time, but never a token again. Nothing is decided again |
| The request changed, ended or was answered elsewhere | `changed` or `ended`. A new look and a new question |
| exOS refuses, for example because the normal changed | What exOS says, as in decision 3 |
| No answer from exOS | `unknown`. The next time the owner asks, the server reads what became of it from exOS. It does not send the decision again |
| An agent gets changes allowed | The use comes first, then the owner grants and the token as today. `recorded` only once the token is issued. If the answer of exOS is lost, the existing rules for it hold, and the confirmation is `unknown` |
| The server restarts | `waiting` becomes `ended`, `confirmed` becomes `unknown` |

**A waiting confirmation also ends** when the revision of its project goes up, when the owner denies the request, when its agent is removed or loses its last token, when its draft gets another revision or is decided, and when the key is replaced. What a statement does not have cannot end it: an enrollment does not end because of a project. So closing and opening a project again always ends it, and so does a new address. It does not end by what leaves the revision as it is.

At most three confirmations wait at once, and 20 can start in ten minutes. A wrong signature ends its confirmation.

**What is recorded:** the action, the ID of the public key, how it ended and why, and as far as the action has them the ID of the request, execution or draft, the number and revision of the project, the agent, and the ID of the token that was issued. It does not say whether the app or a terminal was used, because the server cannot see that. **What is not:** the statement, the signature, the address, a digest, and anything of the container. `macus` and the server log neither. The history of a container has the entry of exOS, with `macus:owner` and the decision, and the same execution ID.

### 11. What it does not stop

**This is a barrier for everybody who uses Macus: its commands, its sockets and its gateway.** An agent with a terminal under the owner's account cannot say yes there. It is no wall between two programs of the same account:

- **Macus's own files belong to this account.** They include keys and tokens. A program that reads or changes them does not have to ask Macus at all.
- **The `incus` command that the owner set up on this Mac** works without any approval, for every program of the account. That is what it is for.
- **A program can bring up a question at any time,** by running `macus` or, until choice 5 is settled, with words of its own. Only the person can answer it. So the guides say: say yes only to a question that you just asked for.
- **`sudo` without a password** gives such a program the place of the public key too.
- **Access from before the key was set up** stays as it is. The owner sees it in `macus mcp client list` and in the lists of tokens and certificates.

Whoever wants a wall runs the agent where it has only its token: under another account of the Mac, on another computer or in a container. The guides say so and promise no more. No text says that an agent can never approve its own request without this limit.

### What has to be tried first

Only the first three rows are from the headers of the SDK. **All others are assumptions,** and task 2.3 tries them with a person at the Mac before anything else of decision 9 is built.

| | What |
| --- | --- |
| In the SDK | Keys in the Secure Enclave with an access control exist from macOS 10.15, and take an `LAContext` |
| In the SDK | `kSecAccessControlUserPresence` does not need Touch ID to be there or set up |
| In the SDK | `LAContext.invalidate` ends a question that is open |
| Assumption | A command-line program without an Apple signature can make such a key, load it again, and still use it after an update of Macus |
| Assumption | Each signature asks again, with one question and not two, and no earlier answer counts for it, also not one from another program |
| Assumption | A Mac without Touch ID, or with its lid closed, asks for the password. It is not known whether an Apple Watch counts too |
| Assumption | Over SSH, from a launchd job, with a locked screen and with another user in front, macOS refuses or shows the question on the Mac's screen. It never signs without an answer |
| Assumption | The password works through Screen Sharing |
| Assumption | The question shows the text of `macus` in full, and it comes to the front when the app started it |
| Assumption | With an Apple signature and an access group, only Macus can use the key (choice 5) |

If the first assumption is wrong, the app and the CLI need a signed helper for this, and choice 5 becomes b. If another one is wrong, this decision is corrected before the build goes on.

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
| `route-workloads-through-exos`, `exos-relay` and tasks 2.11 and 2.21 | An approval, and connecting an agent with changes allowed, need the confirmation of decision 9. The switch needs its key |
| `add-agent-repo-projects` design, decisions 8 and 9, its `exos-relay`, and tasks 1.1, 1.5 and 3.1 | The number and revision of a project, and the confirmation |
| `add-policy-drafts`, all parts | Macus asks before a draft that gives more, and not the app |
| `add-app-distribution` task 1.2 | Its modified "Read-only boundary" must keep this exception too |

## Risks

- **The confirmation has limits** ([decision 11](#11-what-it-does-not-stop)). The guides name them (task 3.4).
- **An owner who says yes to every question.** Macus shows the question of macOS only after the details, one at a time, and never by itself.
- **The assumptions about macOS can be wrong.** That is why the trial (task 2.3) comes before the rest of the confirmation.
- **Whoever controls the app can show the owner something else** than what it asks for. The question of macOS says in fixed words what is given, and comes from `macus`. What this change adds is a reason to press yes quickly. The app shows the details first, starts on **Deny**, and checks the answer against what it showed.
- **The topic tells which agents work on what.** A program that can read the owner-local credential can already read the access log and run `macus`.
- **Other plans change the same requirement.** A modified requirement replaces the whole text. The one here holds start, stop, restart and the creation of an instance with all their limits.
- **An older app or an older Macus.** The app sees a missing topic as `unmatched topic` and shows no requests. A command that an older `macus` lacks changes nothing.
