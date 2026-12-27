defmodule Macus.ExOS.Channels do
  @moduledoc """
  Live topics from exOS: a small Phoenix Channels V2 client over the daemon's
  private `exos.sock`.

  One process owns one socket and its joins for one principal, because exOS
  admits a join only for the identity that opened the socket. It connects when
  the first topic is asked for and disconnects after the last is left. Nothing
  in the application starts one yet.

  ## What a subscriber receives

  `subscribe/3` answers at once. Everything else arrives as
  `{:exos_channel, server, topic, event}`:

    * `{:joined, cursor}` after the first join and after every rejoin. The
      cursor is the last sequence delivered, from which exOS resumes, so
      nothing is missed. With `nil` the topic starts at the present: whatever
      happened while it was not joined is unknown and must be read again;
    * `{:event, name, payload}` for each push, in order. An event with a
      `sequence` that was already delivered is dropped;
    * `{:interrupted, reason}` when the topic, the socket or an attempt to get
      them failed. What was delivered is no longer current. The client tries
      again by itself;
    * `{:gap, through}` when exOS removed journal entries that this topic may
      have missed. Everything derived from its earlier events must be
      discarded. See "After a gap";
    * `{:refused, code}` when exOS refused the socket or the topic. The topic
      is gone and is not tried again until someone subscribes.

  Subscribers of one topic share its join. A subscriber that exits leaves. One
  that must outlive this process monitors it and subscribes to the next.

  ## After a gap

  exOS answers `activity_gap` with `pruned_through`, the last sequence it
  removed, either to a join or as a `gap` push before it closes the topic. The
  client then joins again after that sequence, with a new assertion and the
  usual delay, and `{:joined, through}` follows. exOS replays every execution
  it still holds from its start. One that the replay does not contain had ended
  and was removed. Its outcome cannot be read here, and nothing may be
  submitted again because of it. Another gap starts this over.

  A gap that names no later sequence than the last one delivered cannot be
  recovered from, and ends the topic as `{:refused, "activity_gap"}`.

  ## Assertions

  The upgrade and each join carry their own signed assertion. exOS closes a
  channel at its assertion's deadline, so each is renewed at half its
  lifetime. This process keeps renewing for as long as it runs. Whoever starts
  it must stop it when the caller's access to Macus ends.

  ## Timing

  `:timing` overrides, in milliseconds: `:heartbeat`, `:backoff` (doubled up
  to `:backoff_cap`, and started over once a connection or join has lasted
  that long), `:timeout` for the upgrade and each reply, and `:lifetime` of a
  join's assertion.
  """

  use GenServer

  alias Macus.ExOS.{Client, Error}

  @timing %{
    heartbeat: 30_000,
    backoff: 1_000,
    backoff_cap: 30_000,
    timeout: 10_000,
    lifetime: 240_000
  }
  @path "/socket/websocket?vsn=2.0.0"
  @upgrade [{"upgrade", "websocket"}]
  @socket_events [:tcp, :tcp_closed, :tcp_error]
  @topic ~r/\A[A-Za-z0-9._:\/-]{1,256}\z/
  @max_cursor 9_007_199_254_740_991
  # Bytes received without completing a frame, and of a refusal's body.
  @frame_limit 1_048_576
  # A new assertion can cure these, for instance after the Mac has slept.
  @stale ~w(assertion_expired assertion_not_yet_valid)

  @type event ::
          {:joined, non_neg_integer() | nil}
          | {:event, String.t(), map()}
          | {:interrupted, atom()}
          | {:gap, pos_integer()}
          | {:refused, String.t()}

  @doc """
  Starts a client. Options: `:client` (`Macus.ExOS.Client`), `:caller` (the
  `t:Macus.ExOS.Client.caller/0` without its scopes), and optionally `:timing`
  and `:name`.
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc """
  Subscribes the calling process. Options: `:scopes` and `:api_version` to
  sign for the topic, and `:after`, the cursor to resume from. A topic that is
  already held keeps its join: other scopes, or a cursor, give
  `{:error, :conflict}`.
  """
  @spec subscribe(GenServer.server(), String.t(), keyword()) ::
          :ok | {:error, :invalid_topic | :conflict}
  def subscribe(server, topic, opts) do
    claims = %{scopes: Keyword.fetch!(opts, :scopes)}
    version = opts[:api_version]
    claims = if version, do: Map.put(claims, :api_version, version), else: claims
    GenServer.call(server, {:subscribe, topic, claims, opts[:after]})
  end

  @doc "Unsubscribes the calling process. No event of the topic follows."
  @spec unsubscribe(GenServer.server(), String.t()) :: :ok
  def unsubscribe(server, topic) do
    pid = GenServer.whereis(server)
    :ok = GenServer.call(server, {:unsubscribe, topic})
    flush(pid, topic)
  end

  defp flush(pid, topic) do
    receive do
      {:exos_channel, ^pid, ^topic, _event} -> flush(pid, topic)
    after
      0 -> :ok
    end
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       client: Keyword.fetch!(opts, :client),
       caller: Keyword.fetch!(opts, :caller),
       timing: Map.merge(@timing, Map.new(Keyword.get(opts, :timing, []))),
       # nil, :retrying or the connection
       link: nil,
       timer: nil,
       delay: nil,
       topics: %{},
       pending: %{},
       last_ref: 0
     }}
  end

  # Frames, assertions and workload data stay out of crash reports.
  @impl true
  def format_status(status) do
    status
    |> Map.replace(:state, :redacted)
    |> Map.replace(:message, :redacted)
    |> Map.replace(:log, [])
    |> Map.replace(:reason, :redacted)
  end

  @impl true
  def handle_call({:subscribe, name, claims, cursor}, {pid, _}, state) do
    valid? = is_binary(name) and name =~ @topic and (is_nil(cursor) or cursor in 0..@max_cursor)

    case state.topics do
      _ when not valid? ->
        {:reply, {:error, :invalid_topic}, state}

      %{^name => %{claims: ^claims} = topic} when is_nil(cursor) ->
        if topic.status in [:joined, :renewing], do: tell(pid, name, {:joined, topic.cursor})
        {:reply, :ok, put_topic(state, name, add(topic, pid))}

      %{^name => _} ->
        {:reply, {:error, :conflict}, state}

      _ ->
        topic = %{
          claims: claims,
          cursor: cursor,
          joined_after: nil,
          # :idle, :joining, :joined, :renewing or :waiting
          status: :idle,
          join_ref: nil,
          timer: nil,
          delay: nil,
          since: nil,
          subscribers: %{}
        }

        {:reply, :ok, put_topic(state, name, add(topic, pid)), {:continue, {:join, name}}}
    end
  end

  def handle_call({:unsubscribe, name}, {pid, _}, state),
    do: {:reply, :ok, drop(state, name, pid)}

  @impl true
  def handle_continue({:join, _name}, %{link: nil} = state), do: {:noreply, connect(state)}
  def handle_continue({:join, name}, state), do: {:noreply, join(state, name)}

  @impl true
  def handle_info({:timeout, timer, :link}, %{timer: timer} = state) do
    {:noreply,
     case state.link do
       :retrying -> connect(%{state | link: nil})
       %{websocket: nil} -> lost(state, :timeout)
       %{beat: ref} when ref != nil -> lost(state, :timeout)
       _ -> beat(state)
     end}
  end

  def handle_info({:timeout, timer, {:topic, name}}, state) do
    {:noreply,
     case state.topics do
       %{^name => %{timer: ^timer, status: :waiting}} -> join(state, name)
       %{^name => %{timer: ^timer, status: :joined}} -> renew(state, name)
       %{^name => %{timer: ^timer}} -> state |> leave(name) |> interrupt(name, :timeout)
       _ -> state
     end}
  end

  def handle_info({:DOWN, _monitor, :process, pid, _reason}, state) do
    {:noreply, Enum.reduce(Map.keys(state.topics), state, &drop(&2, &1, pid))}
  end

  def handle_info(message, %{link: %{conn: conn}} = state)
      when elem(message, 0) in @socket_events do
    if elem(message, 1) == Mint.HTTP.get_socket(conn),
      do: {:noreply, received(state, message)},
      else: {:noreply, state}
  end

  # A cancelled timer or a closed socket may already have sent its message.
  def handle_info(_message, state), do: {:noreply, state}

  ## Subscribers

  defp add(topic, pid) do
    if is_map_key(topic.subscribers, pid),
      do: topic,
      else: put_in(topic.subscribers[pid], Process.monitor(pid))
  end

  defp drop(state, name, pid) do
    case state.topics do
      %{^name => %{subscribers: %{^pid => monitor} = subscribers} = topic} ->
        Process.demonitor(monitor, [:flush])
        subscribers = Map.delete(subscribers, pid)

        if subscribers == %{},
          do: state |> leave(name) |> forget(name) |> idle(),
          else: put_topic(state, name, %{topic | subscribers: subscribers})

      _ ->
        state
    end
  end

  defp idle(%{topics: topics} = state) when topics == %{} do
    state = send_frame(state, {:close, 1000, ""})
    close(state)
  end

  defp idle(state), do: state

  defp tell(pid, name, event), do: send(pid, {:exos_channel, self(), name, event})

  defp publish(state, name, event) do
    for {pid, _} <- state.topics[name].subscribers, do: tell(pid, name, event)
    state
  end

  ## The connection

  defp connect(state) do
    deadline = now() + state.timing.timeout
    host = Client.host(state.client, :core)
    request = %{host: host, method: "GET", path: @path, headers: @upgrade, body: ""}
    caller = Map.put(state.caller, :scopes, [])

    with {:ok, conn} <- Client.dial(state.client, host, deadline),
         {:ok, headers, nil} <- signed(conn, state.client, caller, request, deadline),
         # Mint adds the signed upgrade header itself.
         {:ok, conn, ref} <- Mint.WebSocket.upgrade(:ws, conn, @path, headers -- @upgrade) do
      link = %{
        conn: conn,
        ref: ref,
        websocket: nil,
        status: nil,
        headers: [],
        data: "",
        unread: 0,
        beat: nil,
        since: nil
      }

      timer(%{state | link: link}, state.timing.timeout)
    else
      {:error, %Error{code: :invalid_request}} ->
        refuse_all(state, "invalid_request")

      {:error, %Error{code: code}} ->
        lost(state, code)

      {:error, conn, _error} ->
        Mint.HTTP.close(conn)
        lost(state, :exos_unavailable)
    end
  end

  defp signed(conn, client, caller, request, deadline) do
    with {:error, _} = error <- Client.sign(client, caller, request, deadline) do
      Mint.HTTP.close(conn)
      error
    end
  end

  defp received(%{link: link} = state, message) do
    case Mint.WebSocket.stream(link.conn, message) do
      {:ok, conn, responses} ->
        respond(put_in(state.link.conn, conn), responses)

      {:error, conn, _error, responses} ->
        put_in(state.link.conn, conn) |> respond(responses) |> lost(:exos_unavailable)
    end
  end

  # A response may end the connection. What follows it is then dropped.
  defp respond(%{link: %{}} = state, [response | rest]),
    do: state |> response(response) |> respond(rest)

  defp respond(state, _responses), do: state

  defp response(state, {:status, _ref, status}), do: put_in(state.link.status, status)
  defp response(state, {:headers, _ref, headers}), do: put_in(state.link.headers, headers)

  defp response(%{link: %{websocket: nil} = link} = state, {:data, _ref, data}) do
    if byte_size(link.data) + byte_size(data) <= @frame_limit,
      do: put_in(state.link.data, link.data <> data),
      else: lost(state, :invalid_response)
  end

  defp response(state, {:data, _ref, data}), do: decode(state, data)

  defp response(%{link: %{websocket: nil, status: 101} = link} = state, {:done, _ref}) do
    case Mint.WebSocket.new(link.conn, link.ref, 101, link.headers) do
      {:ok, conn, websocket} ->
        opened = %{link | conn: conn, websocket: websocket, data: "", since: now()}
        state = timer(%{state | link: opened}, state.timing.heartbeat)
        state = Enum.reduce(Enum.sort(Map.keys(state.topics)), state, &join(&2, &1))
        decode(state, link.data)

      {:error, _conn, _error} ->
        lost(state, :invalid_response)
    end
  end

  defp response(%{link: %{websocket: nil, status: status} = link} = state, {:done, _ref}) do
    case refusal(link.data) do
      {code, _} when status in 400..499 and code not in @stale -> refuse_all(state, code)
      _ when status in 200..399 -> lost(state, :invalid_response)
      _ -> lost(state, :exos_unavailable)
    end
  end

  defp response(state, {:done, _ref}), do: lost(state, :closed)
  defp response(state, _other), do: lost(state, :invalid_response)

  defp decode(%{link: %{} = link} = state, data) when data != "" do
    case Mint.WebSocket.decode(link.websocket, data) do
      {:ok, websocket, []} when link.unread + byte_size(data) <= @frame_limit ->
        %{state | link: %{link | websocket: websocket, unread: link.unread + byte_size(data)}}

      {:ok, websocket, [_ | _] = frames} ->
        frames(%{state | link: %{link | websocket: websocket, unread: 0}}, frames)

      _ ->
        lost(state, :invalid_response)
    end
  end

  defp decode(state, _data), do: state

  defp frames(%{link: %{}} = state, [frame | rest]), do: state |> frame(frame) |> frames(rest)
  defp frames(state, _frames), do: state

  defp frame(state, {:text, text}) do
    case Jason.decode(text) do
      {:ok, [join_ref, ref, name, event, payload]}
      when (is_nil(join_ref) or is_binary(join_ref)) and (is_nil(ref) or is_binary(ref)) and
             is_binary(name) and is_binary(event) and is_map(payload) ->
        message(state, join_ref, ref, name, event, payload)

      _ ->
        lost(state, :invalid_response)
    end
  end

  defp frame(state, {:ping, data}), do: send_frame(state, {:pong, data})
  defp frame(state, {:pong, _data}), do: state
  defp frame(state, {:close, _code, _reason}), do: lost(state, :closed)
  defp frame(state, _other), do: lost(state, :invalid_response)

  defp beat(state) do
    {state, ref} = push(state, nil, "phoenix", "heartbeat", %{}, :heartbeat)

    case state.link do
      %{} -> timer(put_in(state.link.beat, ref), state.timing.heartbeat)
      _ -> state
    end
  end

  # Every topic is lost with the connection. Closing an already lost one does nothing.
  defp lost(%{link: :retrying} = state, _reason), do: state

  defp lost(state, reason) do
    since = if is_map(state.link), do: state.link.since
    state = close(state)

    if state.topics == %{} do
      state
    else
      delay = backoff(state.timing, state.delay, since)

      state.topics
      |> Map.keys()
      |> Enum.reduce(state, fn name, state ->
        state
        |> set_topic(name, status: :idle, join_ref: nil, since: nil)
        |> interrupted(name, reason)
      end)
      |> Map.merge(%{link: :retrying, delay: delay})
      |> timer(delay)
    end
  end

  defp interrupted(state, name, reason), do: publish(state, name, {:interrupted, reason})

  defp close(state) do
    if is_map(state.link), do: Mint.HTTP.close(state.link.conn)
    cancel(state.timer)
    %{state | link: nil, timer: nil, pending: %{}}
  end

  defp refuse_all(state, code) do
    state = close(state)
    Enum.reduce(Map.keys(state.topics), state, &refuse(&2, &1, code))
  end

  ## Topics

  # Joined only on an open socket; opening one joins every topic.
  defp join(%{link: %{websocket: websocket}} = state, name) when websocket != nil do
    topic = state.topics[name]

    case assertion(state, name, topic, topic.cursor) do
      {:ok, payload} ->
        ref = Integer.to_string(state.last_ref + 1)

        {state, ^ref} =
          state
          |> set_topic(name, status: :joining, join_ref: ref, joined_after: topic.cursor)
          |> push(ref, name, "phx_join", payload, {:join, name, ref})

        await(state, name, state.timing.timeout)

      {:error, code} ->
        unsigned(state, name, code)
    end
  end

  defp join(state, _name), do: state

  defp renew(state, name) do
    topic = state.topics[name]

    case assertion(state, name, topic, topic.joined_after) do
      {:ok, payload} ->
        {state, _ref} =
          state
          |> set_topic(name, status: :renewing)
          |> push(topic.join_ref, name, "renew", payload, {:renew, name, topic.join_ref})

        await(state, name, state.timing.timeout)

      {:error, code} ->
        state |> leave(name) |> unsigned(name, code)
    end
  end

  defp unsigned(state, name, :invalid_request),
    do: state |> refuse(name, "invalid_request") |> idle()

  defp unsigned(state, name, code), do: interrupt(state, name, code)

  # Sending may have lost the connection, and every topic's timer with it.
  defp await(%{link: %{}} = state, name, ms), do: topic_timer(state, name, ms)
  defp await(state, _name, _ms), do: state

  # exOS binds a renewal to the cursor of the join, not to the latest one.
  defp assertion(state, name, topic, cursor) do
    path = "/" <> name <> if(cursor, do: "?after=#{cursor}", else: "")
    host = Client.host(state.client, :core)
    request = %{host: host, method: "JOIN", path: path, headers: [], body: ""}
    caller = Map.merge(state.caller, topic.claims)

    case Client.sign(state.client, caller, request, now() + state.timing.lifetime) do
      {:ok, headers, nil} ->
        {_, assertion} = List.keyfind(headers, "exos-assertion", 0)
        payload = %{"assertion" => assertion}
        {:ok, if(cursor, do: Map.put(payload, "after", cursor), else: payload)}

      {:error, %Error{code: code}} ->
        {:error, code}
    end
  end

  defp message(state, join_ref, ref, _name, "phx_reply", payload) when is_binary(ref) do
    {waiting, pending} = Map.pop(state.pending, ref)
    state = %{state | pending: pending}

    case waiting do
      :heartbeat -> put_in(state.link.beat, nil)
      {kind, name, ^join_ref} -> reply(state, kind, name, state.topics[name], join_ref, payload)
      # The answer to a leave, or to something no longer waited for.
      _ -> state
    end
  end

  defp message(state, join_ref, _ref, name, event, payload) do
    case state.topics do
      %{^name => %{join_ref: ^join_ref}} when event in ["phx_error", "phx_close"] ->
        interrupt(state, name, :closed)

      %{^name => %{join_ref: current, status: status} = topic}
      when join_ref in [nil, current] and status in [:joined, :renewing] ->
        deliver(state, name, topic, event, payload)

      # A frame of an earlier join, or of a topic already left.
      _ ->
        state
    end
  end

  defp reply(state, kind, name, %{join_ref: join_ref} = topic, join_ref, payload) do
    case {kind, payload} do
      {:join, %{"status" => "ok"}} ->
        state
        |> set_topic(name, status: :joined, since: now())
        |> topic_timer(name, div(state.timing.lifetime, 2))
        |> publish(name, {:joined, topic.cursor})

      {:renew, %{"status" => "ok"}} ->
        state
        |> set_topic(name, status: :joined)
        |> topic_timer(name, div(state.timing.lifetime, 2))

      # A refused renewal leaves the channel to its deadline. A new join
      # decides whether the topic is still allowed.
      {:renew, _} ->
        state |> leave(name) |> interrupt(name, :closed)

      {:join, %{"response" => response}} ->
        case refusal(response) do
          {code, retryable} when retryable or code in @stale ->
            interrupt(state, name, :exos_unavailable)

          {"activity_gap", _} ->
            gap(state, name, topic, response)

          {code, _} ->
            state |> refuse(name, code) |> idle()
        end

      _ ->
        lost(state, :invalid_response)
    end
  end

  defp reply(state, _kind, _name, _topic, _join_ref, _payload), do: state

  # exOS closes the channel itself after this push.
  defp deliver(state, name, topic, "gap", %{"error" => %{"code" => "activity_gap"}} = payload),
    do: gap(state, name, topic, payload)

  defp deliver(state, name, topic, event, %{"sequence" => sequence} = payload)
       when is_integer(sequence) do
    if topic.cursor == nil or sequence > topic.cursor do
      state |> set_topic(name, cursor: sequence) |> publish(name, {:event, event, payload})
    else
      state
    end
  end

  defp deliver(state, name, _topic, event, payload),
    do: publish(state, name, {:event, event, payload})

  # The cursor moves with the gap, so every later join starts after it, also
  # one on a new connection. It only moves forward, so nothing is replayed twice
  # and exOS cannot be asked for the same position again.
  defp gap(state, name, %{cursor: cursor}, %{"error" => %{"pruned_through" => through}})
       when through in 1..@max_cursor and (cursor == nil or through > cursor) do
    state |> set_topic(name, cursor: through) |> wait(name) |> publish(name, {:gap, through})
  end

  defp gap(state, name, _topic, _payload), do: state |> refuse(name, "activity_gap") |> idle()

  # The topic was lost while the connection stays. A failed leave may have
  # ended that too, which has already told everyone.
  defp interrupt(%{link: %{}} = state, name, reason),
    do: state |> wait(name) |> interrupted(name, reason)

  defp interrupt(state, _name, _reason), do: state

  # Joins the topic again after its delay.
  defp wait(state, name) do
    topic = state.topics[name]
    delay = backoff(state.timing, topic.delay, topic.since)

    state
    |> set_topic(name, status: :waiting, join_ref: nil, since: nil, delay: delay)
    |> topic_timer(name, delay)
  end

  defp leave(state, name) do
    case state.topics[name] do
      %{join_ref: nil} ->
        state

      %{join_ref: join_ref} ->
        {state, _ref} = push(state, join_ref, name, "phx_leave", %{}, nil)
        state
    end
  end

  defp refuse(state, name, code), do: state |> publish(name, {:refused, code}) |> forget(name)

  defp forget(state, name) do
    {topic, topics} = Map.pop(state.topics, name)
    cancel(topic.timer)
    for {_pid, monitor} <- topic.subscribers, do: Process.demonitor(monitor, [:flush])
    abandon(%{state | topics: topics}, name)
  end

  # `{code, retryable}` of exOS's typed error, given as JSON or decoded.
  defp refusal(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, body} -> refusal(body)
      _ -> {"refused", false}
    end
  end

  defp refusal(%{"error" => %{"code" => code} = error}) when is_binary(code) do
    code = if code =~ ~r/\A[a-z_]{1,64}\z/, do: code, else: "refused"
    {code, error["retryable"] == true}
  end

  defp refusal(_other), do: {"refused", false}

  ## Frames, timers and state

  defp push(state, join_ref, name, event, payload, waiting) do
    ref = Integer.to_string(state.last_ref + 1)
    pending = if waiting, do: Map.put(state.pending, ref, waiting), else: state.pending
    state = %{state | last_ref: state.last_ref + 1, pending: pending}
    {send_frame(state, {:text, Jason.encode!([join_ref, ref, name, event, payload])}), ref}
  end

  defp send_frame(%{link: %{websocket: websocket} = link} = state, frame) when websocket != nil do
    with {:ok, websocket, data} <- Mint.WebSocket.encode(websocket, frame),
         {:ok, conn} <- Mint.WebSocket.stream_request_body(link.conn, link.ref, data) do
      %{state | link: %{link | conn: conn, websocket: websocket}}
    else
      {:error, _, _} -> lost(state, :exos_unavailable)
    end
  end

  defp send_frame(state, _frame), do: state

  defp put_topic(state, name, topic), do: put_in(state.topics[name], topic)

  # Every change of a topic's status ends the wait that belonged to the old one.
  defp set_topic(state, name, changes) do
    topic = state.topics[name]
    changes = Map.new(changes)

    if is_map_key(changes, :status) do
      cancel(topic.timer)

      state
      |> abandon(name)
      |> put_topic(name, topic |> Map.merge(changes) |> Map.put(:timer, nil))
    else
      put_topic(state, name, Map.merge(topic, changes))
    end
  end

  # A late answer to an abandoned request is ignored.
  defp abandon(state, name),
    do: %{state | pending: Map.reject(state.pending, &match?({_, {_, ^name, _}}, &1))}

  defp topic_timer(state, name, ms) do
    cancel(state.topics[name].timer)
    put_in(state.topics[name].timer, :erlang.start_timer(ms, self(), {:topic, name}))
  end

  defp timer(state, ms) do
    cancel(state.timer)
    %{state | timer: :erlang.start_timer(ms, self(), :link)}
  end

  defp cancel(nil), do: :ok
  defp cancel(timer), do: :erlang.cancel_timer(timer)

  defp backoff(timing, delay, since) do
    lasted? = since != nil and now() - since >= timing.backoff_cap
    if delay == nil or lasted?, do: timing.backoff, else: min(delay * 2, timing.backoff_cap)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
