defmodule Macus.Docker.Forwarding do
  @moduledoc """
  Mirrors the managed Docker engines' last confirmed TCP publications to
  macOS IPv4 loopback. One process owns the sockets and decides admission.
  Subscriptions, snapshots, acceptors and byte streams run independently.
  """

  use GenServer

  alias Macus.Docker.Forwarding.{Relay, Source}

  @loopback {127, 0, 0, 1}
  @poll 5_000
  @coalesce 100
  @listener_limit 128
  @bind_attempts 32
  @session_limit 32
  @per_port_limit 8
  @socket_options [
    :binary,
    :inet,
    ip: @loopback,
    packet: :raw,
    active: false,
    exit_on_close: false,
    # On macOS SO_REUSEADDR can shadow a running wildcard listener.
    reuseaddr: false,
    backlog: 16,
    buffer: 16_384,
    send_timeout: 30_000,
    send_timeout_close: true
  ]

  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  def status(server \\ __MODULE__) do
    GenServer.call(server, :status)
  catch
    :exit, _ -> report("unavailable", "forwarding_not_running")
  end

  @doc "Closes stale listeners and sessions before rereading the persisted owner policy."
  def invalidate(server \\ __MODULE__) do
    GenServer.call(server, :invalidate)
  catch
    :exit, _ -> :ok
  end

  @doc false
  def native_changed(server \\ __MODULE__), do: GenServer.cast(server, :native_changed)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    send(self(), :poll)

    {:ok,
     %{
       config: Keyword.fetch!(opts, :config),
       source: Keyword.get(opts, :source, Source),
       native_source: Keyword.get(opts, :native_source),
       interval: Keyword.get(opts, :interval, @poll),
       session_limit: Keyword.get(opts, :session_limit, @session_limit),
       bind_attempts: Keyword.get(opts, :bind_attempts, @bind_attempts),
       bind_cursor: 0,
       subscription: nil,
       replacement: nil,
       renewal: nil,
       context: nil,
       refresh: nil,
       requested: nil,
       pending: false,
       enabled: false,
       nested_inventory: nil,
       nested_reason: "checking_engine",
       native_inventory: nil,
       native_reason: nil,
       native_context: nil,
       native_refresh: nil,
       native_requested: nil,
       native_pending: false,
       listeners: %{},
       sessions: %{},
       unsupported: [],
       status: report("disabled")
     }}
  end

  @impl true
  def handle_call(:status, _, state) do
    rows =
      for {port, listener} <- Enum.sort(state.listeners) do
        %{port: port, status: listener.status}
        |> put_reason(listener[:reason])
        |> Map.put(:upstream_failures, listener.failures)
      end

    {:reply, %{state.status | listeners: rows, unsupported: state.unsupported}, state}
  end

  def handle_call(:invalidate, _, state) do
    result = state |> reset() |> apply_policy()
    {:reply, :ok, result}
  end

  def handle_call({:accept, port, ticket, socket}, {acceptor, _}, state) do
    case state.listeners[port] do
      %{acceptor: ^acceptor, ticket: ^ticket, claims: [claim]}
      when map_size(state.sessions) < state.session_limit ->
        admit(state, claim, ticket, socket)

      _ ->
        {:reply, :reject, state}
    end
  end

  @impl true
  def handle_cast(:native_changed, state), do: {:noreply, request_native(state)}

  @impl true
  def handle_info(:poll, state) do
    Process.send_after(self(), :poll, state.interval)
    {:noreply, apply_policy(state)}
  end

  def handle_info({:event_ready, pid, context, renew_at}, state) do
    case state do
      %{subscription: {^pid, _}, context: nil} ->
        {:noreply, state |> activate(context, renew_at) |> start_snapshot()}

      %{replacement: %{worker: {^pid, _}, context: nil}} ->
        if context.identity == state.context.identity do
          replacement = %{state.replacement | context: context, renew_at: renew_at}
          {:noreply, start_snapshot(%{state | replacement: replacement})}
        else
          {:noreply, unavailable(state, :engine_replaced)}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:event_renew, pid}, %{subscription: {pid, _}, replacement: nil} = state) do
    replacement = %{worker: open_subscription(state), context: nil, renew_at: nil}
    {:noreply, %{state | replacement: replacement, renewal: nil}}
  end

  def handle_info({:event_changed, pid}, %{subscription: {pid, flag}} = state) do
    :atomics.put(flag, 1, 0)
    {:noreply, request_snapshot(state)}
  end

  def handle_info({:event_changed, pid}, %{replacement: %{worker: {pid, flag}}} = state) do
    :atomics.put(flag, 1, 0)
    {:noreply, request_snapshot(state)}
  end

  def handle_info({:event_error, pid, reason}, %{subscription: {pid, _}} = state),
    do: {:noreply, unavailable(state, reason)}

  def handle_info({:event_error, pid, reason}, %{replacement: %{worker: {pid, _}}} = state),
    do: {:noreply, unavailable(state, reason)}

  def handle_info({:snapshot_due, ref}, %{requested: ref} = state),
    do: {:noreply, start_snapshot(%{state | requested: nil})}

  def handle_info({:snapshot, pid, result}, %{refresh: {pid, replacement}} = state) do
    state = %{state | refresh: nil}

    case result do
      {:ok, inventory} ->
        next =
          %{state | nested_inventory: inventory}
          |> reconcile()
          |> replace_subscription(replacement)

        {:noreply, if(next.pending, do: request_snapshot(%{next | pending: false}), else: next)}

      {:error, reason} ->
        {:noreply, unavailable(state, reason)}
    end
  end

  def handle_info({:native_due, ref}, %{native_requested: ref} = state) do
    owner = self()
    %{native_source: source, config: config} = state
    pid = spawn_link(fn -> send(owner, {:native_snapshot, self(), source.snapshot(config)}) end)
    {:noreply, %{state | native_refresh: pid, native_requested: nil}}
  end

  def handle_info({:native_snapshot, pid, result}, %{native_refresh: pid} = state) do
    state = %{state | native_refresh: nil}

    state =
      case result do
        {:ok, context, inventory} ->
          %{state | native_context: context, native_inventory: inventory, native_reason: nil}

        {:error, reason} ->
          clear_native(state, reason)
      end

    next = reconcile(state)

    {:noreply,
     if(next.native_pending, do: request_native(%{next | native_pending: false}), else: next)}
  end

  def handle_info({:dial_failed, port, ticket, reason}, state) do
    case state.listeners[port] do
      %{ticket: ^ticket, claims: [claim]} = listener ->
        listeners = Map.put(state.listeners, port, %{listener | failures: listener.failures + 1})
        state = %{state | listeners: listeners}
        next = if reason == :publication_changed, do: refresh_claim(state, claim), else: state
        {:noreply, next}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:EXIT, pid, _}, %{subscription: {pid, _}} = state),
    do: {:noreply, unavailable(state, :event_subscription_lost)}

  def handle_info({:EXIT, pid, _}, %{replacement: %{worker: {pid, _}}} = state),
    do: {:noreply, unavailable(state, :event_subscription_lost)}

  def handle_info({:EXIT, pid, _}, %{refresh: {pid, _}} = state),
    do: {:noreply, unavailable(state, :inventory_unavailable)}

  def handle_info({:EXIT, pid, _}, %{native_refresh: pid} = state),
    do: {:noreply, state |> clear_native(:native_inventory_unavailable) |> reconcile()}

  def handle_info({:EXIT, pid, _}, state) do
    case Map.pop(state.sessions, pid) do
      {nil, _} ->
        case Enum.find(state.listeners, fn {_, listener} -> listener[:acceptor] == pid end) do
          {port, %{claims: [claim]}} ->
            {:noreply, state |> remove_listener(port) |> refresh_claim(claim)}

          nil ->
            {:noreply, state}
        end

      {_, sessions} ->
        {:noreply, %{state | sessions: sessions}}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state), do: reset(state)

  defp apply_policy(state) do
    case state.source.policy(state.config) do
      :enabled when state.subscription == nil ->
        %{state | enabled: true} |> request_native() |> start_subscription()

      :enabled ->
        %{state | enabled: true} |> request_native() |> request_snapshot()

      :disabled ->
        %{reset(state) | status: report("disabled")}

      {:error, reason} ->
        %{reset(state) | status: report("unavailable", to_string(reason))}
    end
  end

  defp start_subscription(state) do
    status =
      if state.status.state == "disabled",
        do: report("unavailable", "checking_engine"),
        else: state.status

    %{state | subscription: open_subscription(state), status: status}
  end

  defp open_subscription(state) do
    owner = self()
    flag = :atomics.new(1, [])

    pid =
      spawn_link(fn ->
        source = state.source

        with {:ok, context} <- source.context(state.config) do
          source.events(context, fn
            {:ready, renew_at} ->
              send(owner, {:event_ready, self(), context, renew_at})

            :changed ->
              if :atomics.exchange(flag, 1, 1) == 0,
                do: send(owner, {:event_changed, self()})
          end)
        end
        |> case do
          {:error, reason} -> send(owner, {:event_error, self(), reason})
          _ -> :ok
        end
      end)

    {pid, flag}
  end

  defp activate(%{subscription: {pid, _}} = state, context, renew_at) do
    renewal =
      if is_integer(renew_at),
        do: Process.send_after(self(), {:event_renew, pid}, renew_at, abs: true)

    %{state | context: context, renewal: renewal}
  end

  # The old reader stays active until a snapshot begun after the replacement
  # reached ready confirms the same engine. An older refresh cannot promote
  # the replacement even if it reports an unchanged port inventory.
  defp replace_subscription(
         %{subscription: {old, _}, replacement: %{worker: {pid, _}} = replacement} = state,
         pid
       ) do
    kill(old)

    %{state | subscription: replacement.worker, replacement: nil}
    |> activate(replacement.context, replacement.renew_at)
  end

  defp replace_subscription(state, _), do: state

  defp request_snapshot(%{context: nil} = state), do: state
  defp request_snapshot(%{refresh: {_, _}} = state), do: %{state | pending: true}
  defp request_snapshot(%{requested: ref} = state) when is_reference(ref), do: state

  defp request_snapshot(state) do
    ref = make_ref()
    Process.send_after(self(), {:snapshot_due, ref}, @coalesce)
    %{state | requested: ref}
  end

  defp start_snapshot(%{context: nil} = state), do: state
  defp start_snapshot(%{refresh: {_, _}} = state), do: %{state | pending: true}

  defp start_snapshot(state) do
    owner = self()
    %{source: source, config: config, context: %{identity: identity}} = state

    replacement =
      case state.replacement do
        %{worker: {pid, _}, context: %{identity: ^identity}} -> pid
        _ -> nil
      end

    pid =
      spawn_link(fn ->
        send(owner, {:snapshot, self(), source.snapshot(config, identity)})
      end)

    %{state | refresh: {pid, replacement}}
  end

  defp request_native(%{enabled: false} = state), do: state
  defp request_native(%{native_source: nil} = state), do: state

  defp request_native(%{native_refresh: pid} = state) when is_pid(pid),
    do: %{state | native_pending: true}

  defp request_native(%{native_requested: ref} = state) when is_reference(ref), do: state

  defp request_native(state) do
    ref = make_ref()
    Process.send_after(self(), {:native_due, ref}, @coalesce)
    %{state | native_requested: ref}
  end

  defp refresh_claim(state, %{source: :native}), do: request_native(state)
  defp refresh_claim(state, _), do: request_snapshot(state)

  defp clear_native(state, reason \\ nil),
    do: %{
      state
      | native_inventory: nil,
        native_context: nil,
        native_refresh: nil,
        native_reason: if(reason, do: to_string(reason))
    }

  defp reconcile(state) do
    empty = %{ports: %{}, unsupported: []}
    nested = state.nested_inventory || empty
    native = state.native_inventory || empty
    claims = Map.merge(nested.ports, native.ports, fn _, a, b -> a ++ b end)
    unsupported = nested.unsupported ++ native.unsupported

    # Revoke stale sockets first, so a simultaneous replacement can bind its
    # port in the same pass. An ambiguous claim cannot retain a prior relay.
    state =
      Enum.reduce(state.listeners, state, fn {port, listener}, acc ->
        if Map.get(claims, port) == listener.claims, do: acc, else: remove_listener(acc, port)
      end)

    listening =
      Enum.count(state.listeners, fn {_, listener} -> listener.status == "listening" end)

    # Rotate attempts across busy ports. Healthy sockets stay open and do not
    # use the per-snapshot attempt budget.
    {earlier, later} =
      Enum.split_while(Enum.sort(claims), fn {port, _} -> port <= state.bind_cursor end)

    {state, _, _} =
      Enum.reduce(
        later ++ earlier,
        {state, listening, state.bind_attempts},
        &reconcile_listener/2
      )

    status =
      if state.nested_inventory || state.native_inventory,
        do: report("ready"),
        else: report("unavailable", state.native_reason || state.nested_reason)

    %{state | unsupported: unsupported, status: status}
  end

  defp reconcile_listener({port, mappings}, {state, listening, remaining} = unchanged) do
    case state.listeners[port] do
      %{status: "listening"} ->
        unchanged

      listener ->
        {entry, attempted?} = next_listener(port, mappings, listener, listening, remaining)
        listeners = Map.put(state.listeners, port, entry)
        cursor = if attempted?, do: port, else: state.bind_cursor
        opened = if entry.status == "listening", do: 1, else: 0
        remaining = if attempted?, do: remaining - 1, else: remaining
        {%{state | listeners: listeners, bind_cursor: cursor}, listening + opened, remaining}
    end
  end

  defp next_listener(_port, [_, _ | _] = claims, _listener, _listening, _remaining),
    do: {entry(claims, "conflict", "ambiguous_claim"), false}

  defp next_listener(_port, claims, _listener, listening, _remaining)
       when listening >= @listener_limit,
       do: {entry(claims, "unavailable", "listener_limit"), false}

  defp next_listener(_port, claims, listener, _listening, 0),
    do: {listener || entry(claims, "unavailable", "listener_pending"), false}

  defp next_listener(port, [claim], _listener, _listening, _remaining),
    do: {open(port, claim), true}

  defp open(port, claim) do
    case :gen_tcp.listen(port, @socket_options) do
      {:ok, socket} ->
        owner = self()
        ticket = make_ref()
        acceptor = spawn_link(fn -> accept(socket, owner, port, ticket) end)

        Map.merge(entry([claim], "listening"), %{
          socket: socket,
          ticket: ticket,
          acceptor: acceptor
        })

      {:error, :eaddrinuse} ->
        entry([claim], "conflict", "port_in_use")

      {:error, _} ->
        entry([claim], "unavailable", "bind_failed")
    end
  end

  defp entry(claims, status, reason \\ nil),
    do: %{claims: claims, status: status, reason: reason, failures: 0}

  defp accept(listener, owner, port, ticket) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        handoff(GenServer.call(owner, {:accept, port, ticket, socket}), socket)
        accept(listener, owner, port, ticket)

      {:error, _} ->
        :ok
    end
  end

  defp handoff({:ok, pid}, socket) do
    case :gen_tcp.controlling_process(socket, pid) do
      :ok -> send(pid, {:forward_socket, socket})
      {:error, _} -> :gen_tcp.close(socket)
    end
  end

  defp handoff(:reject, socket), do: :gen_tcp.close(socket)

  defp admit(state, %{port: port} = claim, ticket, socket) do
    if Enum.count(state.sessions, fn {_, {value, _}} -> value == port end) < @per_port_limit do
      owner = self()
      {source, context} = upstream(state, claim)

      pid =
        spawn_link(fn ->
          Relay.await_socket(source, context, claim, fn reason ->
            send(owner, {:dial_failed, port, ticket, reason})
          end)
        end)

      {:reply, {:ok, pid}, %{state | sessions: Map.put(state.sessions, pid, {port, socket})}}
    else
      {:reply, :reject, state}
    end
  end

  defp upstream(state, %{source: :native}), do: {state.native_source, state.native_context}
  defp upstream(state, _), do: {state.source, state.context}

  defp remove_listener(state, port) do
    {listener, listeners} = Map.pop(state.listeners, port)

    if socket = listener[:socket] do
      :gen_tcp.close(socket)
      kill(listener.acceptor)
    end

    {revoked, kept} = Enum.split_with(state.sessions, fn {_, {value, _}} -> value == port end)

    Enum.each(revoked, fn {pid, {_, socket}} ->
      # This mapping was revoked. Abort the live connection so its stale
      # bytes cannot drain and a replacement listener need not wait for it.
      :inet.setopts(socket, linger: {true, 0})
      :gen_tcp.close(socket)
      kill(pid)
    end)

    %{state | listeners: listeners, sessions: Map.new(kept)}
  end

  defp unavailable(state, reason) do
    state = reset_nested(state)
    reconcile(%{state | nested_reason: to_string(reason)})
  end

  defp reset_nested(state) do
    case state.subscription do
      {pid, _} -> kill(pid)
      nil -> :ok
    end

    if state.replacement, do: kill(elem(state.replacement.worker, 0))
    if state.renewal, do: Process.cancel_timer(state.renewal)
    if state.refresh, do: kill(elem(state.refresh, 0))

    %{
      state
      | subscription: nil,
        replacement: nil,
        renewal: nil,
        context: nil,
        refresh: nil,
        requested: nil,
        pending: false,
        nested_inventory: nil
    }
  end

  defp reset(state) do
    if state.native_refresh, do: kill(state.native_refresh)

    state = Enum.reduce(Map.keys(state.listeners), state, &remove_listener(&2, &1))
    state = state |> reset_nested() |> clear_native()

    %{
      state
      | enabled: false,
        native_requested: nil,
        native_pending: false,
        nested_reason: "checking_engine",
        bind_cursor: 0,
        unsupported: []
    }
  end

  defp kill(pid), do: Process.exit(pid, :kill)

  defp report(status, reason \\ nil),
    do: put_reason(%{state: status, listeners: [], unsupported: []}, reason)

  defp put_reason(report, nil), do: report
  defp put_reason(report, reason), do: Map.put(report, :reason, reason)
end
