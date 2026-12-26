# Design

## Context

The desktop plan describes the form, the request, the progress and what a lost answer means. This change decides only what the rule in Macus allows. The facts below were read from the source at `952cd0a`. Nothing was run against a real Macus.

The rule is a promise of the app. The gateway treats every certificate with the `incus` scope as the owner with full access, so the app's certificate can already create instances.

## Goals / Non-Goals

Allow the creation that the desktop plan needs, by the smallest change to the rule. Do not add a scope, a gateway route, a `/live` event or a setting.

Not part of this: deleting an instance, cancelling a download, other projects or profiles, and an approved image source for agents. Each needs its own change.

## Decisions

### 1. Native `/1.0`, as for start, stop and restart

The app sends the native Incus request. Incus then downloads the image, creates the instance and starts it in one operation. The app downloads nothing and does not talk to the image server.

### 2. What the owner confirms

One page shows the name, type, size, image and image source, and one click confirms all of it. A second question would repeat the page. The rule names these five facts, because they say what will exist afterwards and whose software will run in it. The desktop plan asks for more, such as what the default profile adds.

### 3. Where the image may come from

| Option | Result |
| --- | --- |
| **A source built into the app, approved on the page for one instance** | **Chosen by the owner.** Nothing is left behind that has to be taken back. |
| A source stored in Macus | It needs a setting, a way to remove it, and a decision about agents at the same time. |
| Any address the owner types | A pasted or suggested address could then supply the software. |

The rule asks for a built-in source without naming the server. The desktop plan names it: `images.linuxcontainers.org`. A test here uses the same address only as an example.

### 4. Agents

Nothing changes for them. On `/mcp`, `Macus.MCP.IncusHost` lets a creation name only an image server that the host's configuration approves, and it approves none by default. An agent with changes allowed can create an instance from an image that Macus already holds. So it can continue after the owner made the first instance, while Incus keeps that image.

A creation by the app does not alter this, because the gateway stores nothing from the request. Letting agents download needs its own plan, with a switch that is off at first.

### 5. Only the project `default`

This keeps the app out of `macus-docker` and `macus-containers`, whose instances Macus manages for Docker.

### 6. A lost answer

A creation can take many minutes, and its answer can be lost. The rule is the same as for the other three: a request that the gateway may have accepted is not sent again without a new confirmation. How the app finds out what happened is in the desktop plan. It uses reads only.

### 7. Access log

A creation is a row `POST /1.0/instances` with the project, the status and the certificate fingerprint. The log holds no request body, so it does not show the name or the image of the new instance. That is true for every client.

### 8. exOS

In stage 3 of `route-workloads-through-exos`, `/1.0` goes through exOS, which could refuse a creation or an image source. That reaches the app as a refusal. The hardware checks of that stage get one creation from the app, and one with exOS stopped, where 503 must not lead to a second request.

## Texts

New words are in bold here only. Each text has to be true before and after the desktop builds this, so none says that the app has the form already.

**`AGENTS.md`**, in the paragraph about the optional client:

> …and apart from its own enrollment, the owner's input to an instance terminal**,** a start, stop or restart of one instance that the owner confirmed, **and the creation of one instance from an image that the owner chose and confirmed together with its source,** sent through native `/1.0`, it changes nothing by itself.

**Other changes**

| Where | What changes |
| --- | --- |
| `add-native-app` design, Non-Goals, and proposal, "Read-only in this change" | A note that this change allows the confirmed creation of one instance |
| `add-first-run-onboarding` design, Open Questions | The first question gets its answer and moves to decision 8 |
| `add-app-distribution` task 1.2 | Its modified "Read-only boundary" must keep this creation too |
| `allow-app-instance-actions` | "Exactly these three actions" is true for that change. It now names this one as the later addition. |
| `add-model-providers` design | It says that the app changes nothing apart from enrollment and terminal input, which start, stop and restart already made untrue. It now refers to the boundary. |
| `route-workloads-through-exos` tasks 4.1 and 4.5 | The app's use of `/1.0` includes the creation, and the checks of decision 8 are added |

**`docs/server.md`** says what a creation looks like in the access log, and that the approved image servers apply to `/mcp` and not to native clients.

## Risks

- **Other plans change the same requirement.** A modified requirement replaces the whole text, so the one that is archived last must hold every exception. The text here contains start, stop and restart with all their limits.
- **The app has more access than it uses.** That is so today. Limiting it needs project or action limits in gateway trust, which is separate work.
- **The image server is outside our control.** Whoever runs it decides what is in the images. The owner accepted this in the desktop plan, and the page names the server each time.
