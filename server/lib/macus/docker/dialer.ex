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
    * The exec channels may live for 24 hours, as long as the library lets
      an upgraded stream live. They otherwise end with the Incus
      connection's `stream_timeout`, 60 seconds by default, in the middle
      of a stream. The library's relay still ends each stream at its own
      limit, and when its peer is revoked. Only this dial's copy of the
      connection changes: the same client also serves lifecycle calls, which
      keep their short limit, and native containers, whose streams take their
      lifetime from the request.
  """

  @behaviour Opsmaru.Containers.Transport

  alias Opsmaru.Containers.Transport.ExecBridge

  @socket "/run/docker.sock"
  # WebSocket pings on the exec channels keep quiet streams (events, followed
  # logs) alive through the guest relay.
  @keepalive 30_000
  @stream_lifetime 86_400_000

  @doc "The dialer for a context: the helper's guest path and the readiness cache to tell."
  @spec dialer(String.t() | nil, atom() | nil) :: {module(), map()}
  def dialer(helper, readiness \\ Macus.Docker.Readiness) do
    {__MODULE__,
     %{
       bridge: [helper: helper, socket: @socket, keepalive_interval: @keepalive],
       readiness: readiness,
       stream_lifetime: @stream_lifetime
     }}
  end

  @doc """
  The same dialer for the engine's own readiness probes: their dial
  failures are what the probe reports, so they must not invalidate the
  cache the probe is refreshing (which would discard the result and probe
  again at once). A probe is short, so it also keeps the connection's own
  stream lifetime. Other dialers are returned unchanged.
  """
  @spec probe({module(), term()}) :: {module(), term()}
  def probe({__MODULE__, %{} = options}),
    do: {__MODULE__, %{options | readiness: nil, stream_lifetime: nil}}

  def probe(dialer), do: dialer

  @impl true
  def dial(target, %{bridge: bridge} = options, deadline) do
    case ExecBridge.dial(outlive(target, options[:stream_lifetime]), bridge, deadline) do
      {:ok, stream} ->
        {:ok, stream}

      {:error, _} = error ->
        if readiness = options[:readiness], do: Macus.Docker.Readiness.invalidate(readiness)
        error
    end
  end

  defp outlive(target, nil), do: target

  defp outlive(%{client: %{connection: connection} = client} = target, lifetime),
    do: %{target | client: %{client | connection: %{connection | stream_timeout: lifetime}}}
end
