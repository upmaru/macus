defmodule Macus.Live.Observer do
  @moduledoc """
  Observes one source key (`Macus.Live.Source`) for every subscriber of its
  topic, and broadcasts what it sees on `Macus.PubSub`.

  ## Lifetime

  The first `Macus.Live.subscribe/3` starts the observer under
  `Macus.Live.Observers`, which starts the source after the supervisor has
  returned, so a slow source holds up only its own subscribers. It monitors
  its subscribers, and counts as idle from the start until the first one
  arrives. When the last one
  leaves or exits it waits `grace` (default 5 s); a subscriber that comes
  back in time keeps it running, otherwise it ends the source and stops.

  ## Values

  The observer holds one current entry, which is what a new subscriber is
  given:

    * `:pending` — the source has not reported yet;
    * `{:value, value}` — the latest value;
    * `{:unavailable, reason}` — nothing current, and why.

  Every change gets the next sequence number and is broadcast to
  `Macus.Live.pubsub_topic/2` as `{Macus.Live, topic, observer, seq,
  entry}`. A subscriber accepts a broadcast only from the observer it
  subscribed to and only above the number it was given
  (`Macus.Live.Subscription.accept/2`), so it never takes an older entry,
  or one from an observer that has since been replaced, for the current
  one.

  ## Failures

  When the source fails (an `:error` result, a raise or an exit, or a
  failed `init/2`) the observer ends it, publishes `{:unavailable,
  reason}` at once and starts it again after a backoff that doubles from
  `backoff` (default 1 s) to `max_backoff` (default 30 s). The first value
  after a restart resets the backoff. A failure never leaves the last value
  in place.

  If the observer process itself exits, its subscribers see the monitor
  `DOWN` (`Macus.Live.Subscription`), present the topic as unavailable and
  subscribe again, which starts a new observer with nothing current.

  ## Log

  An observer acts with the server's access (an instance observer runs an
  exec that is not in the gateway access log), so it logs who caused it:
  its start with the subscriber that started it, every other subscriber
  joining and leaving, and its stop with the last subscriber. A subscriber
  is named by the `:subscriber` option of `Macus.Live.subscribe/3`: for a
  channel the certificate that joined, for an observer the topic it
  follows. Nothing else about the subscriber is logged.
  """

  use GenServer, restart: :temporary

  require Logger

  @grace 5_000
  @backoff 1_000
  @max_backoff 30_000

  @doc false
  def start_link({source, key, opts}) do
    GenServer.start_link(__MODULE__, {source, key, opts},
      name: Macus.Live.Observers.via(source, key)
    )
  end

  @impl true
  def init({source, key, opts}) do
    {subscriber, opts} = Keyword.pop(opts, :subscriber)
    env = Application.get_env(:macus, Macus.Live, [])
    setting = fn name, default -> Keyword.get(opts, name, Keyword.get(env, name, default)) end

    state = %{
      source: source,
      key: key,
      opts: opts,
      topic: source.topic(key),
      pubsub: Macus.Live.pubsub_topic(source, key),
      source_state: nil,
      running: false,
      current: :pending,
      seq: 0,
      subscribers: %{},
      starter: subscriber,
      last: nil,
      idle: nil,
      grace: setting.(:grace, @grace),
      backoff: setting.(:backoff, @backoff),
      max_backoff: setting.(:max_backoff, @max_backoff),
      delay: nil
    }

    Logger.info("Live observer started for #{state.topic}#{by(subscriber)}")
    # The supervisor is not held while the source starts, and an observer
    # whose first subscriber never arrives stops after the grace period.
    {:ok, schedule_idle(state), {:continue, :start_source}}
  end

  @impl true
  def handle_continue(:start_source, state), do: {:noreply, start_source(state)}

  @impl true
  def handle_call({:subscribe, pid, subscriber}, _from, state) do
    state =
      if Map.has_key?(state.subscribers, pid),
        do: state,
        else: join(state, pid, subscriber)

    {:reply, {:ok, state.seq, state.current}, cancel_idle(state)}
  end

  @impl true
  def handle_cast({:unsubscribe, pid}, state), do: {:noreply, drop(state, pid)}

  @impl true
  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case state.subscribers do
      %{^pid => {^ref, _}} -> {:noreply, drop(state, pid)}
      _ when state.running -> forward({:DOWN, ref, :process, pid, reason}, state)
      _ -> {:noreply, state}
    end
  end

  def handle_info({:idle, ref}, %{idle: ref, subscribers: subscribers} = state)
      when map_size(subscribers) == 0 do
    {:stop, :normal, state}
  end

  def handle_info({:idle, _ref}, state), do: {:noreply, state}

  def handle_info(:restart, %{running: false} = state), do: {:noreply, start_source(state)}
  def handle_info(:restart, state), do: {:noreply, state}

  def handle_info(message, %{running: true} = state), do: forward(message, state)
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    stop_source(state)

    last = if is_binary(state.last), do: ", last subscribed by " <> state.last, else: ""
    Logger.info("Live observer stopped for #{state.topic}#{last}")
  end

  # Source calls

  defp start_source(state) do
    case call(fn -> state.source.init(state.key, state.opts) end) do
      {:ok, source_state} -> %{state | source_state: source_state, running: true}
      {:value, _, _} = result -> apply_result(result, %{state | running: true})
      {:unavailable, _, _} = result -> apply_result(result, %{state | running: true})
      {:error, reason} -> failed(state, reason)
      {:error, reason, _} -> failed(state, reason)
      _other -> failed(state, "source_failed")
    end
  end

  defp forward(message, state) do
    {:noreply,
     apply_result(call(fn -> state.source.handle_info(message, state.source_state) end), state)}
  end

  defp apply_result({:noreply, source_state}, state), do: %{state | source_state: source_state}

  defp apply_result({:value, value, source_state}, state) do
    %{state | source_state: source_state, delay: nil} |> publish({:value, value})
  end

  defp apply_result({:unavailable, reason, source_state}, state) when is_binary(reason),
    do: %{state | source_state: source_state} |> publish({:unavailable, reason})

  defp apply_result({:error, reason, source_state}, state) when is_binary(reason) do
    stop_source(%{state | source_state: source_state})
    failed(state, reason)
  end

  # A raise, an exit or a result outside the behaviour. The last state the
  # source returned is still the best record of what it opened, so it is
  # ended with that before the restart.
  defp apply_result(_other, state) do
    stop_source(state)
    failed(state, "source_failed")
  end

  defp failed(state, reason) do
    delay = if state.delay, do: min(state.delay * 2, state.max_backoff), else: state.backoff
    Process.send_after(self(), :restart, delay)
    Logger.warning("Live observer for #{state.topic} failed (#{reason}); retrying in #{delay} ms")

    %{state | running: false, source_state: nil, delay: delay}
    |> publish({:unavailable, reason})
  end

  defp stop_source(%{running: true} = state) do
    _ = call(fn -> state.source.terminate(state.source_state) end)
    :ok
  end

  defp stop_source(_state), do: :ok

  defp call(fun) do
    fun.()
  rescue
    _ -> :failed
  catch
    _kind, _reason -> :failed
  end

  # Publishing and subscribers

  defp publish(%{current: current} = state, current), do: state

  defp publish(state, entry) do
    seq = state.seq + 1

    Phoenix.PubSub.broadcast(
      Macus.PubSub,
      state.pubsub,
      {Macus.Live, state.topic, self(), seq, entry}
    )

    %{state | current: entry, seq: seq}
  end

  # The subscriber that started the observer was named in its start line;
  # every other one is logged as it joins.
  defp join(state, pid, subscriber) do
    if state.starter == :joined or subscriber != state.starter,
      do: Logger.info("Live observer for #{state.topic} joined#{by(subscriber)}")

    subscribers = Map.put(state.subscribers, pid, {Process.monitor(pid), subscriber})
    %{state | subscribers: subscribers, starter: :joined}
  end

  defp drop(state, pid) do
    case Map.pop(state.subscribers, pid) do
      {nil, _} ->
        state

      {{ref, subscriber}, subscribers} ->
        Process.demonitor(ref, [:flush])
        Logger.info("Live observer for #{state.topic} left#{by(subscriber)}")
        schedule_idle(%{state | subscribers: subscribers, last: subscriber})
    end
  end

  defp by(subscriber) when is_binary(subscriber), do: " by " <> subscriber
  defp by(_subscriber), do: ""

  defp schedule_idle(%{subscribers: subscribers} = state) when map_size(subscribers) > 0,
    do: state

  defp schedule_idle(state) do
    ref = make_ref()
    Process.send_after(self(), {:idle, ref}, state.grace)
    %{state | idle: ref}
  end

  defp cancel_idle(state), do: %{state | idle: nil}
end
