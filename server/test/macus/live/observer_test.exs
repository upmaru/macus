defmodule Macus.Live.ObserverTest do
  # The observer supervisor, registry and PubSub are the application's.
  use ExUnit.Case, async: false

  # Observer start, stop and failure are logged.
  @moduletag capture_log: true

  alias Macus.Live
  alias Macus.Live.{Observers, Subscription}
  alias Macus.TestSupport.LiveFixtureSource, as: Source

  setup do
    key = "k#{System.unique_integer([:positive])}"
    on_exit(fn -> if pid = Observers.whereis(Source, key), do: Process.exit(pid, :kill) end)
    %{key: key, starts: :counters.new(1, [])}
  end

  @grace 150

  defp opts(context, extra \\ []),
    do:
      extra ++
        [test: self(), starts: context.starts, grace: @grace, backoff: 40, max_backoff: 160]

  # The observer's grace period is measured from a time taken before the
  # event that starts it, against the time the source reports stopping, so
  # neither bound depends on when this process next runs.
  defp now, do: System.monotonic_time(:millisecond)

  # A subscriber in its own process that relays what it accepts.
  defp subscriber(context, opts) do
    test = self()

    spawn(fn ->
      {:ok, subscription} = Live.subscribe(Source, context.key, opts)
      send(test, {:subscribed, self(), subscription.current})
      relay(test, subscription)
    end)
    |> tap(fn pid ->
      on_exit(fn -> Process.exit(pid, :kill) end)
      assert_receive {:subscribed, ^pid, _}, 1_000
    end)
  end

  defp relay(test, subscription) do
    receive do
      :leave ->
        Live.unsubscribe(subscription)
        send(test, {:left, self()})

      message ->
        case Subscription.accept(subscription, message) do
          {:ok, subscription, entry} ->
            send(test, {:entry, self(), entry})
            relay(test, subscription)

          :ignore ->
            relay(test, subscription)
        end
    end
  end

  defp emit(subscription_or_pid, result) do
    pid =
      case subscription_or_pid do
        %Subscription{observer: pid} -> pid
        pid -> pid
      end

    send(pid, {:emit, result})
  end

  defp eventually(fun, attempts \\ 500) do
    cond do
      fun.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(10)
        eventually(fun, attempts - 1)
    end
  end

  defp next(subscription) do
    receive do
      message ->
        case Subscription.accept(subscription, message) do
          {:ok, subscription, entry} -> {subscription, entry}
          :ignore -> next(subscription)
        end
    after
      1_000 -> flunk("no entry")
    end
  end

  test "one observer serves every subscriber", context do
    opts = opts(context)
    subscribers = for _ <- 1..3, do: subscriber(context, opts)
    {:ok, mine} = Live.subscribe(Source, context.key, opts)

    assert_receive {:source_started, _, observer, _}
    refute_receive {:source_started, _, _, _}, 100
    assert Observers.whereis(Source, context.key) == observer
    assert mine.current == :pending

    emit(mine, {:value, %{"n" => 1}})
    for pid <- subscribers, do: assert_receive({:entry, ^pid, {:value, %{"n" => 1}}})
    assert {_mine, {:value, %{"n" => 1}}} = next(mine)

    # An unchanged value is not pushed again.
    emit(mine, {:value, %{"n" => 1}})
    refute_receive {:entry, _, _}, 100
  end

  test "stops after the grace period once the last subscriber leaves", context do
    opts = opts(context)
    first = subscriber(context, opts)
    second = subscriber(context, opts)
    assert_receive {:source_started, _, observer, _}
    ref = Process.monitor(observer)

    send(first, :leave)
    assert_receive {:left, ^first}
    # While one subscriber remains, the grace period has not started.
    assert eventually(fn -> map_size(:sys.get_state(observer).subscribers) == 1 end)
    assert :sys.get_state(observer).idle == nil

    # A subscriber that exits counts as leaving.
    left_at = now()
    Process.exit(second, :kill)

    assert_receive {:source_stopped, _, stopped_at}, 2_000
    assert stopped_at - left_at >= @grace
    assert_receive {:DOWN, ^ref, :process, ^observer, :normal}
    # The registry drops the name once it sees the exit too.
    assert eventually(fn -> Observers.whereis(Source, context.key) == nil end)
  end

  test "logs its start, joins, leaves and stop with each subscriber's name", context do
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)
    topic = Source.topic(context.key)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        first = subscriber(context, opts(context, subscriber: "certificate aa"))
        assert_receive {:source_started, _, observer, _}
        ref = Process.monitor(observer)
        second = subscriber(context, opts(context, subscriber: "certificate bb"))
        # Unnamed, as a caller that gives no name.
        third = subscriber(context, opts(context))

        send(first, :leave)
        assert_receive {:left, ^first}
        Process.exit(third, :kill)
        assert eventually(fn -> map_size(:sys.get_state(observer).subscribers) == 1 end)
        Process.exit(second, :kill)
        assert_receive {:DOWN, ^ref, :process, ^observer, :normal}, 1_000
      end)

    lines =
      log
      |> String.split("\n")
      |> Enum.filter(&(&1 =~ "Live observer"))
      |> Enum.map(&String.replace(&1, ~r/\A.*\[info\] /, ""))

    # The starter is named once, in the start line.
    assert Enum.take(lines, 3) == [
             "Live observer started for #{topic} by certificate aa",
             "Live observer for #{topic} joined by certificate bb",
             "Live observer for #{topic} joined"
           ]

    assert "Live observer for #{topic} left by certificate aa" in lines
    assert "Live observer for #{topic} left by certificate bb" in lines
    assert "Live observer for #{topic} left" in lines

    assert List.last(lines) ==
             "Live observer stopped for #{topic}, last subscribed by certificate bb"

    assert length(lines) == 7
  end

  test "an observer that no subscriber reaches stops after the grace period", context do
    # As when the subscribing process exits while the observer starts.
    started_at = now()
    {:ok, observer} = Observers.ensure(Source, context.key, opts(context))
    ref = Process.monitor(observer)
    assert_receive {:source_started, _, ^observer, _}
    assert_receive {:source_stopped, _, stopped_at}, 2_000
    assert stopped_at - started_at >= @grace
    assert_receive {:DOWN, ^ref, :process, ^observer, :normal}
  end

  test "a slow source holds up only its own subscribers", context do
    # It starts only when it is told to, so whoever waits for it waits in vain.
    slow = opts(context, init: fn _ -> :wait end)
    task = Task.async(fn -> Live.subscribe(Source, context.key, slow) end)
    assert_receive {:source_started, _, starting, _}

    # Another key starts, and the slow key's observer is found, while it is still starting.
    other = "#{context.key}-other"
    on_exit(fn -> if pid = Observers.whereis(Source, other), do: Process.exit(pid, :kill) end)
    assert {:ok, _} = Live.subscribe(Source, other, opts(context))
    assert {:ok, ^starting} = Observers.ensure(Source, context.key, slow)
    assert Task.yield(task, 0) == nil

    send(starting, :start)
    assert {:ok, %{current: :pending}} = Task.await(task)
  end

  test "a subscriber back within the grace period keeps the observer and its value", context do
    # A grace period no slow runner overruns between leaving and coming back.
    opts = opts(context, grace: 2_000)
    {:ok, subscription} = Live.subscribe(Source, context.key, opts)
    assert_receive {:source_started, _, observer, _}
    emit(subscription, {:value, 7})
    {subscription, {:value, 7}} = next(subscription)

    Live.unsubscribe(subscription)
    Process.sleep(60)
    {:ok, again} = Live.subscribe(Source, context.key, opts)

    assert again.observer == observer
    assert again.current == {:value, 7}
    refute_receive {:source_stopped, _, _}, 300
    refute_receive {:source_started, _, _, _}
  end

  test "a failed source is unavailable at once and restarted with backoff", context do
    opts = opts(context)
    {:ok, subscription} = Live.subscribe(Source, context.key, opts)
    assert_receive {:source_started, _, _, _}
    emit(subscription, {:value, 1})
    {subscription, {:value, 1}} = next(subscription)

    Enum.reduce(
      [
        {{:error, "incus_unreachable"}, "incus_unreachable"},
        {:raise, "source_failed"},
        {:exit, "source_failed"}
      ],
      subscription,
      fn {result, reason}, subscription ->
        emit(subscription, result)
        assert_receive {:source_stopped, _, _}
        {subscription, entry} = next(subscription)
        assert entry == {:unavailable, reason}

        # A new subscriber is given the failure, never the last value.
        task = Task.async(fn -> Live.subscribe(Source, context.key, opts) end)
        assert {:ok, %{current: {:unavailable, ^reason}}} = Task.await(task)

        assert_receive {:source_started, _, _, _}
        emit(subscription, {:value, 1})
        {subscription, {:value, 1}} = next(subscription)
        subscription
      end
    )
  end

  test "repeated failures back off to the maximum and a value resets it", context do
    # Every restart the observer arms. The delays are the backoff itself,
    # whatever a loaded host then does to when the restarts run. The first
    # start traces its own observer, before its failure arms anything.
    test = self()
    pattern = {:erlang, :send_after, 3}
    :erlang.trace_pattern(pattern, [{[:_, :_, :restart], [], []}], [:local])
    on_exit(fn -> :erlang.trace_pattern(pattern, false, [:local]) end)

    opts =
      opts(context,
        max_backoff: 320,
        init: fn count ->
          if count == 0, do: :erlang.trace(self(), true, [:call, {:tracer, test}])
          if count < 5, do: {:error, "down"}, else: :ok
        end
      )

    {:ok, subscription} = Live.subscribe(Source, context.key, opts)
    observer = subscription.observer

    starts =
      for _ <- 1..6 do
        assert_receive {:source_started, _, ^observer, at}, 1_000
        at
      end

    # Doubling from 40 ms and held at the 320 ms maximum.
    delays = for _ <- 1..5, do: armed(observer)
    assert delays == [40, 80, 160, 320, 320]

    # A timer never fires early, so each restart came at least its delay
    # after the start that failed.
    gaps = starts |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> b - a end)

    for {gap, delay} <- Enum.zip(gaps, delays) do
      assert gap >= delay, "gaps #{inspect(gaps)}"
    end

    assert subscription.current in [:pending, {:unavailable, "down"}]
    emit(subscription, {:value, :up})
    {subscription, {:value, :up}} = next(subscription)

    # The next failure starts again from the first delay, not the maximum.
    failed_at = System.monotonic_time(:millisecond)
    emit(subscription, {:error, "down"})
    assert_receive {:source_started, _, ^observer, at}, 1_000
    # Read before next/1, which drops what the subscription ignores.
    assert armed(observer) == 40
    {_, {:unavailable, "down"}} = next(subscription)
    assert at - failed_at >= 40
  end

  # The delay of the next restart `observer` armed.
  defp armed(observer) do
    receive do
      {:trace, ^observer, :call, {:erlang, :send_after, [delay, ^observer, :restart]}} -> delay
    after
      1_000 -> flunk("no restart armed")
    end
  end

  test "an unavailable source keeps running and resumes with a fresh value", context do
    {:ok, subscription} = Live.subscribe(Source, context.key, opts(context))
    assert_receive {:source_started, _, _, _}
    emit(subscription, {:value, :fresh})
    {subscription, {:value, :fresh}} = next(subscription)

    emit(subscription, {:unavailable, "incus_closed"})
    {subscription, {:unavailable, "incus_closed"}} = next(subscription)
    refute_receive {:source_stopped, _, _}, 100
    refute_receive {:source_started, _, _, _}

    emit(subscription, {:value, :fresh})
    {_subscription, {:value, :fresh}} = next(subscription)
  end

  test "after the observer itself exits, nothing it said is taken as current", context do
    opts = opts(context)
    {:ok, subscription} = Live.subscribe(Source, context.key, opts)
    assert_receive {:source_started, _, old, _}
    emit(subscription, {:value, :old})
    {subscription, {:value, :old}} = next(subscription)

    Process.exit(old, :kill)
    assert_receive {:DOWN, _, :process, ^old, :killed} = down
    assert Subscription.down?(subscription, down)

    {:ok, subscription} = Live.resubscribe(subscription)
    assert_receive {:source_started, _, new, _}
    assert new != old
    assert subscription.current == :pending

    # A broadcast still in flight from the old observer, however high its
    # number, is ignored.
    stale = {Macus.Live, subscription.topic, old, 1_000, {:value, :old}}
    assert Subscription.accept(subscription, stale) == :ignore

    emit(subscription, {:value, :new})
    {_subscription, {:value, :new}} = next(subscription)
  end

  test "a source that fails to start is unavailable, not silent", context do
    opts = opts(context, init: fn count -> if count == 0, do: :raise, else: :ok end)
    {:ok, subscription} = Live.subscribe(Source, context.key, opts)
    assert subscription.current == {:unavailable, "source_failed"}
    assert_receive {:source_started, _, _, _}
    assert_receive {:source_started, _, _, _}
  end
end
