# Design

## Context

```
Safari ─ https://myapp.macus.internal ─▶ resolver (add-container-dns) → 127.0.0.1
        ─▶ Macus :443 SNI split ─ preview/site name ─▶ exos.sock ─▶ ingress Caddy (exos-caddy)
                                                                    lease: myapp → myapp-web-1:3000
Macus.app Network page ◀── /live "network" ◀── exOS workloads:{target} + exos-caddy lease events
```

macus#86 stage 1 relays exOS workload topics to `/live`, and decision 7 already says preview names come from `exos-caddy` lease events. `add-container-dns` answers control names and previews with `127.0.0.1` and instances with their bridge addresses.

## Goals

- One page that shows the appliance's networks and what serves the web, updated live.
- Names for web services without a hand-written proxy config, from Compose or one command.
- A browser opens a site without a warning, only after the owner chose to trust Macus in browsers, and that trust covers nothing outside the workload domain.

## Non-Goals

- Public exposure of sites. Names resolve only on this Mac.
- Editing networks from the app.
- HTTP without TLS on `:80`, and redirects to it.

## Decisions

### 1. The `network` topic

The server serves a `network` topic on `/live` to credentials with `runtime.read`, built from exOS's `workloads:{target}` feed and `exos-caddy` lease events:
- the appliance (Incus version, uplink address);
- managed bridges (name, kind, IPv4 and IPv6 subnets, NAT, ACLs, project, the Compose project for Compose networks);
- each instance's NICs (bridge, address, state) and its project;
- the Mac side: the gateway address, published ports (`add-docker-published-ports`) and whether `:443` is listening;
- sites (decision 3).

It sends a snapshot on join and changes after, and resynchronises from a snapshot after a gap. Lease events never carry upstream credentials or certificate keys.

### 2. The page

- Columns: This Mac, the appliance with the web ingress, bridges, instances. Edges: Mac → appliance (NAT), Mac → ingress (HTTPS :443), appliance → bridges, bridges → instances (solid running, dashed stopped), ingress → bridges with sites (dotted, blue).
- A project filter hides instances, leases and sites outside the chosen project.
- Selecting a bridge opens its panel: subnets, project, users and a lease table. Selecting the ingress highlights routes to site instances and opens the sites panel.
- Instances with a site show a **Web ↗** chip. Clicking it opens the site in the default browser without leaving the map; clicking the node opens the instance.
- The sites panel lists address (a link), target instance and port, origin (owner, the Compose service, or the agent and expiry) and status. It never shows certificates' keys.
- Without browser trust, the panel says sites will warn in browsers and offers **Trust in Browsers…** (decision 6).

### 3. Sites

A site is an `exos-caddy` lease: `{name, target: instance + port, kind, principal, expires_at?}`. Its state (`pending`, `active`, `failed`, `expired`, `removed`) is governed in exOS (`adopt-eventful-state-machines`).

Names:
- one or more labels under the workload domain, each a valid DNS label, at most 4 labels deep;
- never the apex, a reserved label (`incus`, `docker`, and those #86 reserves) or a name under one;
- unique: a name held by an active lease is refused (`site_name_taken`), naming the holder;
- precedence from #86 applies: reserved labels, then sites and previews, then automatic instance names. A site shadowing an automatic name says so in its panel.

### 3a. Every lease change goes through exOS

Macus never talks to Caddy. Creating, changing or removing a site is an exOS execution: exOS checks policy, records the transition and the journal entry, and calls `exos-caddy`, which alone updates Caddy through its owner-private admin socket. The admin endpoint is never routed by `exos-router` or reachable from Macus.
- **Previews:** agent → Macus `/mcp` → exOS `sites.preview` → `exos-caddy`.
- **Owner sites:** `macus sites add` → control socket → Macus server → exOS under the owner assertion → `exos-caddy`.
- **Compose sites:** `exos-containers-gateway` → exOS lease request under the creating principal → `exos-caddy`.

Macus's part is passing TLS for site names through the `:443` split undecrypted and relaying lease events to `/live`.

### 4. Compose sites

- `macus.http.host` on a service names its site: `myapp` gives `myapp.<domain>`, `api.myapp` gives `api.myapp.<domain>`. A full name ending in the domain is accepted and checked the same way.
- `macus.http.port` picks the container port. Without it, the single exposed port is used; a service exposing several ports and no label gets no site, and the panel says why.
- `exos-containers-gateway` creates the lease when the container starts, as the principal that created the container and under its grants, and removes it when the container is removed. Replicas of a scaled service share one site, balanced by Caddy across running replicas.
- A refused name (taken, reserved, invalid, or not granted) does not stop the container. The refusal is shown on the instance and in the sites panel.
- The labels are stored on the Incus object like other engine metadata (`opsmaru-containers`), so they survive restarts.

### 5. Owner sites and previews

- **Owner sites:** `macus sites add NAME --instance I --port P [--project P]`, `macus sites remove NAME` and `macus sites list`, over the control socket, as the owner. They persist until removed. This replaces `add-local-ingress`'s hand-registered routes.
- **Previews:** exOS operation `sites.preview {name, instance, port, ttl}` through `/mcp` for agents with the `sites.preview` grant. `ttl` defaults to 8 hours and is capped by policy (24 hours by default). Policy may restrict names to a pattern (for example `pr-*.<instance>`). `sites.remove` removes the caller's own previews.
- When previews are enabled, newly issued or rotated `delegation` tokens include `sites.preview` under the later version of `add-first-run-onboarding` (its decision 11). Existing tokens keep their scopes. Both discovery and execution require the scope and current ExOS grant.

### 6. Browser trust

- macus#86 decision 6's root becomes name-constrained itself: permitted subtree the workload domain. Leaf and intermediate rules are unchanged.
- `macus ca trust` adds the root to the owner's login keychain with trust for SSL only (`security add-trusted-cert -r trustRoot -p ssl`), which shows macOS's own authorization prompt. `macus ca untrust` removes it. `macus ca status` reports whether it is trusted.
- The app's **Trust in Browsers…** explains what it allows (sites under the domain open without warnings, nothing else is affected) and runs the bundled `macus ca trust`. It is never done by setup or without the owner's click.
- Firefox uses its own store unless `security.enterprise_roots.enabled` is set; the panel says so when Firefox is the default browser.
- Changing the domain issues a new root, so the trust must be granted again; `macus ca status` reports a trusted root that no longer matches.

### 7. Reconciling `add-local-ingress`

That change's guest-side pieces (stock Caddy as an optional service, its CA on persistent storage, admin socket private) are what `exos-caddy` provides. Its route registration becomes owner sites, and its 8444 listener is dropped because #86 serves sites on `:443` and gives 8444 to health. Its qualification records stay valid for the Caddy service.

## Risks

- **A trusted local root.** Mitigation: name constraints on the root, trust for SSL only, explicit owner action, and the key in the Keychain (#86 task 1.3). The task 3.2 qualification checks that Safari and Chrome refuse a certificate outside the domain chained to the root.
- **Agents squatting names.** Mitigation: preview grants, name patterns, expiry, and owner sites taking precedence on creation order only, with `site_name_taken` naming the holder.
- **Label surprises.** A Compose file from elsewhere may carry `macus.http.host`. Mitigation: the site is created under the principal that ran Compose and its grants; the panel shows its origin.

## Migration

None. Hand-registered routes from an unreleased `add-local-ingress` build are not migrated.

## Open Questions

- Whether owner sites should also be creatable from the app (it would need another bundled-`macus` action).
