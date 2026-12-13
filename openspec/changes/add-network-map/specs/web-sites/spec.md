# web sites

## Purpose

Names under the workload domain that the ingress serves over HTTPS on the Mac.

## ADDED Requirements

### Requirement: Site names

A site SHALL be an exOS ingress lease routing one name under the workload domain to one instance port. Names SHALL be valid DNS labels at most 4 deep, SHALL NOT be the apex, a reserved label or below one, and SHALL be unique among active leases; a taken name SHALL be refused with `site_name_taken` naming its holder.

#### Scenario: Reserved name

- **WHEN** anyone asks for `docker.macus.internal` or `x.incus.macus.internal`
- **THEN** the lease is refused and no certificate is issued.

### Requirement: Leases only through exOS

Every site creation, change and removal SHALL be an exOS execution applied by `exos-caddy` through Caddy's private admin socket. Macus SHALL NOT reach the Caddy admin endpoint, and SHALL only pass site TLS through its `:443` listener and relay lease events.

#### Scenario: Agent preview

- **WHEN** Claude calls `sites.preview` through Macus `/mcp`
- **THEN** exOS checks the grant, journals the lease and has `exos-caddy` add the route, and Macus sends nothing to Caddy.

### Requirement: Compose sites

A Compose service labelled `macus.http.host` SHALL get a site for that name while its containers run, on the port in `macus.http.port` or its single exposed port, created under the principal that created the container and its grants, shared by its replicas and removed with the service. A refused name SHALL NOT stop the container and SHALL be shown with its reason.

#### Scenario: Labelled web service

- **WHEN** the owner runs `docker compose up` for a service labelled `macus.http.host: myapp` that exposes port 3000
- **THEN** `https://myapp.macus.internal` reaches it, and the Network page shows the site with origin "Compose label".

#### Scenario: Several ports, no port label

- **WHEN** a labelled service exposes ports 3000 and 9229 without `macus.http.port`
- **THEN** no site is created and the instance shows why.

### Requirement: Owner sites and previews

The owner SHALL manage persistent sites with `macus sites add|remove|list` over the control socket. When previews are enabled, Macus SHALL expose and forward preview creation only to agents with the `sites.preview` scope and corresponding ExOS grant. These agents SHALL create expiring previews through `/mcp`, with a default lifetime of 8 hours capped by policy, and SHALL remove only their own.

#### Scenario: Preview unavailable

- **WHEN** previews are disabled or either the token scope or current ExOS grant is absent
- **THEN** search omits `sites.preview` and execution refuses the request without creating a lease.

#### Scenario: Preview expires

- **WHEN** Claude's preview `pr-42.dev-box.macus.internal` reaches its expiry
- **THEN** the lease ends, the name stops resolving to the ingress, and the site leaves the map.

### Requirement: Browser trust

Browsers SHALL trust Macus sites only after the owner runs `macus ca trust`, or clicks Trust in Browsers in the app, which runs it, and confirms macOS's prompt. The Macus root SHALL be name-constrained to the workload domain and trusted for SSL only.

#### Scenario: Not trusted yet

- **WHEN** the owner opens the sites panel before trusting the root
- **THEN** the panel says browsers will warn and offers Trust in Browsers, and nothing was added to the keychain.

#### Scenario: Outside the domain

- **WHEN** a certificate for `example.com` chains to the trusted Macus root
- **THEN** Safari and Chrome refuse it.
