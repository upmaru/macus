defmodule Macus.Docker.Dialer do
  @moduledoc """
  The transport to dockerd (design decision 5 of `add-docker-engine`):
  `opsmaru_containers`'s packaged `Transport.ExecBridge`, one Incus exec of
  the bridge helper per Docker client connection, with no pooling.

  It adds two things to the library's dialer:

    * A dial that fails invalidates the readiness snapshot
      (`Macus.Docker.Readiness.invalidate/1`), so an engine that stopped
      outside Macus while its snapshot was fresh costs one failed request,
      and later requests wait for a refresh that names its state instead of
      dialing.
    * The exec channels may live for 24 hours (the bridge's
      `:stream_timeout`), as long as the longest Docker stream may. They
      otherwise end with the Incus connection's `stream_timeout`, 60 seconds
      by default, in the middle of a stream. The library's relay still ends
      each stream at its own limit, and when its peer is revoked. The
      bridge refuses the option for a client that carries a request
      context, so a target must not have one.
  """

  @behaviour Opsmaru.Containers.Transport

  alias Opsmaru.Containers.Transport.ExecBridge

  @socket "/run/docker.sock"
  # WebSocket pings on the exec channels keep quiet streams (events, followed
  # logs) alive through the guest relay.
  @keepalive 30_000
  @stream_timeout 86_400_000

  @doc "The dialer for a context: the helper's guest path and the readiness cache to tell."
  @spec dialer(String.t() | nil, atom() | nil) :: {module(), map()}
  def dialer(helper, readiness \\ Macus.Docker.Readiness) do
    {__MODULE__,
     %{
       bridge: [
         helper: helper,
         socket: @socket,
         keepalive_interval: @keepalive,
         stream_timeout: @stream_timeout
       ],
       readiness: readiness
     }}
  end

  @doc """
  The same dialer for the engine's own readiness probes: their dial
  failures are what the probe reports, so they must not invalidate the
  cache the probe is refreshing (which would discard the result and probe
  again at once). A probe's client carries a request context, which bounds
  its streams, so the bridge gets no `:stream_timeout`. Other dialers are
  returned unchanged.
  """
  @spec probe({module(), term()}) :: {module(), term()}
  def probe({__MODULE__, %{bridge: bridge} = options}) do
    bridge = Keyword.delete(bridge, :stream_timeout)
    {__MODULE__, %{options | bridge: bridge, readiness: nil}}
  end

  def probe(dialer), do: dialer

  @impl true
  def dial(target, %{bridge: bridge} = options, deadline) do
    case ExecBridge.dial(target, bridge, deadline) do
      {:ok, stream} ->
        {:ok, stream}

      {:error, _} = error ->
        if readiness = options[:readiness], do: Macus.Docker.Readiness.invalidate(readiness)
        error
    end
  end
end
