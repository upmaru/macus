defmodule Macus.Docker.Readiness do
  @moduledoc """
  The engine's readiness, cached for admission (design decision 7 of
  `add-docker-engine`).

  The cache holds one snapshot: the engine target, its dialer, the shares
  and a `Docker.Capabilities` with a monotonic expiry of 10 s. `check/2`
  answers from it while it is fresh. When it is absent or expired, one
  refresh (`Macus.Docker.Engine.observe/1`) runs, and every concurrent
  caller waits on that same refresh up to its own timeout. A failed
  observation is remembered for `failure_ttl` (default 1 s), so a stopped
  engine is not probed by every request.

  `invalidate/1` drops the snapshot and starts a refresh. The dialer calls
  it on a dial failure, and with `exchange_events: true` (the Docker
  supervisor's instance) so does every Docker exchange that ends with
  `:engine_unavailable` or `:upstream_failed`, an engine failure before any
  response byte reached the client. A stale snapshot therefore serves at
  most that one request: later ones wait for the refresh and get a 503
  naming what it observed. `clear/1` drops everything before a lifecycle
  change, and the lifecycle `put/2`s the snapshot it observed.

  `clear/1`, `put/2` and `invalidate/1` advance a generation. A refresh
  that began in an earlier generation is obsolete when it ends: its result
  is not stored, so it can neither overwrite the lifecycle's snapshot nor
  restore an invalidated one. Its waiters get what the cache holds then, or
  wait for a new refresh.

  Readers use the ETS table named after the process (public so that an
  invalidation takes effect before the failing request answers), so a crash here never
  blocks a request longer than its own timeout: without the process,
  `check/2` answers `{:error, :unavailable}`.
  """

  use GenServer

  @failure_ttl 1_000
  @exchange_stop [:opsmaru_containers, :docker, :exchange, :stop]
  @engine_failures [:engine_unavailable, :upstream_failed]

  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @doc """
  A fresh snapshot, refreshing once when needed: `{:ok, snapshot}` or
  `{:error, state}` naming what the refresh observed.
  """
  @spec check(atom(), timeout()) :: {:ok, map()} | {:error, atom()}
  def check(server \\ __MODULE__, timeout \\ 5_000) do
    case cached(server) do
      {:ok, _} = fresh ->
        fresh

      {:error, _} = failure ->
        failure

      :refresh ->
        try do
          GenServer.call(server, :refresh, timeout)
        catch
          :exit, {:timeout, _} -> {:error, :engine_not_ready}
          :exit, _ -> {:error, :unavailable}
        end
    end
  end

  @doc """
  The last snapshot, fresh or not, without refreshing: what a request's
  context is built from once `check/2` let it through.
  """
  @spec current(atom()) :: {:ok, map(), boolean()} | :none
  def current(server \\ __MODULE__) do
    case lookup(server, :snapshot) do
      {:ok, snapshot} -> {:ok, snapshot, fresh?(snapshot)}
      :none -> :none
    end
  end

  @doc """
  Drops the snapshot at once, so no later request is admitted with it, and
  starts a refresh.
  """
  @spec invalidate(atom()) :: :ok
  def invalidate(server \\ __MODULE__) do
    :ets.delete(server, :snapshot)
    GenServer.cast(server, :invalidate)
  rescue
    ArgumentError -> :ok
  end

  @doc false
  # The telemetry handler of `exchange_events: true`: runs in the library's
  # exchange observer and never raises.
  def handle_exchange(@exchange_stop, _measurements, %{reason: reason}, server)
      when reason in @engine_failures,
      do: invalidate(server)

  def handle_exchange(_event, _measurements, _metadata, _server), do: :ok

  @doc "Drops the snapshot and any remembered failure."
  @spec clear(atom()) :: :ok
  def clear(server \\ __MODULE__), do: GenServer.call(server, :clear)

  @doc "Publishes a snapshot the lifecycle observed."
  @spec put(atom(), map()) :: :ok
  def put(server \\ __MODULE__, snapshot), do: GenServer.call(server, {:put, snapshot})

  defp cached(server) do
    now = now()

    with {:ok, snapshot} <- lookup(server, :snapshot),
         true <- fresh?(snapshot) do
      {:ok, snapshot}
    else
      _ ->
        case lookup(server, :failure) do
          {:ok, {state, until}} when until > now -> {:error, state}
          _ -> :refresh
        end
    end
  end

  defp lookup(server, key) do
    case :ets.lookup(server, key) do
      [{^key, value}] -> {:ok, value}
      [] -> :none
    end
  rescue
    ArgumentError -> :none
  end

  defp fresh?(%{capabilities: %{expires_at: expires_at}}), do: expires_at > now()
  defp fresh?(_snapshot), do: false

  # --- Server ---------------------------------------------------------------

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    table = :ets.new(name, [:named_table, :public, read_concurrency: true])

    handler =
      if Keyword.get(opts, :exchange_events, false) do
        Process.flag(:trap_exit, true)
        id = {__MODULE__, name}
        :telemetry.detach(id)
        :ok = :telemetry.attach(id, @exchange_stop, &__MODULE__.handle_exchange/4, name)
        id
      end

    {:ok,
     %{
       table: table,
       observe: Keyword.fetch!(opts, :observe),
       failure_ttl: Keyword.get(opts, :failure_ttl, @failure_ttl),
       handler: handler,
       generation: 0,
       refresh: nil,
       waiters: []
     }}
  end

  @impl true
  def terminate(_reason, %{handler: id}) when id != nil, do: :telemetry.detach(id)
  def terminate(_reason, _state), do: :ok

  @impl true
  def handle_call(:refresh, from, state) do
    case cached(state.table) do
      :refresh -> {:noreply, refresh(%{state | waiters: [from | state.waiters]})}
      answer -> {:reply, answer, state}
    end
  end

  def handle_call(:clear, _from, state) do
    :ets.delete(state.table, :snapshot)
    :ets.delete(state.table, :failure)
    {:reply, :ok, advance(state)}
  end

  def handle_call({:put, snapshot}, _from, state) do
    :ets.insert(state.table, {:snapshot, snapshot})
    :ets.delete(state.table, :failure)
    {:reply, :ok, advance(state)}
  end

  @impl true
  def handle_cast(:invalidate, state) do
    :ets.delete(state.table, :snapshot)
    :ets.delete(state.table, :failure)
    {:noreply, state |> advance() |> refresh()}
  end

  @impl true
  def handle_info({ref, result}, %{refresh: {_pid, ref, _generation}} = state) do
    Process.demonitor(ref, [:flush])
    finish(state, result)
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{refresh: {_pid2, ref, _}} = state),
    do: finish(state, {:error, :engine_not_ready})

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(_message, state), do: {:noreply, state}

  defp advance(state), do: %{state | generation: state.generation + 1}

  # One refresh at a time; callers that arrive meanwhile wait on it. A
  # running refresh of an earlier generation is left to end: `finish/2`
  # discards its result and starts the next one.
  defp refresh(%{refresh: {_, _, _}} = state), do: state

  defp refresh(state) do
    parent = self()
    observe = state.observe

    {pid, ref} =
      spawn_monitor(fn ->
        result =
          try do
            observe.()
          rescue
            _ -> {:error, :engine_not_ready}
          catch
            _, _ -> {:error, :engine_not_ready}
          end

        receive do
          {:go, ref} -> send(parent, {ref, result})
        end
      end)

    send(pid, {:go, ref})
    %{state | refresh: {pid, ref, state.generation}}
  end

  # An obsolete refresh stores nothing. Its waiters get the cache's answer,
  # or wait on a new refresh of this generation.
  defp finish(%{refresh: {_, _, generation}} = state, _result)
       when generation != state.generation do
    state = %{state | refresh: nil}

    case cached(state.table) do
      :refresh ->
        {:noreply, refresh(state)}

      answer ->
        Enum.each(state.waiters, &GenServer.reply(&1, answer))
        {:noreply, %{state | waiters: []}}
    end
  end

  defp finish(state, result) do
    answer =
      case result do
        {:ok, snapshot} ->
          :ets.insert(state.table, {:snapshot, snapshot})
          :ets.delete(state.table, :failure)
          {:ok, snapshot}

        {:error, reason} when is_atom(reason) ->
          :ets.insert(state.table, {:failure, {reason, now() + state.failure_ttl}})
          {:error, reason}

        _ ->
          :ets.insert(state.table, {:failure, {:engine_not_ready, now() + state.failure_ttl}})
          {:error, :engine_not_ready}
      end

    Enum.each(state.waiters, &GenServer.reply(&1, answer))
    {:noreply, %{state | refresh: nil, waiters: []}}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
