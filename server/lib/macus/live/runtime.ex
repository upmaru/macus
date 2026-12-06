defmodule Macus.Live.Runtime do
  @moduledoc """
  The runtime observer's source (`Macus.Live.Source`) for the `runtime`
  topic: the Swift daemon's private `GET /v1/runtime/events` stream, read
  with `Macus.Runtime.Client.open_events/2`. There is one key, `:runtime`.

  ## Value

      %{"status" => status, "incus" => incus}

  `status` is the daemon's latest line: the runtime progress fields plus
  `incus_access`. A line arrives only when one of them changes, so the
  observer pushes only then. Lines that arrive together are pushed one at a
  time, in order, so no phase is skipped.

  `incus` holds the Incus figures, which the runtime status does not carry.
  Each time `incus_access` becomes `"open"` the source reads `GET /1.0` and
  `GET /1.0/resources` once, through `Macus.MCP.IncusHost` as the server's
  own principal:

    * `%{"state" => "closed"}`: Incus is closed to clients, so no figure is
      current and none is read;
    * `%{"state" => "reading"}`: the reads are running;
    * `%{"state" => "open", "version" => figure, "resources" => figure}`,
      each figure being `%{"value" => value}` or `%{"unavailable" =>
      reason}`, so a failed read is reported for its figure only.

  Nothing is read while access is closed: a read still running when access
  closes, or when the source ends, is cancelled.

  ## Incus access for other observers

  Every change of `incus_access` is broadcast on `Macus.PubSub` at
  `access_topic/0` as `{Macus.Live.Runtime, :incus_access, "open" |
  "closed"}`. When the stream fails, access is no longer known and
  `"closed"` is broadcast.

  ## Failure

  A missing or unsafe `runtime.sock`, a refusal, a malformed line, the end
  of the stream (the daemon stopped) or no line or keep-alive within the
  stall limit (default 75 s, against the daemon's 30 s keep-alive) is a
  source failure: the observer reports `unavailable` with the reason and
  reconnects with backoff.

  Configuration: `config :macus, Macus.Live.Runtime, stall_ms: 75_000`.
  """

  @behaviour Macus.Live.Source

  alias Macus.MCP.IncusHost
  alias Macus.Runtime.{Client, Error}

  @stall_ms 75_000
  @access_topic "runtime:incus_access"
  @principal "macus-live-runtime"

  @doc "The `Macus.PubSub` topic `incus_access` changes are broadcast on."
  @spec access_topic() :: String.t()
  def access_topic, do: @access_topic

  @impl true
  def topic(:runtime), do: "runtime"

  @impl true
  def init(:runtime, _opts) do
    stall = Keyword.get(Application.get_env(:macus, __MODULE__, []), :stall_ms, @stall_ms)

    with {:ok, state, uid} <- owner(),
         {:ok, client} <- Client.new(state, uid),
         {:ok, stream} <- Client.open_events(client) do
      {:ok,
       %{
         stream: stream,
         stall: stall,
         timer: schedule(stall),
         seen: now(),
         status: nil,
         queue: [],
         draining: false,
         access: nil,
         incus: %{"state" => "closed"},
         read: nil
       }}
    else
      {:error, %Error{code: code}} -> {:error, reason(code)}
      :error -> {:error, "runtime_unconfigured"}
    end
  end

  @impl true
  def handle_info(:stall_check, state) do
    if now() - state.seen > state.stall,
      do: {:error, "runtime_stream_stalled", state},
      else: {:noreply, %{state | timer: schedule(state.stall)}}
  end

  def handle_info({ref, figures}, %{read: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    value(%{state | read: nil, incus: Map.put(figures, "state", "open")})
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{read: %Task{ref: ref}} = state) do
    failed = %{"unavailable" => "incus_read_failed"}

    value(%{
      state
      | read: nil,
        incus: %{"state" => "open", "version" => failed, "resources" => failed}
    })
  end

  def handle_info({__MODULE__, :next}, state), do: next(%{state | draining: false})

  def handle_info(message, state) do
    case Client.event_message(state.stream, message) do
      :unknown ->
        {:noreply, state}

      {:ok, stream, statuses} ->
        next(%{state | stream: stream, seen: now(), queue: state.queue ++ statuses})

      {:error, code} ->
        {:error, stream_reason(code), %{state | stream: nil}}
    end
  end

  @impl true
  def terminate(state) do
    if state.stream, do: Client.close_events(state.stream)
    if state.timer, do: Process.cancel_timer(state.timer)
    cancel_read(state)
    # Access is no longer known once this stream is gone.
    if state.access == "open", do: broadcast("closed")
    :ok
  end

  # One queued line per message, so each is pushed as its own value. Lines
  # arriving meanwhile join the queue behind the ones already there.
  defp next(%{queue: []} = state), do: {:noreply, state}

  defp next(%{queue: [status | rest]} = state) do
    state = apply_status(status, %{state | queue: rest})

    state =
      if rest != [] and not state.draining do
        send(self(), {__MODULE__, :next})
        %{state | draining: true}
      else
        state
      end

    value(state)
  end

  defp apply_status(%{"incus_access" => access} = status, state) do
    state = %{state | status: status}

    cond do
      access == state.access ->
        state

      access == "open" ->
        broadcast(access)
        task = Task.Supervisor.async_nolink(Macus.Live.Tasks, &read_incus/0)
        %{state | access: access, read: task, incus: %{"state" => "reading"}}

      true ->
        broadcast(access)
        # A read still running is for access that has ended.
        cancel_read(state)
        %{state | access: access, read: nil, incus: %{"state" => "closed"}}
    end
  end

  defp cancel_read(%{read: %Task{} = task}), do: Task.shutdown(task, :brutal_kill)
  defp cancel_read(_state), do: nil

  defp value(%{status: nil} = state), do: {:noreply, state}

  defp value(state),
    do: {:value, %{"status" => state.status, "incus" => state.incus}, state}

  defp broadcast(access),
    do: Phoenix.PubSub.broadcast(Macus.PubSub, @access_topic, {__MODULE__, :incus_access, access})

  # Incus figures, read once per opening of access.

  @doc false
  def read_incus do
    case incus_client() do
      {:ok, client} ->
        %{"version" => version(client), "resources" => resources(client)}

      {:error, _} ->
        failed = %{"unavailable" => "incus_unreachable"}
        %{"version" => failed, "resources" => failed}
    end
  end

  defp incus_client do
    env = Application.get_env(:macus, IncusHost, []) |> Macus.Auth.owner_defaults()

    caller = %TamaMCP.Context{
      principal: @principal,
      owner_key: Keyword.get(env, :owner_key),
      scopes: []
    }

    IncusHost.client(caller)
  end

  defp version(%Opsmaru.Incus{server: %{environment: %{"server_version" => version}}})
       when is_binary(version),
       do: %{"value" => version}

  defp version(_client), do: %{"unavailable" => "incus_invalid_response"}

  defp resources(client) do
    with {:ok, %{metadata: model}} <- Opsmaru.Incus.call(client, "GetServerResources", %{}),
         %{"cpu" => %{"total" => cpus}, "memory" => %{"total" => total, "used" => used}} =
           data
         when is_integer(cpus) and is_integer(total) and is_integer(used) <-
           Opsmaru.Incus.Model.encode(model) do
      disks = get_in(data, ["storage", "disks"]) || []

      disk =
        disks |> Enum.map(&Map.get(&1, "size", 0)) |> Enum.filter(&is_integer/1) |> Enum.sum()

      %{
        "value" => %{
          "cpus" => cpus,
          "memory" => %{"total" => total, "used" => used},
          "disk" => %{"total" => disk}
        }
      }
    else
      {:error, _} -> %{"unavailable" => "incus_read_failed"}
      _ -> %{"unavailable" => "incus_invalid_response"}
    end
  end

  # Reasons are short and stable; they are shown to clients.

  defp owner do
    case Macus.Auth.owner() do
      {:ok, state, uid} -> {:ok, state, uid}
      _ -> :error
    end
  end

  defp reason(:unavailable), do: "runtime_unavailable"
  defp reason(:unsafe_socket), do: "runtime_unsafe"
  defp reason(:timeout), do: "runtime_timeout"
  defp reason(_code), do: "runtime_unreachable"

  defp stream_reason(:unavailable), do: "runtime_stream_closed"
  defp stream_reason(:timeout), do: "runtime_timeout"
  defp stream_reason(_code), do: "runtime_invalid_response"

  defp schedule(stall), do: Process.send_after(self(), :stall_check, div(stall, 3))
  defp now, do: System.monotonic_time(:millisecond)
end
