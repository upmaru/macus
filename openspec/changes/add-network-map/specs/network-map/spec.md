# network map

## Purpose

The Network page of `Macus.app` and the live data behind it.

## ADDED Requirements

### Requirement: Network topic

The server SHALL serve a `network` topic on `/live` to credentials with `runtime.read`, with the appliance, managed bridges, instance NICs and projects, the Mac's gateway, published ports and `:443` listener, and sites, built from exOS workload and ingress lease events. It SHALL send a snapshot on join, changes after, and a new snapshot after a gap, and SHALL NOT carry certificate keys or upstream credentials.

#### Scenario: Container started

- **WHEN** a Compose service starts on `ocn-5d2e9a` while the Network page is open
- **THEN** the page shows the new instance on that bridge without reloading.

### Requirement: Network page

The app SHALL show This Mac, the appliance, the web ingress, managed bridges and instances with their connections, distinguish running from stopped, filter by project, show a bridge's subnets and leases when selected, and show the ingress's sites when it is selected.

#### Scenario: Filter by project

- **WHEN** the owner picks the `default` project
- **THEN** instances, leases and sites of other projects are hidden, and the ingress shows only the sites that remain.

### Requirement: Site links

An instance with a site SHALL show a Web chip that opens the site's address in the default browser without navigating away, and the ingress panel SHALL list each site's address as a link with its target, origin, expiry and status.

#### Scenario: Open a site

- **WHEN** the owner clicks the Web chip on `myapp-web-1`
- **THEN** `https://myapp.macus.internal` opens in the default browser and the map stays on screen.
