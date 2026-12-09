# Proposal

## Why

Macus can relay raw TCP ports from exOS to macOS loopback. Local web services
also need shared, hostname-based HTTPS without a separate web proxy per app.

## What Changes

- Include stock Caddy as an optional native systemd service in the exOS LTS
  Macus appliance. The service remains inactive until the owner enables it.
- Give explicitly registered web names one loopback-only HTTPS listener on
  macOS. Reuse the existing Macus loopback transport and terminate TLS in
  Caddy inside exOS.
- Keep the Caddy admin endpoint owner-private and keep its local CA on
  persistent guest storage. Expose only the public CA certificate to the owner.
- Use confirmed Incus proxy ports as web upstreams. Continue using Incus proxy
  devices for raw TCP publishing.

## Capabilities

### New Capabilities

- `local-ingress` defines owner-managed HTTPS routes, guest service lifecycle,
  and loopback publication.

### Modified Capabilities

## Impact

exOS supplies the optional service. The Macus appliance imports it and connects
its persistent state to existing guest storage. Macus owns route configuration
and the macOS listener. The container DNS change supplies normal macOS hostname
resolution once its resolver is enabled.
