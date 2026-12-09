# Tasks

## 1. exOS service

- [ ] 1.1 Export the optional exOS NixOS module for stock Caddy. Configure an inactive service, private admin socket, dedicated identity, empty bootstrap config, and private persistent data. Exercise explicit start, stop and CA reuse in a NixOS fixture.
- [ ] 1.2 Import the module into the LTS appliance with a persistent, mount-guarded state directory and storage lifecycle ordering. Validate the real exOS source pin, both channel evaluations, and a measured LTS candidate.

## 2. Macus ingress

- [ ] 2.1 Implement bounded private owner-only guest control for status, apply, stop and CA retrieval. Generate only exact hostname HTTP reverse proxy routes, and verify service readiness and TLS configuration before reporting success.
- [ ] 2.2 Reuse the private numeric guest port data relay and IPv4 Mac loopback socket behavior. Verify TLS passthrough, collision handling, generation changes, listener withdrawal, and independence from raw Docker forwarding.
- [ ] 2.3 Add the owner runtime configuration and status operations. Persist exact named routes, confirm native publication identity, reapply after restart, handle disappearing upstreams, and export only the public CA.
- [ ] 2.4 Wire registered names into Macus DNS and document owner trust and explicit hostname override. Validate on the published dependency set.

## 3. Hardware acceptance

- [ ] 3.1 On authorized disposable exOS LTS state, verify disabled boot, two HTTPS routes through port 8444, trusted SNI host selection, LAN isolation, restart and CA continuity after an appliance root change.
- [ ] 3.2 Verify that PostgreSQL reaches macOS through an Incus proxy device while ingress changes and stops. Clean up test resources and leave OrbStack untouched.
