defmodule Macus.Live.Instance do
  @moduledoc """
  The instance observer's source (`Macus.Live.Source`) for the
  `instance:PROJECT:NAME` topics: one instance's processes, addresses and
  resource use. The key is `{project, name}`.

  ## Value

      %{"processes" => [process], "process_count" => count,
        "addresses" => [address], "resources" => resources,
        "booted_at" => unix_seconds | nil}

  A process is `%{"pid", "ppid", "name", "state", "args", "cwd",
  "started_at", "cpu_s", "rss"}`: `args` its arguments, `cwd` its working
  directory or `nil`, `started_at` Unix seconds, `cpu_s` the CPU seconds it
  has used and `rss` its resident memory in bytes. At most 4,096 are
  listed, by pid; `process_count` counts them all. An address is
  `%{"family" => "inet", "address"}` or `%{"family" => "inet6", "address",
  "prefix", "interface"}`, global addresses only. `resources` is
  `%{"cpus", "cpu_percent", "memory_total", "memory_available"}`,
  `cpu_percent` being the instance's use since the previous snapshot (`nil`
  for the first) and memory in bytes, each `nil` when unknown.

  ## Reading

  While the instance is running and Incus is open to clients, the source
  holds **one** non-interactive exec of the fixed script in
  `Macus.Live.Instance.Snapshot`, which writes a snapshot every 2 s. The
  observer pushes a snapshot only when it differs from the last. The
  project and name reach Incus only as path segments of the exec request,
  never in the script.

  ## Availability

  The source follows the `instances` observer (`Macus.Live.Instances`) by
  subscribing to it. That observer follows `incus_access` and lists every
  instance, so the topic is:

    * `unavailable` with the instances topic's reason (`incus_closed` while
      Incus is closed to clients) whenever that topic is, with the exec
      ended and not restarted until it lists again;
    * `unavailable` with `not_found` when the instance is not in the list,
      and `not_running` when it is not running;
    * `unavailable` with `no_shell` when the image has no `sh`, until the
      instance stops or Incus closes;
    * failed with `agent_unavailable` (backed off from) when a virtual
      machine's Incus agent does not answer, and with `snapshot_too_large`
      or `snapshot_malformed` when the output is not a snapshot.

  The daemon ends open client streams as it closes access, so the exec can
  end, or be refused, just before the instances topic reports the closure.
  That is first taken as Incus closing (`incus_closed` at once); if the
  instance is still running after the settle delay (default 1 s) the source
  starts the exec again, and a second failure is a source failure
  (`exec_ended`).

  When the source stops, the exec is signalled to end and its channels are
  closed; the reader ends by itself if the observer exits without stopping
  it.

  The exec's streams have a lifetime (default one hour). Before it ends
  (`Macus.Live.renew_at/2`: 60 s, or half a shorter lifetime, measured from
  before the exec opens) the reader signals that exec to end and the source
  starts the next one, keeping the last snapshot current meanwhile: a
  planned renewal is not reported as an outage. The margin is how late a
  stalled reader can be and still signal the exec, since only the control
  channel can, and it ends with the lifetime.

  Configuration: `config :macus, Macus.Live.Instance, settle_ms: 1_000,
  stream_ms: 3_600_000`.
  """

  @behaviour Macus.Live.Source

  alias Macus.Live
  alias Macus.Live.Instance.Snapshot
  alias Macus.Live.Subscription
  alias Opsmaru.Incus
  alias Opsmaru.Incus.{Error, Session}

  require Logger

  @principal "macus-live-instance"
  @settle_ms 1_000
  @stream_ms 3_600_000
  @closed "incus_closed"
  @poll_ms 1_000

  @doc "The most instances watched at once."
  def max_watched, do: 8

  @impl true
  def topic({project, name}), do: "instance:#{project}:#{name}"

  @doc """
  The key a topic names: `"instance:PROJECT:NAME"` with each name 1 to 255
  bytes of printable ASCII other than `/`, and no `:` in the instance name.
  """
  @spec key(String.t()) :: {:ok, {String.t(), String.t()}} | :error
  def key("instance:" <> rest) do
    case :binary.matches(rest, ":") do
      [] ->
        :error

      matches ->
        {at, 1} = List.last(matches)
        project = binary_part(rest, 0, at)
        name = binary_part(rest, at + 1, byte_size(rest) - at - 1)
        if name?(project) and name?(name), do: {:ok, {project, name}}, else: :error
    end
  end

  def key(_topic), do: :error

  defp name?(name),
    do: byte_size(name) in 1..255 and String.match?(name, ~r{\A[\x21-\x2e\x30-\x7e]+\z})

  @impl true
  def init({_project, _name} = key, _opts) do
    env = Application.get_env(:macus, __MODULE__, [])

    case Live.subscribe(Macus.Live.Instances, :instances, subscriber: "observer " <> topic(key)) do
      {:ok, instances} ->
        state = %{
          key: key,
          instances: instances,
          instance: nil,
          reader: nil,
          ended: nil,
          cpu: nil,
          settle: nil,
          suspect: false,
          settle_ms: Keyword.get(env, :settle_ms, @settle_ms),
          stream_ms: Keyword.get(env, :stream_ms, @stream_ms)
        }

        case follow(state, instances.current) do
          {:noreply, state} -> {:ok, state}
          result -> result
        end

      {:error, _} ->
        {:error, "instances_unavailable"}
    end
  end

  @impl true
  def handle_info({Live, _, _, _, _} = message, state) do
    case Subscription.accept(state.instances, message) do
      {:ok, instances, entry} -> follow(%{state | instances: instances}, entry)
      :ignore -> {:noreply, state}
    end
  end

  def handle_info({__MODULE__, tag, :snapshot, raw}, %{reader: %{tag: tag}} = state) do
    {value, cpu} = value(raw, state.cpu)
    {:value, value, %{state | cpu: cpu, suspect: false}}
  end

  def handle_info({__MODULE__, :settle}, state) do
    state = %{state | settle: nil}

    if running?(state) and state.reader == nil and state.ended == nil,
      do: {:noreply, start_reader(state)},
      else: {:noreply, state}
  end

  # The exec reached its stream lifetime: the next one starts at once and
  # the last snapshot stays current, as do the CPU counters.
  def handle_info({:DOWN, ref, :process, _, {:shutdown, :renew}}, %{reader: %{ref: ref}} = state),
    do: {:noreply, start_reader(%{state | reader: nil})}

  def handle_info({:DOWN, ref, :process, _, reason}, %{reader: %{ref: ref}} = state) do
    state = %{state | reader: nil, cpu: nil}

    case reason do
      {:shutdown, :no_shell} -> {:unavailable, "no_shell", %{state | ended: "no_shell"}}
      {:shutdown, :agent} -> {:error, "agent_unavailable", state}
      {:shutdown, :too_large} -> {:error, "snapshot_too_large", state}
      {:shutdown, :malformed} -> {:error, "snapshot_malformed", state}
      _ -> broken(state)
    end
  end

  def handle_info({:DOWN, _, :process, _, _} = message, state) do
    if Subscription.down?(state.instances, message) do
      # The instances observer exited: what it held is not current. Follow
      # its replacement from what that holds now.
      case Live.resubscribe(state.instances) do
        {:ok, instances} ->
          state = stop(%{state | instances: instances, instance: nil, ended: nil})

          case follow(state, instances.current) do
            {:noreply, state} -> {:unavailable, "observer_restarted", state}
            result -> result
          end

        {:error, _} ->
          {:error, "instances_unavailable", state}
      end
    else
      {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(state) do
    state = stop(state)
    Live.unsubscribe(state.instances)
    :ok
  end

  # Availability from the instances topic.

  defp follow(state, :pending), do: {:noreply, state}

  defp follow(state, {:unavailable, reason}) do
    {:unavailable, reason, stop(%{state | instance: nil, ended: nil, suspect: false})}
  end

  defp follow(state, {:value, instances}) do
    case Map.get(instances, state.key) do
      nil ->
        {:unavailable, "not_found", stop(%{state | instance: nil, ended: nil, suspect: false})}

      %{"status" => "Running"} = instance ->
        # A change elsewhere in the list leaves a running exec alone.
        state = %{state | instance: instance}

        if state.reader == nil and state.ended == nil and state.settle == nil,
          do: {:noreply, start_reader(state)},
          else: {:noreply, state}

      instance ->
        state = stop(%{state | instance: instance, ended: nil, suspect: false})
        {:unavailable, "not_running", state}
    end
  end

  defp running?(%{instance: %{"status" => "Running"}}), do: true
  defp running?(_state), do: false

  # An exec that ended or was refused: first taken as Incus closing, then,
  # if the instance is still running after the settle delay and it happens
  # again, as a failure.
  defp broken(%{suspect: true} = state), do: {:error, "exec_ended", stop(state)}

  defp broken(state) do
    state = stop(state)
    timer = Process.send_after(self(), {__MODULE__, :settle}, state.settle_ms)
    {:unavailable, @closed, %{state | suspect: true, settle: timer}}
  end

  defp stop(state) do
    if state.reader do
      Process.demonitor(state.reader.ref, [:flush])
      # Asked to end its exec; killed if it has not within 2 s.
      send(state.reader.pid, {__MODULE__, :stop})
      :timer.kill_after(2_000, state.reader.pid)
    end

    if state.settle, do: Process.cancel_timer(state.settle)
    %{state | reader: nil, settle: nil, cpu: nil}
  end

  # The value from a parsed snapshot and the CPU counters it carried.
  defp value(raw, previous) do
    percent =
      case {previous, raw.cpu} do
        {{busy0, total0}, {busy, total}} when total > total0 and busy >= busy0 ->
          Float.round((busy - busy0) * 100 / (total - total0), 1)

        _ ->
          nil
      end

    value = %{
      "processes" => raw.processes,
      "process_count" => raw.process_count,
      "addresses" => raw.addresses,
      "booted_at" => raw.booted_at,
      "resources" => %{
        "cpus" => if(raw.cpus > 0, do: raw.cpus),
        "cpu_percent" => percent,
        "memory_total" => raw.memory["total"],
        "memory_available" => raw.memory["available"]
      }
    }

    {value, raw.cpu}
  end

  # The reader: one exec of the fixed script and the snapshots it writes.

  defp start_reader(state) do
    observer = self()
    tag = make_ref()
    key = state.key
    type = state.instance["type"]
    stream_ms = state.stream_ms

    {:ok, pid} =
      Task.Supervisor.start_child(Macus.Live.Tasks, fn ->
        read(observer, tag, key, type, stream_ms)
      end)

    %{state | reader: %{pid: pid, ref: Process.monitor(pid), tag: tag}}
  end

  @doc false
  def exec_body do
    %{
      "command" => ["sh", "-c", Snapshot.script()],
      "environment" => %{"LC_ALL" => "C"},
      "interactive" => false,
      "wait-for-websocket" => true
    }
  end

  @doc false
  def read(observer, tag, {project, name}, type, stream_ms) do
    # The reader is not linked to the observer: it ends itself, and with it
    # the exec, when the observer exits, even without `terminate`.
    watch = Process.monitor(observer)

    with {:ok, client} <- Live.incus_client(@principal, stream_timeout: stream_ms),
         # Measured from before the exec's channels open, the control channel
         # first: the renewal signals through it before its lifetime ends it.
         opened_at = now(),
         {:ok, session} <- Session.exec(Incus.project(client, project), name, exec_body()) do
      renew_at = Live.renew_at(opened_at, stream_ms)
      Session.close_input(session)

      output(session, %{
        observer: observer,
        watch: watch,
        tag: tag,
        buffer: "",
        seen: false,
        renew_at: renew_at
      })
    else
      {:error, %Error{http_status: status}}
      when is_integer(status) and type == "virtual-machine" ->
        exit({:shutdown, :agent})

      _ ->
        exit({:shutdown, :failed})
    end
  end

  defp output(session, reader) do
    watch = reader.watch

    receive do
      {__MODULE__, :stop} -> finish(session, :stopped)
      {:DOWN, ^watch, :process, _, _} -> finish(session, :stopped)
    after
      0 -> :ok
    end

    remaining = reader.renew_at - now()
    if remaining <= 0, do: finish(session, :renew)

    case Session.output(session, "1", min(remaining, @poll_ms)) do
      {:ok, {:binary, data}} ->
        snapshots(session, %{reader | buffer: reader.buffer <> data})

      {:error, %Error{kind: :deadline}} ->
        output(session, reader)

      _ended ->
        # Before any snapshot, an exit status of 126 or 127 means no `sh`.
        reason = if not reader.seen and no_shell?(session), do: :no_shell, else: :ended
        Session.close(session)
        exit({:shutdown, reason})
    end
  end

  defp snapshots(session, reader) do
    case Snapshot.frames(reader.buffer) do
      {:ok, bodies, rest} ->
        Enum.each(bodies, fn body ->
          case Snapshot.parse(body) do
            {:ok, raw} -> send(reader.observer, {__MODULE__, reader.tag, :snapshot, raw})
            {:error, reason} -> finish(session, reason)
          end
        end)

        output(session, %{reader | buffer: rest, seen: reader.seen or bodies != []})

      {:error, reason} ->
        finish(session, reason)
    end
  end

  defp finish(session, reason) do
    with {:error, %Error{kind: kind}} <- Session.signal(session, 9) do
      # Its control channel had ended: the exec may outlive its streams.
      Logger.warning("Live instance exec could not be signalled to end (#{kind})")
    end

    Session.close(session)
    exit({:shutdown, reason})
  end

  defp no_shell?(session, attempts \\ 5) do
    case Session.exit_status(session) do
      {:ok, status} ->
        status in [126, 127]

      {:error, %Error{kind: :operation_pending}} when attempts > 1 ->
        Process.sleep(100)
        no_shell?(session, attempts - 1)

      _ ->
        false
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
