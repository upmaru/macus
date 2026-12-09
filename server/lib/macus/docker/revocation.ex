defmodule Macus.Docker.Revocation do
  @moduledoc """
  Ends the Docker streams of a certificate that gateway trust no longer
  grants the `docker` scope: removed (`incus config trust remove`), expired,
  or no longer readable from a safe store.

  Native Incus exchanges recheck their grant themselves. Docker relays and
  long Plug responses do not, so this process sweeps the Docker relay
  registry (`Opsmaru.Containers.Docker.Relays`, a duplicate-key `Registry`)
  every `interval` (default 1 s). Each key there is a `Macus.Docker.Peer`.
  A sweep takes one trust snapshot (`Macus.Proxy.Trust.snapshot/1`, which
  reads the files only when they changed), and a key that
  `Macus.Docker.Peer.valid_in?/3` refuses against it is cancelled with
  `Relays.cancel/3`, which ends its raw relays at once and its Plug
  responses within about 1.5 s. A sweep and its cancellation therefore end
  a revoked certificate's streams within the gateway's 5 s revocation bound.
  Anything else registered there, and every key while trust cannot be
  read, is cancelled too: the registry is for Docker peers only, and an
  unreadable store trusts nothing.

  Cancellations run in their own processes, at most one per key, so a slow
  one never delays the next sweep. New requests need no sweep: they resolve
  their peer against trust when they arrive.

  ## Options

    * `:registry` (required) — the Docker relay registry.
    * `:store` — a zero-arity function returning `{:ok, store}` for
      `Macus.Proxy.Trust`, or `:error`. Defaults to `Macus.Proxy.store/0`.
    * `:clock` — a zero-arity function returning the current `DateTime`.
    * `:interval` — milliseconds between sweeps, at most 2,000.
    * `:cancel_timeout` — passed to `Relays.cancel/3`, default 3,000.
    * `:name` — defaults to this module.
  """

  use GenServer

  alias Macus.Docker.Peer
  alias Macus.Proxy.Trust
  alias Opsmaru.Containers.Docker.Relays

  @interval 1_000
  @max_interval 2_000
  @cancel_timeout 3_000

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Sweeps now and returns the keys whose cancellation this sweep started.
  """
  @spec sweep(GenServer.server()) :: [term()]
  def sweep(server \\ __MODULE__), do: GenServer.call(server, :sweep)

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, @interval)

    unless is_integer(interval) and interval > 0 and interval <= @max_interval,
      do: raise(ArgumentError, "interval must be 1 to #{@max_interval} ms")

    state = %{
      registry: Keyword.fetch!(opts, :registry),
      store: Keyword.get(opts, :store, &Macus.Proxy.store/0),
      clock: Keyword.get(opts, :clock, &DateTime.utc_now/0),
      interval: interval,
      cancel_timeout: Keyword.get(opts, :cancel_timeout, @cancel_timeout),
      cancelling: %{}
    }

    {:ok, schedule(state)}
  end

  @impl true
  def handle_call(:sweep, _from, state) do
    {started, state} = run(state)
    {:reply, started, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    {_started, state} = run(state)
    {:noreply, schedule(state)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {:noreply, %{state | cancelling: Map.delete(state.cancelling, ref)}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp schedule(state) do
    Process.send_after(self(), :sweep, state.interval)
    state
  end

  defp run(state) do
    busy = MapSet.new(Map.values(state.cancelling))
    keys = Enum.reject(keys(state.registry), &MapSet.member?(busy, &1))
    revoked = if keys == [], do: [], else: revoked(state, keys)

    cancelling =
      Enum.reduce(revoked, state.cancelling, fn key, acc ->
        {_pid, ref} =
          spawn_monitor(fn -> Relays.cancel(state.registry, key, state.cancel_timeout) end)

        Map.put(acc, ref, key)
      end)

    {revoked, %{state | cancelling: cancelling}}
  end

  # Only keys with a live process. A relay that has just ended stays in the
  # registry until its partition handles the exit, and cancelling it again
  # in that gap would only repeat a finished cancellation.
  defp keys(registry) do
    registry
    |> Registry.select([{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.filter(fn {_key, pid} -> Process.alive?(pid) end)
    |> Enum.map(fn {key, _pid} -> key end)
    |> Enum.uniq()
  rescue
    # A stopped registry has already ended its relays and guards.
    ArgumentError -> []
  end

  # One trust read and one clock reading per sweep, however many keys.
  defp revoked(state, keys) do
    with {:ok, store} <- state.store.(),
         {:ok, snapshot} <- Trust.snapshot(store) do
      now = state.clock.()
      Enum.reject(keys, &Peer.valid_in?(snapshot, &1, now))
    else
      _ -> keys
    end
  end
end
