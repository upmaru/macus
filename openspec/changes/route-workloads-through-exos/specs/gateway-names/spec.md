# Spec Delta

## ADDED Requirements

### Requirement: Loopback name listener

When names are enabled, the Macus server SHALL listen on `127.0.0.1:443` and `[::1]:443` and on no other address for names. It SHALL route each TLS connection by its SNI before decrypting anything:
- a control name SHALL terminate TLS in Macus;
- a registered preview name SHALL be passed through undecrypted;
- any other name, or no SNI, SHALL be refused with the TLS `unrecognized_name` alert and closed.

After TLS terminates for a control name, every request on that connection SHALL carry a `Host` (or HTTP/2 `:authority`) equal to the SNI name, compared without case and ignoring an explicit `:443`. A request whose host differs SHALL be refused with `421 Misdirected Request` and SHALL NOT be relayed, so the API a request reaches is always the one whose name the client's TLS handshake named.

The listener SHALL run without root. If the port is occupied, names SHALL be reported unavailable. Macus MUST NOT fall back to another port, or fail the gateway port, runtime or MCP. The configured gateway port and remote listener SHALL keep their existing path routes.

#### Scenario: Unknown name

- **WHEN** a client connects to `127.0.0.1:443` with SNI `example.com`
- **THEN** the handshake is refused with `unrecognized_name` and nothing is relayed

#### Scenario: Host differs from SNI

- **WHEN** a client completes TLS with SNI `incus.macus.internal` and then sends a request with `Host: docker.macus.internal`
- **THEN** Macus answers `421 Misdirected Request` and opens no `exos.sock` stream for it

#### Scenario: Port in use

- **WHEN** another process already holds `127.0.0.1:443`
- **THEN** status and `macus doctor` report names unavailable with the holder if it can be read, and the gateway port still serves `/runtime`, `/1.0`, `/mcp` and `/live`

### Requirement: Control names

The control names are under the workload domain, `macus.internal` by default. Macus SHALL serve them with leaf certificates issued by the Macus root CA:

| Name | Serves |
| --- | --- |
| `macus.internal` | the gateway: `/runtime`, `/mcp` and `/live` |
| `incus.macus.internal` | native Incus `/1.0` and discovery, relayed to `exos-incus-gateway` |
| `docker.macus.internal` | the Docker Engine API over TLS, relayed to `exos-containers-gateway` |

exOS SHALL have no hostname. Each control name SHALL serve only its own surface and return that surface's unknown-path failure for anything else. The Mac's Unix socket SHALL remain the default docker context.

#### Scenario: Docker path on the gateway name

- **WHEN** a client requests `/v1.47/containers/json` on `macus.internal`
- **THEN** it receives the gateway's unknown-path failure and no request reaches exOS

#### Scenario: No exOS name

- **WHEN** a client resolves or connects to `exos.macus.internal`
- **THEN** it gets no special answer from Macus and is never routed to exOS

### Requirement: Preview passthrough

A preview name SHALL be passed through only when exOS reports a live `exos-caddy` lease for it.
- Macus SHALL follow exOS's activity feed to add and remove preview names.
- It SHALL answer them in DNS with `127.0.0.1`.
- Macus SHALL buffer the bounded ClientHello while it opens an outer HTTP/1.1 `GET /ingress/previews/{canonical-sni}` on the domain apex over `exos.sock`, with `Connection: Upgrade` and `Upgrade: exos-preview/1`. It SHALL sign this empty request under `gateway-assertions` as `macus:preview` with only `ingress.preview` on the leased target.
- The ingress context SHALL verify the admission, scope, target and live lease for that exact DNS name and connect only to its fixed local ingress TLS listener. Only after a matching `101 Switching Protocols` SHALL Macus forward the original ClientHello and subsequent encrypted bytes unchanged. On refusal, expiry before upgrade or failed negotiation it SHALL close without forwarding TLS bytes.
- When the lease is withdrawn or expires, Macus SHALL stop answering and passing through that name within one resync.
- Macus MUST NOT write ingress routes itself. Previews are requested only through exOS operations.

#### Scenario: Agent publishes a preview

- **WHEN** an agent runs `preview_publish` through `/mcp` and exOS grants a lease for `shop.macus.internal`
- **THEN** Macus answers `shop.macus.internal` with `127.0.0.1` and passes its TLS connections to the ingress undecrypted

#### Scenario: Refused preview upgrade

- **WHEN** the lease is withdrawn after the SNI lookup but before exOS authorizes the upgrade
- **THEN** exOS refuses the tunnel and no client TLS bytes reach the ingress

#### Scenario: Withdrawn preview

- **WHEN** the lease for `shop.macus.internal` is withdrawn
- **THEN** within one resync the name no longer resolves to `127.0.0.1` and new connections with that SNI are refused

