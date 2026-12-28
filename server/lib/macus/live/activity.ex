defmodule Macus.Live.Activity do
  @moduledoc """
  The source (`Macus.Live.Source`) of the `activity:TARGET` topic: the
  executions that the holder of one bearer token may see at exOS. There is one
  observer for each token, so callers never share a view, and exOS decides what
  each of them sees.

  It is served only while agents use exOS (`Macus.MCP.Route`). On the direct
  route nothing here opens a connection or signs a request.

  ## Value

      %{sequence: sequence, executions: %{id => transition}}

  Each `t:Macus.ExOS.Executions.transition/0` is the latest one of its
  execution, and `sequence` the journal sequence that the view has reached.

  ## How the view is made

  1. Every page of the snapshot is read (`Macus.ExOS.Executions.snapshot/2`),
     in a task. Nothing is shown before the last one.
  2. `activity:TARGET` is joined after the snapshot's sequence
     (`Macus.ExOS.Channels`), so what was committed meanwhile arrives there,
     once. The view is current, and shown, from the answer to the join.
  3. Each event is applied and shown by itself.

  Every two minutes a new snapshot replaces the view, with the events received
  since it was asked for applied to it. exOS does not announce that a caller
  may see less or more than before, so only this shows it. It also drops the
  executions that ended long ago.

  When the connection is lost the view is `exos_unavailable` until exOS has
  joined the topic again, after the last event. When exOS has removed entries
  that the view may have missed, the source fails with `activity_gap`. Its
  subscribers are told, the view is discarded, and the observer starts again
  from step 1 after its backoff. Another gap does the same. Any other failure
  is handled in the same way, with exOS's code as the reason.

  Every request here only reads. Nothing is submitted, whatever was missed.

  ## Access

  The token is checked against the store (`Macus.ExOS.Agent.join/4`) before the
  first request, before each page, and every four seconds, since a joined topic
  is renewed without asking again. So a revoked token and a change back to the
  direct route both end the topic within the bound of `Macus.Auth.Streams`. The
  reason is then `not_permitted/0`.

  Configuration: `config :macus, Macus.Live.Activity, check_ms: 4_000,
  refresh_ms: 120_000, snapshot_ms: 30_000, timing: []`, the last for
  `Macus.ExOS.Channels`.
  """

  @behaviour Macus.Live.Source

  alias Macus.ExOS.{Agent, Channels, Client, Executions}
  alias Macus.MCP.Route

  @defaults [check_ms: 4_000, refresh_ms: 120_000, snapshot_ms: 30_000, timing: []]
  @not_permitted "not_permitted"

  @type key :: {token_id :: String.t(), topic :: String.t()}

  @doc "The reason given when the caller may no longer see the topic."
  @spec not_permitted() :: String.t()
  def not_permitted, do: @not_permitted

  @doc """
  Whether the holder of the token may watch `topic` now. `:no_topic` means that
  agents use the direct route, where the topic does not exist.
  """
  @spec authorize(key()) :: :ok | {:error, :no_topic | :not_permitted | :unavailable}
  def authorize(key) do
    case Route.current() do
      :direct -> {:error, :no_topic}
      :unknown -> {:error, :unavailable}
      :exos -> with {:ok, _session, _caller} <- admit(key), do: :ok
    end
  end

  defp admit({token_id, topic}) do
    with {:ok, state, _uid} <- Macus.Auth.owner(),
         {:ok, %Client{} = client} <- Macus.MCP.ExOS.client() do
      case Agent.join(client, state, token_id, topic) do
        {:ok, caller} -> {:ok, %{client: client, state: state, token_id: token_id}, caller}
        {:error, _} -> {:error, :not_permitted}
      end
    else
      _ -> {:error, :unavailable}
    end
  end

  # Observers of different tokens broadcast on different topics.
  @impl true
  def topic({token_id, topic}), do: topic <> " for token " <> token_id

  @impl true
  def init({_token_id, topic} = key, _opts) do
    case admit(key) do
      {:ok, session, caller} ->
        {:ok, channels} =
          Channels.start_link(
            client: session.client,
            caller: Map.take(caller, [:principal]),
            timing: setting(:timing)
          )

        state = %{
          key: key,
          topic: topic,
          session: session,
          claims: caller |> Map.take([:scopes, :api_version]) |> Map.to_list(),
          channels: channels,
          joined: false,
          view: nil,
          task: nil,
          # The transitions received while a snapshot is read, latest first.
          since: [],
          check: timer(:check, setting(:check_ms)),
          refresh: nil
        }

        {:ok, read(state)}

      {:error, :not_permitted} ->
        {:error, @not_permitted}

      {:error, :unavailable} ->
        {:error, "exos_unavailable"}
    end
  end

  @impl true
  def handle_info({:timeout, timer, :check}, %{check: timer} = state) do
    case admit(state.key) do
      {:ok, _, _} -> {:noreply, %{state | check: timer(:check, setting(:check_ms))}}
      {:error, :not_permitted} -> {:error, @not_permitted, state}
      {:error, :unavailable} -> {:error, "exos_unavailable", state}
    end
  end

  def handle_info({:timeout, timer, :refresh}, %{refresh: timer} = state),
    do: {:noreply, read(state)}

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])

    case result do
      {:ok, snapshot} -> replace(%{state | task: nil}, snapshot)
      {:error, %{code: code}} -> {:error, code, %{state | task: nil}}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{task: %Task{ref: ref}} = state),
    do: {:error, "snapshot_failed", %{state | task: nil}}

  def handle_info({:exos_channel, pid, topic, event}, %{channels: pid, topic: topic} = state),
    do: relay(event, state)

  # A message of an earlier start of this source.
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(state) do
    if state.task, do: Task.shutdown(state.task, :brutal_kill)
    for timer <- [state.check, state.refresh], timer, do: :erlang.cancel_timer(timer)
    # It may be waiting for exOS, and its socket closes with it.
    Process.unlink(state.channels)
    Process.exit(state.channels, :kill)
    :ok
  end

  defp read(%{session: session} = state) do
    limit = setting(:snapshot_ms)

    task =
      Task.Supervisor.async_nolink(Macus.Live.Tasks, fn ->
        Executions.snapshot(session, System.monotonic_time(:millisecond) + limit)
      end)

    %{state | task: task, since: []}
  end

  defp replace(%{view: held} = state, snapshot) do
    view = %{
      sequence: snapshot.sequence,
      executions: Map.new(snapshot.executions, &{&1.id, &1})
    }

    view = state.since |> Enum.reverse() |> Enum.reduce(view, &apply_event/2)
    refresh = timer(:refresh, setting(:refresh_ms))
    state = %{state | view: view, since: [], refresh: refresh}

    if held == nil do
      :ok =
        Channels.subscribe(state.channels, state.topic, [after: view.sequence] ++ state.claims)

      {:noreply, state}
    else
      show(state)
    end
  end

  defp relay({:joined, _cursor}, state), do: show(%{state | joined: true})

  defp relay({:event, "execution", payload}, state) do
    case Executions.event(payload) do
      {:ok, event} ->
        since = if state.task, do: [event | state.since], else: []
        show(%{state | view: apply_event(event, state.view), since: since})

      :error ->
        {:error, "invalid_response", state}
    end
  end

  # An `unavailable` push is followed by the end of the topic, and approvals
  # are shown to the owner alone, not here.
  defp relay({:event, _name, _payload}, state), do: {:noreply, state}

  defp relay({:interrupted, _reason}, state),
    do: {:unavailable, "exos_unavailable", %{state | joined: false}}

  defp relay({:gap, _through}, state), do: {:error, "activity_gap", state}
  defp relay({:refused, code}, state), do: {:error, code, state}

  # A new snapshot can already hold what an event reports.
  defp apply_event(%{sequence: sequence} = event, %{sequence: held} = view) when sequence > held,
    do: %{sequence: sequence, executions: Map.put(view.executions, event.id, event)}

  defp apply_event(_event, view), do: view

  defp show(%{joined: true} = state), do: {:value, state.view, state}
  defp show(state), do: {:noreply, state}

  defp timer(name, ms), do: :erlang.start_timer(ms, self(), name)

  defp setting(name) do
    settings = Keyword.merge(@defaults, Application.get_env(:macus, __MODULE__, []))
    Keyword.fetch!(settings, name)
  end
end
