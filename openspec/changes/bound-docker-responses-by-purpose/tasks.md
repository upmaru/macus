# Tasks

Start after [upmaru/macus#121](https://github.com/upmaru/macus/pull/121) has merged.

## 1. Channel lifetime, with the current library

- [ ] 1.1 Give the bridge channels 24 hours in `Macus.Docker.Dialer` (design decision 1), and keep the default for probes. Verify in `gateway_docker_test.exs`, with the packaged bridge and a lowered connection limit, that a flowing followed log and a flowing upgraded stream both outlive the connection's limit, and that both stop at it without the change.
- [ ] 1.2 Correct `docs/server.md`: until section 2 lands, ordinary requests end 5 minutes after they start even while sending, and upgraded streams end after 24 hours.

## 2. Limits by purpose, after the library release

- [ ] 2.1 Pin the `opsmaru_containers` release that contains `bound-responses-by-purpose`, and replace the dialer's copied connection with the bridge's `:stream_timeout`.
- [ ] 2.2 Set `:follow_timeout` to 24 hours and `:transfer_timeout` to 1 hour, and pass `Docker.Plug.response_timeout/2` to `DockerIdle.cover/2` (design decisions 2 and 5).
- [ ] 2.3 Verify through the gateway, with lowered limits and the packaged bridge: a flowing followed log outlives the ordinary limit and ends at its own; a silent wait does the same; a pull ends at the transfer limit; a finite log ends at the ordinary limit.
- [ ] 2.4 Verify that a create without an answer ends at the ordinary limit, reaches the engine once and releases the lock for the next create, and that revoking a certificate ends its followed log within 5 seconds.
- [ ] 2.5 State all limits in `docs/server.md`.

## 3. Checks and acceptance

- [ ] 3.1 Pass `Integration/scripts/check.sh`, the server checks and `openspec validate --all --strict --no-interactive`.
- [ ] 3.2 With explicit opt-in and an isolated state directory, follow a container's logs for more than 5 minutes through a real engine, run an attached command for more than 60 seconds, and record the result separately from fixture tests.
