defmodule Macus.Live.Revocation do
  @moduledoc """
  Closes the `/live` sockets of a certificate that gateway trust no longer
  grants the `incus` scope: removed (`incus config trust remove`), expired,
  held only as `docker`, or no longer readable from a safe store.

  A Phoenix socket is neither a native exchange, which rechecks its own
  grant, nor a Docker relay, which `Macus.Docker.Revocation` sweeps. This
  process sweeps `Macus.Live.Sockets` every `interval` (default 1 s) the
  same way: one trust read per sweep (`Macus.Proxy.Trust.snapshot/1`), and
  every socket admitted with a certificate that the snapshot does not grant
  the `incus` scope is sent Phoenix's `"disconnect"` on its id
  (`MacusWeb.LiveSocket.disconnect/1`). A socket still alive `grace` later
  is killed, so a sweep closes it within the gateway's 5 s bound. While
  trust cannot be read every such socket is closed, because an unreadable
  store trusts nothing. A socket admitted with a bearer credential as well
  is closed too, not downgraded: its client reconnects with what it still
  holds.

  Sockets admitted with a bearer credential only are `Macus.Auth.Streams`'s.

  ## Options

    * `:store` — a zero-arity function returning `{:ok, store}` for
      `Macus.Proxy.Trust`, or `:error`. Defaults to `Macus.Proxy.store/0`.
    * `:clock` — a zero-arity function returning the current `DateTime`.
    * `:entries` — a zero-arity function returning the sockets to check.
      Defaults to `Macus.Live.Sockets.entries/0`.
    * `:interval` — milliseconds between sweeps, at most 2,000, or
      `:manual` to sweep only on `sweep/1`.
    * `:grace` — milliseconds before a socket that did not close is killed,
      default 1,000.
    * `:name` — defaults to this module.
  """

  use GenServer

  require Logger

  alias Macus.Proxy.Trust

  @interval 1_000
  @max_interval 2_000
  @grace 1_000

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Sweeps now and returns the sockets this sweep told to close."
  @spec sweep(GenServer.server()) :: [pid()]
  def sweep(server \\ __MODULE__), do: GenServer.call(server, :sweep)

  @impl true
  def init(opts) do
    interval =
      Keyword.get_lazy(opts, :interval, fn ->
        Keyword.get(Application.get_env(:macus, Macus.Live, []), :revocation_interval, @interval)
      end)

    unless interval == :manual or
             (is_integer(interval) and interval > 0 and interval <= @max_interval),
           do: raise(ArgumentError, "interval must be 1 to #{@max_interval} ms or :manual")

    state = %{
      store: Keyword.get(opts, :store, &Macus.Proxy.store/0),
      clock: Keyword.get(opts, :clock, &DateTime.utc_now/0),
      entries: Keyword.get(opts, :entries, &Macus.Live.Sockets.entries/0),
      interval: interval,
      grace: Keyword.get(opts, :grace, @grace),
      closing: MapSet.new()
    }

    {:ok, schedule(state)}
  end

  @impl true
  def handle_call(:sweep, _from, state) do
    {closed, state} = run(state)
    {:reply, closed, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    {_closed, state} = run(state)
    {:noreply, schedule(state)}
  end

  def handle_info({:enforce, pid}, state) do
    if Process.alive?(pid), do: Process.exit(pid, :kill)
    {:noreply, %{state | closing: MapSet.delete(state.closing, pid)}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp schedule(%{interval: :manual} = state), do: state

  defp schedule(state) do
    Process.send_after(self(), :sweep, state.interval)
    state
  end

  defp run(state) do
    sockets =
      for {pid, %{id: id, certificate: %{} = certificate}} <- state.entries.(),
          not MapSet.member?(state.closing, pid),
          do: {pid, id, certificate}

    revoked = if sockets == [], do: [], else: revoked(state, sockets)

    for {pid, id} <- revoked do
      MacusWeb.LiveSocket.disconnect(id)
      Process.send_after(self(), {:enforce, pid}, state.grace)
    end

    revoked = Enum.map(revoked, &elem(&1, 0))

    if revoked != [],
      do: Logger.info("Closed #{length(revoked)} live socket(s) of revoked certificates")

    {revoked, %{state | closing: Enum.into(revoked, state.closing)}}
  end

  # One trust read and one clock reading per sweep, however many sockets.
  defp revoked(state, sockets) do
    with {:ok, store} <- state.store.(),
         {:ok, snapshot} <- Trust.snapshot(store) do
      now = state.clock.()

      for {pid, id, certificate} <- sockets,
          not valid?(snapshot, certificate, now),
          do: {pid, id}
    else
      _ -> Enum.map(sockets, fn {pid, id, _certificate} -> {pid, id} end)
    end
  end

  defp valid?(snapshot, %{fingerprint: fingerprint, certificate: der}, now) do
    match?(
      {:ok, %{"fingerprint" => ^fingerprint}},
      Trust.lookup_in(snapshot, der, now, "incus")
    )
  end
end
