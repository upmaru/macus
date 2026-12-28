defmodule Macus.TestSupport.ExOSChannels do
  @moduledoc """
  A fixture exOS gateway endpoint: Phoenix itself, on a private Unix socket.

  Like exOS it verifies the upgrade's assertion before Phoenix sees it, then
  every join and renewal, refuses an assertion it has seen, binds joins to the
  identity of the upgrade, replays events after the cursor of a join and
  closes a channel at its assertion's deadline. After a cut it refuses an
  activity cursor below it, and ends a joined activity topic that it overtook.

  The hub outlives the endpoint, so a test can stop and start the endpoint and
  publish while nothing is connected.
  """

  defmodule Hub do
    @moduledoc "What the fixture saw, its events and what it was told to refuse."
    use Agent

    def start_link(seed) do
      state = %{seed: seed, used: MapSet.new(), log: [], events: [], channels: %{}, refuse: []}
      state = Map.put(state, :cut, 0)
      Agent.start_link(fn -> state end, name: __MODULE__)
    end

    def seed, do: Agent.get(__MODULE__, & &1.seed)

    @doc "Every admitted or refused request in order: `{kind, claims or code}`."
    def log, do: Agent.get(__MODULE__, &Enum.reverse(&1.log))
    def record(entry), do: Agent.update(__MODULE__, &%{&1 | log: [entry | &1.log]})

    def claim(id) do
      Agent.get_and_update(__MODULE__, fn state ->
        if MapSet.member?(state.used, id),
          do: {{:error, "assertion_replayed"}, state},
          else: {:ok, %{state | used: MapSet.put(state.used, id)}}
      end)
    end

    @doc "Answers the next requests of `kind` with these errors, or not at all for `:silent`."
    def refuse(kind, errors),
      do: Agent.update(__MODULE__, &%{&1 | refuse: &1.refuse ++ for(e <- errors, do: {kind, e})})

    def refusal(kind) do
      Agent.get_and_update(__MODULE__, fn state ->
        case List.keytake(state.refuse, kind, 0) do
          {{^kind, error}, rest} -> {{:error, error}, %{state | refuse: rest}}
          nil -> {:ok, state}
        end
      end)
    end

    @doc "Registers a joined channel. Returns its position and the events after its cursor."
    def attach(topic, cursor) do
      pid = self()

      Agent.get_and_update(__MODULE__, fn state ->
        missed =
          for {^topic, event} <- state.events, cursor && event["sequence"] > cursor, do: event

        latest = for {_, %{"sequence" => sequence}} <- state.events, do: sequence
        position = cursor || Enum.max([state.cut | latest])
        {{position, missed}, put_in(state.channels[topic], pid)}
      end)
    end

    def cut, do: Agent.get(__MODULE__, & &1.cut)

    @doc "Removes the events up to `through`, and tells every joined channel."
    def prune(through) do
      pids =
        Agent.get_and_update(__MODULE__, fn state ->
          events = Enum.reject(state.events, fn {_, event} -> event["sequence"] <= through end)
          {Map.values(state.channels), %{state | cut: through, events: events}}
        end)

      for pid <- pids, do: send(pid, {:cut, through})
      :ok
    end

    def channel(topic), do: Agent.get(__MODULE__, & &1.channels[topic])

    @doc "Commits an event, and pushes it if the topic is joined."
    def publish(topic, sequence) do
      event = %{"sequence" => sequence, "stage" => "running"}
      Agent.update(__MODULE__, &%{&1 | events: &1.events ++ [{topic, event}]})
      pid = channel(topic)
      if pid, do: send(pid, {:push, "execution", event})
      :ok
    end
  end

  defmodule Channel do
    @moduledoc false
    use Phoenix.Channel, log_join: false, log_handle_in: false

    alias Macus.TestSupport.ExOSChannels
    alias Macus.TestSupport.ExOSChannels.Hub

    @impl true
    def join(topic, params, socket) do
      socket = assign(socket, :after, params["after"])

      with {:ok, claims} <- ExOSChannels.admit_join(:join, topic, params, socket),
           :ok <- continuous(topic, params["after"], Hub.cut()) do
        {position, missed} = Hub.attach(topic, params["after"])
        for event <- missed, do: send(self(), {:push, "execution", event})
        {:ok, socket |> assign(:position, position) |> expire(claims)}
      end
    end

    defp continuous("activity:" <> _, cursor, cut) when is_integer(cursor) and cursor < cut,
      do: {:error, ExOSChannels.gap(cut)}

    defp continuous(_topic, _cursor, _cut), do: :ok

    @impl true
    def handle_in("renew", params, socket) do
      case ExOSChannels.admit_join(:renew, socket.topic, params, socket) do
        {:ok, claims} -> {:reply, :ok, expire(socket, claims)}
        error -> {:reply, error, socket}
      end
    end

    @impl true
    def handle_info({:push, event, payload}, socket) do
      push(socket, event, payload)
      {:noreply, assign(socket, :position, payload["sequence"] || socket.assigns.position)}
    end

    def handle_info({:cut, through}, %{topic: "activity:" <> _} = socket) do
      if socket.assigns.position < through do
        push(socket, "gap", ExOSChannels.gap(through))
        {:stop, :normal, socket}
      else
        {:noreply, socket}
      end
    end

    def handle_info({:cut, _through}, socket), do: {:noreply, socket}

    def handle_info({:timeout, timer, :expire}, %{assigns: %{timer: timer}} = socket),
      do: {:stop, :normal, socket}

    def handle_info({:timeout, _, :expire}, socket), do: {:noreply, socket}
    def handle_info(:stop, socket), do: {:stop, :normal, socket}

    @impl true
    def terminate(reason, socket) do
      Hub.record({:closed, %{"topic" => socket.topic, "reason" => inspect(reason)}})
    catch
      # The test and its hub have ended first.
      :exit, _ -> :ok
    end

    defp expire(socket, claims) do
      if old = socket.assigns[:timer], do: :erlang.cancel_timer(old)
      remaining = max(claims["deadline"] - System.os_time(:millisecond), 0)
      assign(socket, :timer, :erlang.start_timer(remaining, self(), :expire))
    end
  end

  defmodule Socket do
    @moduledoc false
    use Phoenix.Socket, log: false

    channel("activity:*", Macus.TestSupport.ExOSChannels.Channel)
    channel("workloads:*", Macus.TestSupport.ExOSChannels.Channel)

    @impl true
    def connect(%{upgrade: claims}, socket, _info), do: {:ok, assign(socket, :upgrade, claims)}

    @impl true
    def id(_socket), do: nil
  end

  defmodule Endpoint do
    @moduledoc false
    use Phoenix.Endpoint, otp_app: :macus

    alias Macus.TestSupport.ExOSChannels
    alias Macus.TestSupport.ExOSChannels.{Hub, Socket}

    socket("/socket", Socket, websocket: true, longpoll: false)

    @impl Plug
    def call(conn, opts) do
      Hub.record({:request, {conn.method, conn.request_path}})

      case ExOSChannels.admit_upgrade(conn) do
        {:ok, claims} ->
          conn = Plug.Conn.fetch_query_params(conn)
          super(%{conn | params: Map.put(conn.params, :upgrade, claims)}, opts)

        {:error, {status, code}} ->
          body = Jason.encode!(ExOSChannels.error(code))
          conn |> Plug.Conn.send_resp(status, body) |> Plug.Conn.halt()
      end
    end
  end

  alias Macus.TestSupport.ExOSVerifier

  @doc "Starts the endpoint on `path`. Stop it with `Supervisor.stop/1`."
  def start(path) do
    File.rm(path)

    Application.put_env(:macus, Endpoint,
      adapter: Phoenix.Endpoint.Cowboy2Adapter,
      # An assertion is larger than the 4 KiB Cowboy admits by default.
      http: [ip: {:local, path}, port: 0, protocol_options: [max_header_value_length: 20_480]],
      server: true,
      pubsub_server: Macus.PubSub,
      secret_key_base: String.duplicate("a", 64),
      drainer: false
    )

    {:ok, pid} = Endpoint.start_link(log_access_url: false)
    Process.unlink(pid)
    File.chmod!(path, 0o600)
    pid
  end

  def admit_upgrade(conn) do
    [host] = Plug.Conn.get_req_header(conn, "host")
    path = conn.request_path <> "?" <> conn.query_string
    request = %{method: conn.method, host: host, path: path, headers: conn.req_headers}

    with :ok <- Hub.refusal(:upgrade),
         {:ok, claims} <- admit(request),
         {:ok, ""} <- ExOSVerifier.body(Hub.seed(), claims, conn.req_headers, "", %{}) do
      Hub.record({:upgrade, claims})
      {:ok, claims}
    else
      {:error, {status, code}} when is_integer(status) -> {:error, {status, code}}
      {:error, code} -> {:error, {401, code(code)}}
    end
  end

  def admit_join(kind, topic, params, socket) do
    cursor = Map.get(params, "after", socket.assigns.after)
    path = "/" <> topic <> if(cursor, do: "?after=#{cursor}", else: "")
    headers = [{"exos-assertion", params["assertion"]}]
    upgrade = socket.assigns.upgrade

    with :ok <- Hub.refusal(kind),
         {:ok, claims} <-
           admit(%{method: "JOIN", host: upgrade["host"], path: path, headers: headers}),
         {:ok, ""} <- ExOSVerifier.body(Hub.seed(), claims, [], "", %{}),
         nil <-
           Enum.find(~w(gateway principal target generation), &(claims[&1] != upgrade[&1])) do
      Hub.record({kind, claims})
      {:ok, claims}
    else
      {:error, :silent} -> Process.sleep(:infinity)
      {:error, code} -> {:error, error(code(code))}
      _field -> {:error, error("request_mismatch")}
    end
    |> tap(fn
      {:error, %{"error" => %{"code" => code}}} -> Hub.record({:refused, code})
      _ -> :ok
    end)
  end

  def error(code) do
    %{"error" => %{"code" => code, "message" => code, "retryable" => code == "keys_unavailable"}}
  end

  @doc "exOS's error for a cursor below its last removed sequence."
  def gap(through) do
    message = "entries after the cursor were removed"
    error = %{"code" => "activity_gap", "message" => message, "retryable" => false}
    %{"error" => Map.put(error, "pruned_through", through)}
  end

  defp admit(request) do
    with {:ok, claims} <-
           ExOSVerifier.admit(Hub.seed(), request, System.os_time(:millisecond)),
         :ok <- Hub.claim(claims["id"]),
         do: {:ok, claims}
  end

  defp code({code, _detail}), do: code
  defp code(code), do: code
end
