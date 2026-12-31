# Design

## Context

```
Owner: "let agents in agents-sandbox create containers, never privileged"
Claude Code ── macus mcp ── /mcp ──▶ exOS policy.get, policy.drafts.propose
                                     exOS: validate, diff, widening marks, store
Macus server ◀── activity channel ── policy.draft_proposed
Macus.app Policy page ◀── /live topic "policy" (draft, diff, marks, refusals)
Owner clicks Apply ─▶ bundled macus policy drafts apply ID --revision N --digest D ─ Touch ID (if widening)
macus ── control.sock ──▶ Macus server ── owner assertion ──▶ exOS POST /policy/drafts/{id}/apply
Claude Code: policy.drafts.get ──▶ applied
```

Macus already signs gateway assertions to ExOS for requests it relays (`adopt-exos-appliance`, macus#86). ExOS accepts owner grants and draft decisions only from a principal the baseline designates as owner. Gateway bearer tokens and app certificates authenticate agents and the app to Macus; they never carry that principal.

## Goals

- Asking an agent for policy and approving it in the app, with the diff in front of the owner.
- No credential an agent can hold, and no gateway route, can apply policy.

## Non-Goals

- An in-app chat (a later change, possibly with a bundled small model).
- Editing grants by hand in the app.
- [Projects for repositories and approved normals](../add-agent-repo-projects/design.md). An agent asks for a project with an operation of its own and never proposes a normal. A draft that would let a normal approve where the owner had to is marked as widening by exOS.

## Decisions

### 1. Proposing is an ordinary MCP capability

ExOS publishes `policy.get` and `policy.drafts.propose|get|withdraw` in core's catalogue. Macus indexes them like other ExOS operations, so they are found by `search` and run by `execute` for callers whose token has `policy.read` and `policy.propose`. Macus maps its scopes to the ExOS grants in the assertion and adds nothing.

### 2. Deciding is local only

- `macus policy drafts apply ID --revision N --digest D` and `macus policy drafts reject ID --revision N --digest D [--note TEXT]` reach the server over its control socket (`add-server-store`), which only the owner's user can open. The server asserts the designated owner principal to ExOS, binding draft ID, revision and digest.
- Both commands require the reviewed revision and digest. ExOS checks both atomically with the decision and refuses mismatches with `draft_changed`. Macus refreshes the view without retrying. ExOS separately refuses a stale base (`draft_stale`).
- The gateway has no apply or reject route, and no token profile or scope maps to the owner principal.
- `macus policy drafts list` and `show ID` print the drafts and diffs for terminal users. `macus policy show` prints the active grants.

### 3. The `policy` live topic

The server subscribes to ExOS draft events and serves a `policy` topic on `/live` to credentials with `runtime.read`: the active owner-grant revision, open drafts with proposer, revision, summary, diff, widening marks, refusals and explanations, and decided drafts from the last 7 days. It pushes a fresh snapshot of a draft on every event. Drafts stay in ExOS; Macus keeps no copy beyond the connection.

### 4. The Policy page

- A banner for each open draft: who proposed it, its summary and counts of added, removed, changed and widening entries.
- The diff view shows the current grants with added entries in green, removed in red, changed side by side, a widening mark from ExOS on each widening entry, and the agent's explanation beneath it, in quotes and labelled as the agent's words.
- A refused draft shows the baseline's reasons and no Apply button.
- A revised draft replaces the view and says "Updated by claude just now"; capture the displayed ID, revision and digest at the click for either decision, before any authentication prompt.
- **Apply** and **Reject…** run the bundled `macus`. If the draft has any widening entry, `macus` has macOS ask for Touch ID or the login password, and the server checks the answer for the draft's ID, revision and digest ([`allow-app-agent-requests`](../allow-app-agent-requests/design.md#9-the-owners-confirmation)). The app does not ask too. Without the owner's yes nothing is applied.
- **This follows the recommendation for [choice 1](../allow-app-agent-requests/design.md#what-the-owner-still-has-to-choose), which is open.** If the owner chooses that only the app asks, it does so with LocalAuthentication before it runs `macus`, and `macus` does not. In both cases the owner is asked once.

### 5. The skill

The delegation skill gains a short section: when the owner asks for a policy change, read `policy.get`, propose one complete draft, explain each entry briefly, never claim a change is narrower than it is, and tell the owner to review it on Macus's Policy page.

## Risks

- **A misleading draft.** Mitigation: ExOS computes widening marks; the app shows them above the agent's words, and a widening draft needs Touch ID or the password.
- **Clickjacking the app.** A notification or other window steering the owner to Apply. Mitigation: Apply is only on the Policy page with the diff visible, never in a notification.

## Migration

None.
