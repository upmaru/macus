defmodule Macus.Ingress.Listener do
  @moduledoc false

  use GenServer

  alias Macus.{Configuration, GuestLoopback, PrivatePath}
  alias Macus.Docker.Forwarding.Relay
  alias Opsmaru.Containers.Transport.Stream

  @port 8444
  @session_limit 8
  @socket_options [
    :binary,
    :inet,
    ip: {127, 0, 0, 1},
    packet: :raw,
    active: false,
    exit_on_close: false,
    # Keep the existing owner of a concrete or wildcard listener.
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

  # The controller supplies a verified Caddy generation.
  def publish(server, generation) when not is_nil(generation),
    do: GenServer.call(server, {:publish, generation})

  def withdraw(server), do: GenServer.call(server, :withdraw)
  def status(server), do: GenServer.call(server, :status)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    %Configuration{} = config = Keyword.fetch!(opts, :state)

    {:ok,
     %{
       guest: %{
         directory: config.state_dir,
         path: Configuration.ports_socket(config),
         uid: Keyword.fetch!(opts, :uid)
       },
       port: Keyword.get(opts, :listen_port, @port),
       listener: nil,
       sessions: %{},
       state: :closed,
       reason: nil
     }}
  end

  @impl true
  def handle_call(:status, _, state) do
    port = if state.listener, do: state.listener.port, else: state.port
    {:reply, %{state: state.state, port: port, reason: state.reason}, state}
  end

  def handle_call({:publish, generation}, _, state) do
    case owned_guest_socket(state.guest) do
      :ok -> publish_owned(state, generation)
      {:error, reason} -> unavailable(state, reason)
    end
  end

  def handle_call(:withdraw, _, state),
    do: {:reply, :ok, %{retire(state) | state: :closed, reason: nil}}

  def handle_call({:accept, ticket, socket}, {acceptor, _}, state) do
    case state.listener do
      %{acceptor: ^acceptor, ticket: ^ticket} when map_size(state.sessions) < @session_limit ->
        owner = self()
        guest = state.guest

        worker =
          spawn_link(fn ->
            Relay.await_socket(__MODULE__, guest, nil, fn reason ->
              send(owner, {:dial_failed, ticket, reason})
            end)
          end)

        {:reply, {:ok, worker}, %{state | sessions: Map.put(state.sessions, worker, socket)}}

      _ ->
        {:reply, :reject, state}
    end
  end

  @impl true
  def handle_info({:dial_failed, ticket, reason}, %{listener: %{ticket: ticket}} = state),
    do: {:noreply, %{retire(state) | state: :unavailable, reason: reason}}

  def handle_info({:EXIT, pid, _}, %{listener: %{acceptor: pid}} = state),
    do: {:noreply, %{retire(state) | state: :unavailable, reason: :accept_failed}}

  def handle_info({:EXIT, pid, _}, state),
    do: {:noreply, %{state | sessions: Map.delete(state.sessions, pid)}}

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state), do: retire(state)

  @doc false
  def dial(guest, _, deadline) do
    with :ok <- owned_guest_socket(guest),
         {:ok, socket} <- GuestLoopback.connect(guest.path, @port, deadline) do
      {:ok, %Stream{adapter: Relay, handle: socket}}
    else
      _ -> {:error, :guest_transport_unavailable}
    end
  end

  defp owned_guest_socket(%{directory: directory, path: path, uid: uid}) do
    with :ok <- PrivatePath.private_dir(directory, uid),
         :ok <- PrivatePath.private_entry(path, uid, :socket) do
      :ok
    else
      _ -> {:error, :guest_transport_unavailable}
    end
  end

  defp publish_owned(%{listener: %{generation: generation}} = state, generation),
    do: {:reply, :ok, state}

  defp publish_owned(state, generation) do
    state = retire(state)

    case :gen_tcp.listen(state.port, @socket_options) do
      {:ok, socket} ->
        {:ok, port} = :inet.port(socket)
        owner = self()
        ticket = make_ref()
        acceptor = spawn_link(fn -> accept(socket, owner, ticket) end)

        listener = %{
          socket: socket,
          port: port,
          generation: generation,
          ticket: ticket,
          acceptor: acceptor
        }

        {:reply, :ok, %{state | listener: listener, state: :listening, reason: nil}}

      {:error, :eaddrinuse} ->
        {:reply, {:error, :port_in_use}, %{state | state: :conflict, reason: :port_in_use}}

      {:error, _} ->
        unavailable(state, :bind_failed)
    end
  end

  defp unavailable(state, reason),
    do: {:reply, {:error, reason}, %{retire(state) | state: :unavailable, reason: reason}}

  defp accept(listener, owner, ticket) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        handoff(GenServer.call(owner, {:accept, ticket, socket}), socket)
        accept(listener, owner, ticket)

      {:error, _} ->
        :ok
    end
  end

  defp handoff({:ok, worker}, socket) do
    case :gen_tcp.controlling_process(socket, worker) do
      :ok -> send(worker, {:forward_socket, socket})
      {:error, _} -> :gen_tcp.close(socket)
    end
  end

  defp handoff(:reject, socket), do: :gen_tcp.close(socket)

  defp retire(state) do
    if state.listener do
      :gen_tcp.close(state.listener.socket)
      Process.exit(state.listener.acceptor, :kill)
    end

    Enum.each(state.sessions, fn {worker, socket} ->
      # Abort the old connection before allowing a replacement generation.
      :inet.setopts(socket, linger: {true, 0})
      :gen_tcp.close(socket)
      Process.exit(worker, :kill)
    end)

    %{state | listener: nil, sessions: %{}}
  end
end