### Requirement: Name precedence and shadowing

Names SHALL resolve in this order:
1. Reserved labels: the domain apex, `incus`, `docker` and any further labels Macus reserves.
2. Registered preview names.
3. Automatic instance and container names.

Macus SHALL reserve the apex itself and each control label and its subtree against previews. It SHALL also reserve the entire `default.<domain>` subtree for automatic instance aliases. Macus SHALL reject preview leases at or under those labels in DNS and SNI routing. An instance in the default project SHALL also answer at `<instance>.default.<domain>`, so an instance whose short name is shadowed stays reachable. Status and `macus doctor` SHALL list every shadowed name and the name that shadows it.

#### Scenario: Instance named incus

- **WHEN** the default project has an instance named `incus`
- **THEN** `incus.macus.internal` stays the native Incus control name, the instance answers at `incus.default.macus.internal`, and doctor reports the shadowing

#### Scenario: Preview shadows an instance

- **WHEN** a preview lease holds `web.macus.internal` and the default project has an instance `web`
- **THEN** `web.macus.internal` answers `127.0.0.1` for the preview and the instance answers at `web.default.macus.internal`

#### Scenario: Two leases target the same instance

- **WHEN** leases arrive for `web.macus.internal` and `web.default.macus.internal` while the default project contains `web`
- **THEN** only the short name is eligible for passthrough and the fallback continues to resolve to the instance

#### Scenario: Preview under a reserved name

- **WHEN** exOS reports a preview lease for `api.docker.macus.internal`
- **THEN** Macus ignores it for DNS and passthrough and reports the refused name

### Requirement: Single Macus root CA

Macus SHALL keep one root CA for the workload domain.
- Its private key SHALL stay owner-private on the Mac, in the login Keychain or an owner-only file, and never cross to the guest.
- The root SHALL issue the control-name leaf certificates.
- It SHALL sign one intermediate CA for the exOS ingress from a CSR read with `GET /ingress/ca/csr`, installed with `PUT /ingress/ca`. The intermediate's key stays in the guest.
- The intermediate SHALL carry X.509 name constraints that permit the workload domain and exclude `incus.<domain>`, `docker.<domain>` and other reserved labels. Because RFC 5280 constraints cannot exclude the apex without excluding the whole domain, the apex SHALL be protected by the SNI split, which never passes a control name through.
- Rotating the root or a control-name leaf SHALL be an explicit owner action that status and doctor report.

#### Scenario: Ingress intermediate

- **WHEN** exOS's ingress presents a CSR for its intermediate
- **THEN** Macus signs it with name constraints permitting `macus.internal` and excluding `incus.macus.internal` and `docker.macus.internal`, and installs it with `PUT /ingress/ca`

#### Scenario: Ingress cert for a control name

- **WHEN** the ingress mints a certificate for `docker.macus.internal`
- **THEN** clients reject it under the intermediate's name constraints, and Macus never passes that SNI to the ingress anyway

### Requirement: Client trust setup

Client setup SHALL use the names when they are available, and the gateway endpoint otherwise:
- `macus client setup` SHALL register the Incus remote at `https://incus.macus.internal`, verify and pin the presented certificate, and enroll the selected client certificate through exOS.
- Docker setup SHALL put the Macus root CA in a TLS docker context for `docker.macus.internal`, while the default context stays the Mac's Unix socket.

Setup MUST NOT add the root CA to the system or browser trust store. Browser trust for previews is a separate owner decision. Rotating the Incus control-name leaf SHALL require running client setup again, and doctor SHALL report a pinned remote whose certificate no longer matches.

#### Scenario: Incus remote by name

- **WHEN** names are available and the owner runs `macus client setup`
- **THEN** the remote points at `https://incus.macus.internal`, its certificate is pinned, the client certificate is trusted by exOS, and `incus list` works

#### Scenario: Names unavailable

- **WHEN** container DNS or the `:443` listener is unavailable
- **THEN** setup registers the gateway endpoint as today and reports that names were not used

### Requirement: Names depend on the resolver

Names SHALL require the container DNS resolver file and helper from `add-container-dns`. The name server SHALL answer:
- control names with `127.0.0.1`;
- preview names with `127.0.0.1`;
- automatic names with their bridge addresses, as `add-container-dns` defines.

Without the resolver, the names SHALL be reported unavailable, and `127.0.0.1` with the gateway port SHALL keep working for every surface.

#### Scenario: Resolver not installed

- **WHEN** the network helper is not installed
- **THEN** `incus.macus.internal` does not resolve, status says names need the helper, and the gateway endpoint still serves native Incus, Docker, `/runtime`, `/mcp` and `/live`
