defmodule Macus.Live.Instances do
  @moduledoc """
  The instances observer's source (`Macus.Live.Source`) for the `instances`
  topic: every instance in every project, kept current from one Incus
  events subscription. There is one key, `:instances`.

  ## Value

  A map from `{project, name}` to the instance's summary:

      %{"project" => project, "name" => name, "type" => "container" |
        "virtual-machine", "status" => status, "image" => description | nil}

  When Incus is open to clients the source subscribes to lifecycle and
  operation events across projects
  (`GET /1.0/events?all-projects=true&type=lifecycle,operation`) and then
  lists the instances of every project (`GetInstancesAllProjects`), so no
  change between the two is missed. Each lifecycle event about an instance
  then refetches that instance alone (`GetInstance` in its project): found,
  it replaces its entry; not found, its entry is removed. A rename also
  refetches the old name. At most 32 instances are refetched at once; a
  larger burst lists everything again.

  An operation that fails or is cancelled refetches the instances it names.
  A create that fails after `instance-created` removes the instance again
  before its operation fails, and Incus sends no `instance-deleted` for it.
  Other operation events change nothing.

  Everything runs as the server's own principal through `Macus.MCP.IncusHost`.
  The subscription and the list are held by a reader process and the
  refetches by short tasks, so the observer never waits on Incus.

  ## Incus access

  The source follows `incus_access` from the runtime observer
  (`Macus.Live.Runtime`) by subscribing to it, which also keeps it running.
  Only `"open"` lets the source read Incus:

    * while access is `"closed"`, or the runtime cannot be observed, the
      topic is `unavailable` with `incus_closed`, nothing is read and
      nothing is retried;
    * when it becomes `"open"` again the source subscribes and lists
      afresh; the topic stays unavailable until that list arrives, so data
      from before the closure is never presented as current.

  The daemon ends open client streams as it closes access, so the
  subscription can break, or a read be refused, just before the closing
  status line arrives. Such a failure is first treated as Incus closing:
  the topic is `unavailable` with `incus_closed` at once, and if access is
  still `"open"` after the settle delay (default 1 s) the source subscribes
  again. If that attempt fails too, it is a source failure
  (`incus_unreachable`) and the observer backs off.

  The subscription is renewed before its stream lifetime (default one hour)
  ends (`Macus.Live.renew_at/2`, measured from before it opens), and after
  the event queue overflows. Both list everything again and
  keep the topic available meanwhile.

  Configuration: `config :macus, Macus.Live.Instances, settle_ms: 1_000,
  stream_ms: 3_600_000`.
  """

  @behaviour Macus.Live.Source

  alias Macus.Live
  alias Macus.Live.Subscription
  alias Opsmaru.Incus
  alias Opsmaru.Incus.{Error, Events, Model, Response}

  @principal "macus-live-instances"
  @settle_ms 1_000
  @stream_ms 3_600_000
  @batch 32
  @closed "incus_closed"

  @impl true
  def topic(:instances), do: "instances"

  @impl true
  def init(:instances, _opts) do
    env = Application.get_env(:macus, __MODULE__, [])

    case Live.subscribe(Macus.Live.Runtime, :runtime, subscriber: "observer instances") do
      {:ok, runtime} ->
        state = %{
          runtime: runtime,
          access: nil,
          reader: nil,
          client: nil,
          instances: nil,
          dirty: MapSet.new(),
          fetch: nil,
          settle: nil,
          suspect: false,
          settle_ms: Keyword.get(env, :settle_ms, @settle_ms),
          stream_ms: Keyword.get(env, :stream_ms, @stream_ms)
        }

        case access(state, access_of(runtime.current)) do
          {:noreply, state} -> {:ok, state}
          result -> result
        end

      {:error, _} ->
        {:error, "runtime_unavailable"}
    end
  end

  @impl true
  def handle_info({Live, _, _, _, _} = message, state) do
    case Subscription.accept(state.runtime, message) do
      {:ok, runtime, entry} -> access(%{state | runtime: runtime}, access_of(entry))
      :ignore -> {:noreply, state}
    end
  end

  def handle_info({__MODULE__, tag, :listed, client, instances}, %{reader: %{tag: tag}} = state) do
    value(%{state | client: client, instances: instances, suspect: false, dirty: MapSet.new()})
  end

  def handle_info({__MODULE__, tag, :changed, keys}, %{reader: %{tag: tag}} = state),
    do: fetch(%{state | dirty: MapSet.union(state.dirty, MapSet.new(keys))})

  def handle_info({__MODULE__, :settle}, %{access: "open", reader: nil} = state),
    do: {:noreply, start_reader(%{state | settle: nil})}

  def handle_info({__MODULE__, :settle}, state), do: {:noreply, %{state | settle: nil}}

  def handle_info({ref, :failed}, %{fetch: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    broken(%{state | fetch: nil})
  end

  def handle_info({ref, result}, %{fetch: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    state = %{state | fetch: nil}

    instances =
      case result do
        {:listed, instances} ->
          instances

        {:fetched, results} ->
          Enum.reduce(results, state.instances, fn
            {key, :gone}, acc -> Map.delete(acc, key)
            {key, summary}, acc -> Map.put(acc, key, summary)
          end)
      end

    {:noreply, state} = fetch(%{state | instances: instances})
    value(state)
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{fetch: %Task{ref: ref}} = state),
    do: broken(%{state | fetch: nil})

  def handle_info({:DOWN, ref, :process, _, reason}, %{reader: %{ref: ref}} = state) do
    state = %{state | reader: nil}

    case reason do
      # The stream reached its lifetime or overflowed: list everything again.
      {:shutdown, renew} when renew in [:renew, :overflow] -> {:noreply, start_reader(state)}
      _ -> broken(state)
    end
  end

  def handle_info({:DOWN, _, :process, _, _} = message, state) do
    if Subscription.down?(state.runtime, message) do
      # The runtime observer exited: what was read under it is no longer
      # current. Follow the replacement's access from what it holds now: it
      # may already be open (another subscriber restarted it first), and a
      # status it already broadcast is not delivered again.
      case Live.resubscribe(state.runtime) do
        {:ok, runtime} ->
          state = stop(%{state | runtime: runtime, access: nil, suspect: false})

          state =
            case access_of(runtime.current) do
              "open" -> start_reader(%{state | access: "open"})
              access -> %{state | access: access}
            end

          # Unavailable until the fresh list arrives.
          {:unavailable, @closed, state}

        {:error, _} ->
          {:error, "runtime_unavailable", state}
      end
    else
      {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(state) do
    state = stop(state)
    Live.unsubscribe(state.runtime)
    :ok
  end

  # Access

  defp access_of({:value, %{"status" => %{"incus_access" => "open"}}}), do: "open"
  defp access_of(:pending), do: nil
  defp access_of(_entry), do: "closed"

  defp access(%{access: access} = state, access), do: {:noreply, state}
  defp access(state, nil), do: {:noreply, state}

  defp access(state, "open"),
    do: {:noreply, start_reader(%{state | access: "open", suspect: false})}

  defp access(state, "closed") do
    state = stop(%{state | access: "closed", suspect: false})
    {:unavailable, @closed, state}
  end

  # A broken subscription or a failed read: first taken as Incus closing,
  # then, if access is still open after the settle delay and it happens
  # again, as a failure.
  defp broken(%{suspect: true} = state), do: {:error, "incus_unreachable", stop(state)}

  defp broken(state) do
    state = stop(state)
    timer = Process.send_after(self(), {__MODULE__, :settle}, state.settle_ms)
    {:unavailable, @closed, %{state | suspect: true, settle: timer}}
  end

  defp stop(state) do
    if state.reader, do: Process.exit(state.reader.pid, :kill)
    if state.fetch, do: Task.shutdown(state.fetch, :brutal_kill)
    if state.settle, do: Process.cancel_timer(state.settle)

    %{
      state
      | reader: nil,
        fetch: nil,
        settle: nil,
        client: nil,
        instances: nil,
        dirty: MapSet.new()
    }
  end

  defp value(%{instances: nil} = state), do: {:noreply, state}
  defp value(state), do: {:value, state.instances, state}

  # The reader: one events subscription and the list after it.

  defp start_reader(%{reader: nil} = state) do
    if state.fetch, do: Task.shutdown(state.fetch, :brutal_kill)
    observer = self()
    tag = make_ref()
    stream_ms = state.stream_ms

    {:ok, pid} =
      Task.Supervisor.start_child(Macus.Live.Tasks, fn -> read(observer, tag, stream_ms) end)

    %{state | reader: %{pid: pid, ref: Process.monitor(pid), tag: tag}, fetch: nil}
  end

  defp start_reader(state), do: state

  @doc false
  def read(observer, tag, stream_ms) do
    # The reader is not linked to the observer: it ends itself, and with it
    # its subscription, when the observer exits, even without `terminate`.
    watch = Process.monitor(observer)

    with {:ok, client} <- Live.incus_client(@principal, stream_timeout: stream_ms),
         # Measured from before the subscription opens, not after the list:
         # a slow list must not carry the renewal past the stream's lifetime.
         opened_at = now(),
         {:ok, channel} <-
           Events.subscribe(client, all_projects: true, types: ["lifecycle", "operation"]),
         {:ok, instances} <- list(client) do
      send(observer, {__MODULE__, tag, :listed, client, instances})
      events(channel, {observer, watch}, tag, Live.renew_at(opened_at, stream_ms))
    else
      _ -> exit({:shutdown, :failed})
    end
  end

  defp events(channel, {observer, watch} = owner, tag, renew_at) do
    receive do
      {:DOWN, ^watch, :process, _, _} ->
        Events.close(channel)
        exit({:shutdown, :observer_down})
    after
      0 -> :ok
    end

    remaining = renew_at - now()

    if remaining <= 0 do
      Events.close(channel)
      exit({:shutdown, :renew})
    end

    case Events.next(channel, min(remaining, 1_000)) do
      {:ok, %Model{data: event}} ->
        case keys(event) do
          [] -> :ok
          keys -> send(observer, {__MODULE__, tag, :changed, keys})
        end

        events(channel, owner, tag, renew_at)

      {:error, %Error{kind: :deadline}} ->
        events(channel, owner, tag, renew_at)

      {:error, %Error{kind: :overflow}} ->
        exit({:shutdown, :overflow})

      _ended ->
        exit({:shutdown, :ended})
    end
  end

  # The instances an event is about: a lifecycle event's source, with the
  # old name of a rename, or those named by an operation that did not succeed
  # (Incus status codes from 400: failure and cancelled).
  @doc false
  def keys(
        %{"type" => "lifecycle", "metadata" => %{"action" => "instance-" <> _} = metadata} = event
      ) do
    old = get_in(metadata, ["context", "old_name"])

    case key(metadata["source"], event) do
      {project, _name} = key -> [key] ++ if(name?(old), do: [{project, old}], else: [])
      nil -> []
    end
  end

  def keys(
        %{
          "type" => "operation",
          "metadata" => %{"status_code" => code, "resources" => %{"instances" => instances}}
        } = event
      )
      when is_integer(code) and code >= 400 and is_list(instances) do
    instances |> Enum.map(&key(&1, event)) |> Enum.reject(&is_nil/1)
  end

  def keys(_event), do: []

  defp key(source, event) do
    with true <- is_binary(source),
         %URI{path: "/1.0/instances/" <> rest, query: query} <- URI.parse(source),
         [segment | _] <- String.split(rest, "/"),
         name = URI.decode(segment),
         true <- name?(name),
         project = event["project"] || URI.decode_query(query || "")["project"] || "default",
         true <- name?(project) do
      {project, name}
    else
      _ -> nil
    end
  end

  defp name?(name), do: is_binary(name) and byte_size(name) in 1..255 and not (name =~ "/")

  # Refetches

  defp fetch(%{fetch: nil, instances: instances, client: client} = state)
       when instances != nil and client != nil do
    cond do
      MapSet.size(state.dirty) == 0 ->
        {:noreply, state}

      MapSet.size(state.dirty) > @batch ->
        start_fetch(state, fn -> relist(client) end)

      true ->
        keys = MapSet.to_list(state.dirty)
        start_fetch(state, fn -> refetch(client, keys) end)
    end
  end

  defp fetch(state), do: {:noreply, state}

  defp start_fetch(state, fun) do
    task = Task.Supervisor.async_nolink(Macus.Live.Tasks, fun)
    {:noreply, %{state | fetch: task, dirty: MapSet.new()}}
  end

  defp list(client) do
    case Incus.call(client, "GetInstancesAllProjects", %{"instance_type" => ""}) do
      {:ok, %Response{metadata: instances}} when is_list(instances) ->
        summaries = Enum.map(instances, &summary(data(&1), nil))

        if Enum.all?(summaries, &is_map/1),
          do: {:ok, Map.new(summaries, &{{&1["project"], &1["name"]}, &1})},
          else: {:error, :invalid_response}

      {:ok, _} ->
        {:error, :invalid_response}

      {:error, error} ->
        {:error, error}
    end
  end

  # Refetch tasks return `:failed` rather than crash: a refusal is expected
  # when Incus closes.
  defp relist(client) do
    case list(client) do
      {:ok, instances} -> {:listed, instances}
      {:error, _} -> :failed
    end
  end

  defp refetch(client, keys) do
    Enum.reduce_while(keys, {:fetched, []}, fn key, {:fetched, results} ->
      case get(client, key) do
        {:ok, result} -> {:cont, {:fetched, [{key, result} | results]}}
        :error -> {:halt, :failed}
      end
    end)
  end

  defp get(client, {project, name}) do
    case Incus.call(Incus.project(client, project), "GetInstance", %{"name" => name}) do
      {:ok, %Response{metadata: instance}} ->
        case summary(data(instance), project) do
          nil -> :error
          summary -> {:ok, summary}
        end

      {:error, %Error{http_status: 404}} ->
        {:ok, :gone}

      {:error, _} ->
        :error
    end
  end

  defp data(%Model{data: data}), do: data
  defp data(data), do: data

  defp summary(%{"name" => name} = instance, project) do
    project = instance["project"] || project || "default"

    if name?(name) and name?(project) do
      %{
        "project" => project,
        "name" => name,
        "type" => type(instance["type"]),
        "status" => string(instance["status"]),
        "image" => image(instance["config"])
      }
    end
  end

  defp summary(_instance, _project), do: nil

  defp type("virtual-machine"), do: "virtual-machine"
  defp type(_type), do: "container"

  defp image(%{"image.description" => description}) when is_binary(description),
    do: description

  defp image(%{"image.os" => os} = config) when is_binary(os),
    do: Enum.join(Enum.filter([os, config["image.release"]], &is_binary/1), " ")

  defp image(_config), do: nil

  defp string(value) when is_binary(value), do: value
  defp string(_value), do: nil

  defp now, do: System.monotonic_time(:millisecond)
end
