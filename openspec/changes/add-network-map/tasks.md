# Tasks

Start after macus#86 stage 1 (exOS workload feeds on `/live`, the `:443` SNI split and the CA) and `add-server-store` (control socket). exOS must provide `exos-caddy` leases and events, the `sites.*` operations and grants, and lease creation from Compose labels in `exos-containers-gateway`. Unit, protocol and app tests do not establish guest behavior; hardware acceptance uses isolated state directories.

## 1. Data

- [ ] 1.1 Serve the `network` topic from exOS feeds. Verification: protocol tests for snapshot, change, gap resynchronisation and authorization.

## 2. Sites

- [ ] 2.1 Add `macus sites add|remove|list` and pass site names through the SNI split. Verification: tests for reserved, apex, taken and invalid names against an exOS fixture.
- [ ] 2.2 Apply the onboarding profile rules for `sites.preview` at issuance and rotation. Verify search and execution with previews enabled and disabled, a missing scope, a missing ExOS grant and an existing token.

## 3. Trust

- [ ] 3.1 Add the root's name constraint and `macus ca trust|untrust|status`. Verification: tests of the root's extensions and of trust state reporting.
- [ ] 3.2 Qualify Safari, Chrome and Firefox with enterprise roots: a site opens without warning after trust, and a certificate for another domain chained to the root is refused. Verification: hardware qualification record.

## 4. App

- [ ] 4.1 Add the Network page with the map, project filter, bridge and ingress panels, Web chips and Trust in Browsers. Verification: app tests for filtering, chip clicks not navigating, and the untrusted notice; snapshots in light and dark.

## 5. Acceptance

- [ ] 5.1 On isolated appliance state, run a Compose project with a labelled web service, add an owner site for `dev-box`, have Claude create a preview, trust the root, open all three from the map, and watch the preview expire. Verification: hardware acceptance record.

## 6. Reconcile

- [ ] 6.1 Update `add-local-ingress` on its branch to defer route registration and the listener to this change and keep its Caddy service and qualification. Verification: strict validation on that branch.
