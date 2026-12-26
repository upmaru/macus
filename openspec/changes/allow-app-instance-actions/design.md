# Design

## Context

Reading the code at `a9b17ee` shows that the app can already do this. `PUT /1.0/instances/NAME/state` with the app's certificate passes the gateway like the same request from the `incus` command. Nothing here has been run.

## Goals / Non-Goals

Change the rule by the smallest amount that allows start, stop and restart. Do not add a limited scope, a gateway route or a `/live` event. How the app asks, sends and reports belongs to the desktop plan.

## Decisions

### 1. Native `/1.0`, not `/live`

| Option | Result |
| --- | --- |
| **The app sends the native Incus request** | **Recommended.** It works today, follows the path of every other Incus client and appears in the access log. |
| A command on `/live` | The channel would no longer be a feed that is safe to watch, and Macus would need its own rules for changes. |
| A new route or a limited scope | More to build and keep. It would not limit the app, whose certificate has full access for the instance list and the terminal. |

### 2. Name the three actions, not a class of actions

The rule lists start, stop and restart of one instance. "Lifecycle" would also cover create and delete. Each further action needs its own change, as `allow-app-instance-creation` is for creating one instance.

A forced stop is still a stop. The rule asks for its own confirmation, and the desktop plan offers it only after a clean stop ran out of time.

### 3. Temporary and Docker instances

Stopping an ephemeral instance deletes it, so it is outside the rule. Restart is too, because a restart that runs out of time can end the same way.

The engine instance in `macus-docker` runs every nested container, and Docker's own start and stop of a native container in `macus-containers` keeps its signal, time limit, restart rule, ports and names in step. A direct Incus request skips that. The app refuses both by project name. The gateway does not: the `incus` command can still act on them, as today.

### 4. Access log

Each request is a row with the app's certificate fingerprint, method, path, project and status. The log holds no request body, so start, stop and restart look the same: `PUT /1.0/instances/NAME/state`. That is true for the `incus` command as well. Telling them apart would need the body or a new field. It is not proposed here.

### 5. exOS

In stage 3, `/1.0` goes through `exos-incus-gateway` with the `incus.native` scope and the certificate fingerprint. Existing certificates are exported to exOS once (task 4.2 there). The app keeps the same address and paths, so this rule needs no second change. Decision 10 there says that the app sees exOS data only through `/live`. That stays true for what it watches; these three requests and the terminal use `/1.0`. Its hardware checks should add one start, stop and restart from the app, and one with exOS stopped, where 503 must not make the app send a request twice.

## Exact wording

To apply after approval, in the pull request that implements this change. New words are in bold here only. In the Non-Goals, "start, stop" also leaves the list.

**`AGENTS.md`**, in the paragraph about the optional client:

> …opens the private sockets or runs `macus`/`incus`, and apart from its own enrollment**,** the owner's input to an instance terminal **and a start, stop or restart of one instance that the owner confirmed, sent through native `/1.0`,** it changes nothing.

**`add-native-app` design, Non-Goals:**

> - Managing workloads (create, delete, configure, snapshot, file transfer). These stay with standard Incus clients. **`allow-app-instance-actions` allows start, stop and restart.**

**`add-native-app` design, decision 8:**

> …so it shows the Docker engine instance in **`macus-docker`** once `macus docker setup` has created it; it is listed like any other instance and is not hidden or given controls.

The present text names `macus-containers`, which holds native containers. The [engine](../../../server/lib/macus/docker/engine.ex) is in `macus-docker`.

**`add-native-app` task 5.2**, which makes the same mistake:

> …multiple projects including the Docker engine instance in **`macus-docker` and a native Docker container in `macus-containers`**, an empty list, and an unavailable topic.

**`add-native-app` proposal, "Read-only in this change":** add "**`allow-app-instance-actions` later allows a confirmed start, stop and restart.**"

## Risks

- **Other plans change the same requirement.** `add-app-distribution` task 1.2 also plans to modify "Read-only boundary". A modified requirement replaces the whole text, so whichever is archived later must keep both exceptions.
- **The rule grows step by step.** It names three actions, and a scenario checks that others are absent. `allow-app-instance-creation` adds one creation, and its scenario still forbids "create" in the view of an instance.
- **The app has more access than it uses.** That is so today. Limiting it needs project or action limits in gateway trust, which is separate work.
