# Tasks

[upmaru/macus#121](https://github.com/upmaru/macus/pull/121) merged on 2026-12-24.

## 1. Channel lifetime, with the current library

Implemented separately in [upmaru/macus#124](https://github.com/upmaru/macus/pull/124), which has merged.

- [x] 1.1 Give the bridge channels 24 hours in `Macus.Docker.Dialer` (design decision 1), and keep the default for probes. Verify in `gateway_docker_test.exs`, with the packaged bridge and a lowered connection limit, that a flowing followed log and a flowing upgraded stream both outlive the connection's limit, and that both stop at it without the change.
- [x] 1.2 Correct `docs/server.md`: until section 2 lands, ordinary requests end 5 minutes after they start even while sending, upgraded engine streams end after 24 hours, and followed logs of native containers end after 60 seconds.

## 2. Limits by purpose, after the library release

The release is `opsmaru_containers` 0.5.4. [upmaru/macus#130](https://github.com/upmaru/macus/pull/130) moved the pin separately and set none of the limits below. It also covered followed logs of native containers past the connection's limit (part of 2.4).

The tests are in `gateway_docker_test.exs` and use lowered limits. The limits of 5 minutes, 1 hour and 24 hours were not run in full, and no real engine or Incus was used.

- [x] 2.1 Pin the `opsmaru_containers` release that contains `bound-responses-by-purpose`, and replace the dialer's copied connection with the bridge's `:stream_timeout`.
- [x] 2.2 Set `:follow_timeout` to 24 hours and `:transfer_timeout` to 1 hour, and pass `Docker.Plug.response_timeout/2` to `DockerIdle.cover/2` (design decisions 2 and 5).
- [x] 2.3 Verify through the gateway, with lowered limits and the packaged bridge: a flowing followed log outlives the ordinary limit and ends at its own; a silent wait does the same; a pull ends at the transfer limit; a finite log ends at the ordinary limit.
- [x] 2.4 Verify that a create without an answer ends at the ordinary limit, reaches the engine once and releases the lock for the next create, and that revoking a certificate ends its followed log within 5 seconds. Verify that a followed log of a native container outlives 60 seconds.
- [x] 2.5 State all limits in `docs/server.md`.

## 3. Checks and acceptance

- [x] 3.1 Pass `Integration/scripts/check.sh`, the server checks and `openspec validate --all --strict --no-interactive`.
- [ ] 3.2 With explicit opt-in and an isolated state directory, follow a container's logs for more than 5 minutes through a real engine, run an attached command for more than 60 seconds, and record the result separately from fixture tests.
