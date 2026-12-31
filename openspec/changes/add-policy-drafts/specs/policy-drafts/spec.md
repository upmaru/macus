# policy drafts

## Purpose

Exposes ExOS policy drafts to agents through `/mcp` and keeps the decision with the owner on the Mac.

## ADDED Requirements

### Requirement: Proposing through MCP

Macus SHALL expose ExOS's `policy.get` and `policy.drafts.propose|get|withdraw` through `/mcp` `search` and `execute` to tokens with `policy.read` and `policy.propose`, and the `delegation` profile SHALL include both scopes.

#### Scenario: Claude proposes

- **WHEN** Claude Code with a `delegation` token executes `policy.drafts.propose`
- **THEN** ExOS stores the draft and the active policy is unchanged.

### Requirement: Local decisions only

Macus SHALL apply or reject a draft only through `macus policy drafts apply|reject` over the server's control socket, asserting the designated owner principal to ExOS and binding the draft ID, revision and digest. Both commands SHALL require `--revision N --digest D` and refuse stale selections without retry. No gateway route SHALL apply or reject a draft, and no token scope SHALL map to the owner principal.

#### Scenario: Agent cannot apply

- **WHEN** a token with every scope Macus can issue tries to apply a draft through `/mcp` or any gateway route
- **THEN** no route exists for it and the active policy is unchanged.

#### Scenario: Draft revised after review

- **WHEN** the owner applies with digest D1 after the agent revised the draft to D2
- **THEN** `macus policy drafts apply` refuses and nothing changes.

#### Scenario: Rejection races a revision

- **WHEN** the owner rejects revision 1 and the agent publishes revision 2 before the decision commits
- **THEN** Macus reports `draft_changed`, leaves revision 2 undecided and asks the owner to review it again.

### Requirement: Live draft view

The server SHALL serve a `policy` topic on `/live` to credentials with `runtime.read`, carrying the active owner-grant revision and open and recently decided drafts with their diff, widening marks, refusals and explanations, and SHALL push a new snapshot of a draft on every ExOS draft event. Macus SHALL NOT store drafts.

#### Scenario: Agent revises

- **WHEN** the agent proposes revision 2 while the Policy page is open
- **THEN** the page shows revision 2's diff without reloading.

### Requirement: Policy page decisions

The Policy page SHALL show each open draft as a diff over the active grants, with ExOS's widening marks shown before and apart from the agent's explanations, and SHALL offer Apply and Reject only for `proposed` drafts by running the bundled `macus policy drafts apply|reject` with the revision and digest on screen at the time of the click. Applying a draft with widening entries, in the app or a terminal, SHALL need the confirmation of `owner-confirmation` (`allow-app-agent-requests`), for which `macus` has macOS ask. The app SHALL NOT ask a second time. Rejecting a draft SHALL need no confirmation.

This follows the recommendation for choice 1 of `allow-app-agent-requests`, which is open. With the other answer the app asks before it runs `macus`, and `macus` does not ask.

#### Scenario: Widening draft

- **WHEN** the owner clicks Apply on a draft that adds a project
- **THEN** the app runs `macus policy drafts apply` with that draft's revision and digest, `macus` has macOS ask once, and the draft is applied only after the owner's yes.

#### Scenario: Not confirmed

- **WHEN** the owner cancels the question of macOS
- **THEN** the draft stays `proposed` and the active policy is unchanged.

#### Scenario: Refused draft

- **WHEN** a draft is `refused` by the baseline
- **THEN** the page shows the reasons and no Apply button.
