defmodule Macus.Store.RouteGate do
  @moduledoc """
  Admits the requests that take the route of agents
  (`Macus.Store.WorkloadRoutes`), and changes that route only while none is
  admitted. So no request begins on one path and ends on the other. One process
  per state.

  ## A request

  `run/2` admits the calling process for one function. Within it the route
  cannot change, however often it is read. A process that works for an admitted
  one is admitted with `join/2` before it does anything (`Macus.MCP.CallLimit`).
  When the first one is killed, its workers end a moment later, and until then
  they still count. A topic that stays open is admitted with `hold/1`.

  ## A change

  `change/3` first stops admitting. It ends held topics at once, and waits for
  the requests. After `:wait_ms` it asks those that are left to end, with the
  message `{Macus.Store.RouteGate, :end}`, and after `:grace_ms` more it kills
  them. Only when the last process is gone does it change the route, in one
  transaction. Then it admits again.

  The default wait is a little longer than a call without a command can take
  (`Macus.MCP.CallLimit`), so only a running command is ended by it. A command
  that Macus ended may still have taken effect.

  A change that has begun goes on when the owner's command is interrupted. Only a
  rollback stops a switch that still waits: it is cancelled, and the requests
  that are left go on. A switch does not stop a rollback. The
  time between is not recorded, because nothing depends on it: if the server
  stops before the transaction, the route is the earlier one and nothing has
  changed, and after it the route is the new one.

  Every admitted process is linked to this one. If this one fails, they end too,
  so that none is left that nobody counts.

  Configuration: `config :macus, Macus.Store.RouteGate, wait_ms: 35_000,
  grace_ms: 1_000`.
  """

  use GenServer

  require Logger

  alias Macus.{Configuration, Store}
  alias Macus.Store.WorkloadRoutes

  @wait_ms 35_000
  @grace_ms 1_000
  # What the store may take for the change itself, and then some.
  @margin_ms 20_000

  @typedoc "Names the admission of the calling process for a process that works for it."
  @type admission :: pid() | nil

  @doc "The gate of a prepared store."
  @spec child_specs(Store.t()) :: [Supervisor.child_spec()]
  def child_specs(%Store{} = store) do
    [
      Supervisor.child_spec({__MODULE__, store},
        id: {__MODULE__, Configuration.gateway_dir(store.state)}
      )
    ]
  end

  def start_link(%Store{} = store),
    do: GenServer.start_link(__MODULE__, store, name: name(store.state))

  defp name(state),
    do: {:via, Registry, {Store.registry(), {__MODULE__, Configuration.gateway_dir(state)}}}

  @doc """
  Runs `fun` as an admitted request. It is not run while the route is being
  changed (`:closed`) or without a running store (`:unavailable`).
  """
  @spec run(Configuration.t(), (-> result)) :: {:ok, result} | :closed | :unavailable
        when result: term()
  def run(state, fun) do
    with {:ok, gate} <- enter(state, :request) do
      Process.put(__MODULE__, gate)

      try do
        {:ok, fun.()}
      after
        Process.delete(__MODULE__)
        Process.delete({__MODULE__, :ending})
        leave(gate)
      end
    end
  end

  @doc "Admits the calling process until `release/1`. It is asked to end as soon as a change begins."
  @spec hold(Configuration.t()) :: :ok | :closed | :unavailable
  def hold(state), do: with({:ok, _gate} <- enter(state, :held), do: :ok)

  @doc "Ends what `hold/1` began."
  @spec release(Configuration.t()) :: :ok
  def release(state), do: leave(name(state))

  defp enter(state, kind) do
    GenServer.call(name(state), {:enter, kind}, :infinity)
  catch
    :exit, _ -> :unavailable
  end

  defp leave(gate) do
    GenServer.call(gate, :leave, :infinity)
    # Nothing is sent after the answer. A cancelled change may have asked before.
    forget()
  catch
    :exit, _ -> :ok
  end

  @doc "The admission of the calling process, or nil outside `run/2`."
  @spec admission() :: admission()
  def admission, do: Process.get(__MODULE__)

  @doc """
  Admits the calling process as a worker of `parent`, also while a change waits.
  `:closed` means that `parent` is gone, so its work must not begin.
  """
  @spec join(admission(), pid()) :: :ok | :closed
  def join(nil, _parent), do: :ok
  def join(gate, parent), do: GenServer.call(gate, {:join, parent}, :infinity)

  @doc "Whether the calling request has been asked to end. Once it has, it stays so."
  @spec ending?() :: boolean()
  def ending? do
    if admission() && asked?(), do: ending()
    Process.get({__MODULE__, :ending}, false)
  end

  @doc "Records that the calling request received the message to end."
  @spec ending() :: :ok
  def ending do
    Process.put({__MODULE__, :ending}, true)
    :ok
  end

  defp forget, do: if(asked?(), do: forget(), else: :ok)

  defp asked? do
    receive do
      {__MODULE__, :end} -> true
    after
      0 -> false
    end
  end

  @doc """
  The route, how often it changed, and the route that a change which waits for
  requests will bring. `era` names the time since the last rollback that the
  owner asked for.
  """
  @spec status(Configuration.t()) ::
          {:ok,
           %{
             route: String.t(),
             count: non_neg_integer(),
             changing: String.t() | nil,
             era: reference()
           }}
          | {:error, :store_unavailable}
  def status(state) do
    GenServer.call(name(state), :status, :infinity)
  catch
    :exit, _ -> {:error, :store_unavailable}
  end

  @doc """
  Changes the route as the owner of `uid`, as `Macus.Store.WorkloadRoutes.change/2`
  does, after every admitted request has ended. Returns the new count and how
  many requests did not end by themselves. If the route is `route` already, no
  request is interrupted.

  A change to `direct` cancels a switch that still waits, and returns how many
  requests that switch had asked to end. The switch returns `:switch_cancelled`.
  So does one with the `era` of an earlier `status/1`, if the owner asked for the
  direct route since, also when agents used it already. So a switch that was
  still checking what it needs does not follow a rollback.
  """
  @spec change(Configuration.t(), non_neg_integer(), String.t(), reference() | nil) ::
          {:ok, %{count: pos_integer(), ended: non_neg_integer()}}
          | {:cancelled, non_neg_integer()}
          | {:error, term()}
  def change(state, uid, route, era \\ nil) when route in ["exos", "direct"] do
    GenServer.call(name(state), {:change, uid, route, era}, longest())
  catch
    :exit, {:noproc, _} -> {:error, :store_unavailable}
    :exit, _ -> {:error, :route_change_unknown}
  end

  @doc "The longest time that `change/3` takes, in milliseconds."
  @spec longest() :: pos_integer()
  def longest, do: setting(:wait_ms, @wait_ms) + setting(:grace_ms, @grace_ms) + @margin_ms

  defp setting(name, default),
    do: Application.get_env(:macus, __MODULE__, []) |> Keyword.get(name, default)

  @impl true
  def init(store) do
    Process.flag(:trap_exit, true)
    {:ok, %{state: store.state, admitted: %{}, change: nil, era: make_ref()}}
  end

  @impl true
  def handle_call({:enter, kind}, {pid, _}, %{change: nil} = state),
    do: {:reply, {:ok, self()}, admit(state, pid, kind)}

  def handle_call({:enter, _kind}, _from, state), do: {:reply, :closed, state}

  def handle_call({:join, parent}, {pid, _}, state) do
    if is_map_key(state.admitted, parent),
      do: {:reply, :ok, admit(state, pid, :worker)},
      else: {:reply, :closed, state}
  end

  def handle_call(:leave, {pid, _}, state) do
    Process.unlink(pid)
    {:reply, :ok, gone(state, pid)}
  end

  def handle_call(:status, _from, state) do
    changing = state.change && state.change.route

    answer =
      with {:ok, {route, count}} <- current(state),
           do: {:ok, %{route: route, count: count, changing: changing, era: state.era}}

    {:reply, answer, state}
  end

  def handle_call({:change, _uid, "exos", era}, _from, %{era: now} = state)
      when is_reference(era) and era != now,
      do: {:reply, {:error, :switch_cancelled}, state}

  def handle_call({:change, uid, route, _era}, from, %{change: nil} = state) do
    state = if route == "direct", do: %{state | era: make_ref()}, else: state

    case current(state) do
      {:ok, {^route, _count}} -> {:reply, {:error, :unchanged}, state}
      {:ok, _other} -> {:noreply, close(state, uid, route, from)}
      error -> {:reply, error, state}
    end
  end

  def handle_call(
        {:change, _uid, "direct", _era},
        _from,
        %{change: %{route: "exos"} = change} = state
      ) do
    :erlang.cancel_timer(change.timer)
    log(change, {:error, :switch_cancelled})
    GenServer.reply(change.from, {:error, :switch_cancelled})
    {:reply, {:cancelled, change.ended}, %{state | change: nil, era: make_ref()}}
  end

  def handle_call({:change, _uid, _route, _era}, _from, state),
    do: {:reply, {:error, :route_changing}, state}

  defp close(state, uid, route, from) do
    ask(state, :held)
    timer = :erlang.start_timer(setting(:wait_ms, @wait_ms), self(), :ask)
    change = %{from: from, uid: uid, route: route, timer: timer, ended: 0}
    proceed(%{state | change: change})
  end

  # Only this process changes the route, so this holds until it does.
  defp current(state) do
    case Store.run(state.state, fn -> {WorkloadRoutes.current(), WorkloadRoutes.count()} end) do
      {:error, _} -> {:error, :store_unavailable}
      current -> {:ok, current}
    end
  catch
    _, _ -> {:error, :store_unavailable}
  end

  @impl true
  def handle_info({:timeout, timer, :ask}, %{change: %{timer: timer}} = state) do
    ended = ask(state, :request)
    timer = :erlang.start_timer(setting(:grace_ms, @grace_ms), self(), :kill)
    {:noreply, %{state | change: %{state.change | timer: timer, ended: ended}}}
  end

  def handle_info({:timeout, timer, :kill}, %{change: %{timer: timer}} = state) do
    for {pid, _kind} <- state.admitted, do: Process.exit(pid, :kill)
    {:noreply, state}
  end

  def handle_info({:EXIT, pid, _reason}, state), do: {:noreply, gone(state, pid)}
  # A timer of an earlier change.
  def handle_info(_message, state), do: {:noreply, state}

  defp admit(state, pid, kind) do
    # The exit of a process that is already dead arrives as a message.
    Process.link(pid)
    %{state | admitted: Map.put(state.admitted, pid, kind)}
  end

  defp gone(state, pid), do: proceed(%{state | admitted: Map.delete(state.admitted, pid)})

  defp ask(state, kind) do
    asked = for {pid, ^kind} <- state.admitted, do: send(pid, {__MODULE__, :end})
    length(asked)
  end

  # The change runs here, so that it is not left half way by the end of the
  # owner's request, and no request is admitted before its outcome is known.
  defp proceed(%{change: %{} = change, admitted: admitted} = state)
       when map_size(admitted) == 0 do
    :erlang.cancel_timer(change.timer)

    answer =
      with {:ok, count} <- commit(state, change),
           do: {:ok, %{count: count, ended: change.ended}}

    log(change, answer)
    GenServer.reply(change.from, answer)
    %{state | change: nil}
  end

  defp proceed(state), do: state

  defp commit(state, change) do
    Store.run(state.state, fn -> WorkloadRoutes.change(change.uid, change.route) end)
  catch
    _, _ -> {:error, :route_change_unknown}
  end

  defp log(change, {:ok, %{ended: ended}}),
    do:
      Logger.info(
        "Agents now use the #{change.route} route (#{ended} running requests were ended)"
      )

  defp log(change, {:error, reason}),
    do:
      Logger.warning("The route of agents was not changed to #{change.route}: #{inspect(reason)}")
end
