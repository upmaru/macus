# Design

## Context

The lowest of three limits ends a Docker response:

| Limit | Today | Where |
| --- | --- | --- |
| Exec channel lifetime | 60 seconds | default `stream_timeout` of `Macus.Docker.Engine.connection/1` |
| Request limit | 5 minutes ordinary, 24 hours upgraded | `Macus.Docker.http_stream_timeout/0`; the library's raw handler |
| Listener idle limit, silent responses only | 60 seconds; since macus#121, the request limit plus 30 seconds | `Macus.Gateway.DockerIdle` |

## Decisions

### 1. The dialer sets the channel lifetime

`Macus.Docker.Dialer` gives the bridge channels 24 hours. The relay still ends each stream at its own limit, so this only stops the channel from ending it first.

- With `opsmaru_containers` 0.5.3, the dialer passes `ExecBridge.dial/3` a copy of the target whose connection has the longer `stream_timeout`.
- Once the library has the bridge's `:stream_timeout` option, the dialer passes that and the copy goes away.

The value is not set in `Engine.connection/1`. That client also serves readiness probes, provisioning and native reads, which must keep their short limit. The probe dialer keeps the default too.

### 2. Limits by purpose

| Requests | Limit | Reason |
| --- | --- | --- |
| Followed logs, events, streaming stats, wait | 24 hours | They have no end of their own. The limit matches upgraded streams. |
| Image pull, push, load and save, classic build, container export and archive | 1 hour | They end with their data, so they need less than a follow. An hour is a choice, not a match with native transfers, which get 24 hours in [upmaru/macus#127](https://github.com/upmaru/macus/pull/127). |
| Everything else | 5 minutes | Unchanged. |

The library classifies the request, so Macus keeps no route list. A single longer limit was rejected: it would also lengthen creates, and the library caps it at 1 hour.

### 3. Mutations keep their short lock

`Macus.Docker.Mutations` serializes container create and rename, network create and volume create, for at most `options.stream`. None of these is a follow or a transfer, so the lock stays bounded at 5 minutes. `MacusWeb.Docker` keeps passing the time that remains after waiting for the lock as `:stream`. No request is sent twice.

### 4. Revocation does not wait for the limit

Removing or expiring a certificate cancels its Docker streams through `Docker.Relays`, within the existing 5 seconds, whatever limit they have left. A client that disconnects ends its own response.

### 5. The idle limit follows the request

`DockerIdle.cover/2` gets `Docker.Plug.response_timeout(conn, options)` in place of `options.stream`. The body must still have arrived first, so a stalled upload is closed at 60 seconds.

## Risks

- **Longer-held resources.** Each follow holds one Incus exec and one client connection for up to 24 hours. Enrolled clients can already hold upgraded streams that long, and revocation frees them. A disconnect frees an ordinary response at once, but a quiet upgraded stream only at the engine's next output, so an abandoned one can hold its exec until the limit. Before the change the 60 second cut hid this. A better signal has to come from `teals` or the library.
- **Raised in only one place.** If one of the three limits is missed, the lowest still wins. Task 2.3 tests the whole path with the real bridge.
- **Fixture evidence.** A real engine behind a real Incus has not been tested. Task 3.2 covers it and stays open until the owner opts in.
