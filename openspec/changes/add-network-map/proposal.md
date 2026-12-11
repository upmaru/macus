# Proposal

## Why

`Macus.app` needs a Network page that shows how the Mac, the exOS appliance, its bridges and the instances connect, and which of them serve websites the owner can open. The mock (screens 1 and 10 of the Miro board) draws this, but no change specifies where the data comes from or how a site gets its name.

Sites already have a route: macus#86 (`route-workloads-through-exos`) splits loopback `:443` by SNI and passes registered preview names through to the ingress Caddy in the appliance (`exos-caddy`), under a name-constrained intermediate of the Macus root. It leaves two things open: how names are registered (previews "follow once `add-local-ingress` is reconciled"), and whether browsers trust the root ("a separate decision"). The owner's `add-local-ingress` branch registers routes by hand on a port-8444 listener, which macus#86 has since assigned to health.

## What Changes

- **The Network page.** A pannable map of This Mac (gateway, published ports, HTTPS :443), the appliance, each managed bridge, the web ingress and every instance, with running and stopped edges and a project filter. Selecting a bridge shows its addresses and leases; selecting the ingress shows its sites. All data comes over `/live`.
- **Sites.** A site is an exOS ingress lease: a name under the workload domain routed by the ingress Caddy to one instance port. Kinds:
  - **Owner sites:** `macus sites add NAME --instance I --port P`, persistent.
  - **Compose sites:** a service labelled `macus.http.host: myapp` (and `macus.http.port: 3000` when it exposes more than one port) gets `myapp.<domain>` while it runs.
  - **Previews:** agents create them through `/mcp` (`sites.preview`) with an expiry, under policy.
- **Clickable addresses.** Each site appears on its instance as a **Web** chip and in the ingress panel with its address, target, origin and expiry. Clicking opens the default browser.
- **Browser trust as an owner choice.** `macus ca trust` adds the Macus root to the login keychain as trusted for TLS, after macOS's own confirmation. The app offers it from the ingress panel. The root becomes name-constrained to the workload domain, so trusting it can never vouch for any other site.
- **Reconciling `add-local-ingress`.** Its hand-registered routes become owner sites; the 8444 listener is dropped in favour of `:443`.

## Capabilities

### New Capabilities

- `network-map`: the Network page and its live data.
- `web-sites`: site kinds, naming, Compose labels, previews, browser trust.

### Modified Capabilities

None in main specs. Amends macus#86 decision 6 (the root's name constraint) and supersedes the route registration and listener of `add-local-ingress`.

## Impact

- **exOS:** `exos-caddy` lease operations and events, the `sites.*` operations and grants, and lease creation from Compose labels by `exos-containers-gateway`. Listed in tasks as prerequisites.
- **Macus:** the `network` live topic, `macus sites` and `macus ca trust` over the control socket (`add-server-store`), the root's name constraint.
- **App:** the Network page.
