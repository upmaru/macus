# Proposal

## Why

Docker responses through the gateway end while data is still flowing. `docker logs -f`, `docker events` and `docker wait` are cut, and so is a long pull or push. Two limits cause it. Both were reproduced on 2026-12-24 with the gateway's `teals` listener and fixtures, not with a real engine:

- **5 minutes, ordinary requests.** `Docker.Plug` ends every response at `stream_timeout`, which Macus sets to 300 seconds. With the limit lowered to 0.7 seconds, a followed log that sends a line every 100 ms stopped after 6 of 20 lines.
- **60 seconds, every request.** Each engine stream runs over an Incus exec, whose channels end after the Incus connection's `stream_timeout`. `Macus.Docker.Engine.connection/1` does not set it, so the default of 60 seconds applies, whatever deadline the request has. Over the packaged bridge and the real Incus client, a stream sending every 200 ms stopped at 60 seconds. This happened for an ordinary response and for an upgraded one, so attached commands and BuildKit builds are cut too.

The client cannot tell. The ordinary response ends with a normal terminating chunk, so `docker logs -f` exits as if the container had stopped.

## What Changes

- **Channel lifetime (works with the current library, implemented in [upmaru/macus#124](https://github.com/upmaru/macus/pull/124)):** the exec channels behind a Docker stream may live for 24 hours, the limit upgraded streams already have. The request's own limit then ends it.
- **Limits by purpose (needs an `opsmaru_containers` release):** the library's change `bound-responses-by-purpose` ([upmaru/opsmaru-containers#75](https://github.com/upmaru/opsmaru-containers/pull/75)) lets a host set separate limits. Macus sets:
  - 24 hours for followed logs, events, streaming stats and wait;
  - 1 hour for image pull, push, load and save, a classic build, and container export and archive;
  - 5 minutes, as today, for everything else, including every create.
- The silent-response limit of the listener follows the limit of the request it covers.
- `docs/server.md` states these limits.

Not in this change:

- A visible error for a response cut at its limit.
- The 1 GiB cap on one stream.
- Native attach and attached exec, whose limits come from the library's raw handler.
- An upgraded stream whose client left while the engine is quiet. `teals` reports the close as the end of input, so the stream is found abandoned only at the engine's next output or at its limit.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `docker-engine`: limits of Docker responses.

## Impact

- **Code:** `Macus.Docker`, `Macus.Docker.Dialer`, `MacusWeb.Docker`, the `opsmaru_containers` pin, `docs/server.md`.
- **Depends on:** [upmaru/macus#121](https://github.com/upmaru/macus/pull/121), merged, which added `Macus.Gateway.DockerIdle`, and, for the second part, an `opsmaru_containers` release. The owner publishes that release.
- **Clients:** no change except that long responses continue.
