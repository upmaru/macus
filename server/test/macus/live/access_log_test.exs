defmodule Macus.Live.AccessLogTest do
  # Macus.Live.AccessLog is the application's named process.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Macus.Live.AccessLog
  alias Macus.TestSupport.AccessCollector, as: Collector

  setup do
    # Whatever earlier tests left pending is sent before this one starts.
    sync()
    %{prefix: "r#{System.unique_integer([:positive])}-"}
  end

  # Every record published before this call has been handled.
  defp sync, do: :sys.get_state(AccessLog)

  # Lines as the access log writes them: JSON objects, which the channel
  # sends as they are, so later joins in the run stay valid JSON.
  defp publish(prefix, range) do
    lines = for n <- range, do: ~s({"v":1,"id":"#{prefix}#{n}"})
    Enum.each(lines, &AccessLog.publish/1)
    lines
  end

  test "the join reply holds the most recent 200 records, oldest first", context do
    lines = publish(context.prefix, 1..250)
    sync()
    collector = Collector.start!()
    assert Collector.initial(collector) == Enum.drop(lines, 50)
    assert AccessLog.ring_size() == 200
  end

  test "new records are pushed in batches of at most 200, the first at once when full",
       context do
    collector = Collector.start!()
    # All records are there before the process handles any of them.
    access = Process.whereis(AccessLog)
    :erlang.suspend_process(access)
    lines = publish(context.prefix, 1..450)
    :erlang.resume_process(access)
    Collector.await(collector, &(length(&1) == 450))

    assert Enum.map(Collector.batches(collector), &length/1) == [200, 200, 50]
    assert Collector.lines(collector) == lines
  end

  test "a record waits at most 100 ms for its batch, and a burst is one batch", context do
    collector = Collector.start!()

    # The messages the process handles and every timer it arms, in the
    # order it does both: how long a record waits is the timer the first
    # record of its batch arms, whatever a loaded host then does to the
    # scheduling of this test.
    access = Process.whereis(AccessLog)
    patterns = [{AccessLog, :handle_info, 2}, {:erlang, :send_after, :_}]
    for pattern <- patterns, do: :erlang.trace_pattern(pattern, true, [:local])
    :erlang.trace(access, true, [:call])

    on_exit(fn ->
      :erlang.trace(access, false, [:call])
      for pattern <- patterns, do: :erlang.trace_pattern(pattern, false, [:local])
    end)

    # The burst is there before the process handles any of it.
    :erlang.suspend_process(access)
    started = System.monotonic_time()
    [first | rest] = lines = publish(context.prefix, 1..30)
    :erlang.resume_process(access)
    Collector.await(collector, &(&1 != []))
    waited = System.monotonic_time() - started
    batch_ms = AccessLog.batch_ms()

    # The first record arms one flush of batch_ms, and the rest of the
    # burst neither arms another nor defers it.
    assert traced_until_flush(access) ==
             [{:handled, {:record, first}}, {:armed, [batch_ms, access, :flush]}] ++
               for(line <- rest, do: {:handled, {:record, line}})

    # That flush sends the whole burst as one batch, and nothing sooner.
    assert Collector.batches(collector) == [lines]
    assert waited >= System.convert_time_unit(batch_ms, :millisecond, :native)
  end

  # What `access` handled and armed before it handled a flush.
  defp traced_until_flush(access, events \\ []) do
    receive do
      {:trace, ^access, :call, {AccessLog, :handle_info, [:flush, _]}} ->
        Enum.reverse(events)

      {:trace, ^access, :call, {AccessLog, :handle_info, [message, _]}} ->
        traced_until_flush(access, [{:handled, message} | events])

      {:trace, ^access, :call, {:erlang, :send_after, args}} ->
        traced_until_flush(access, [{:armed, args} | events])
    after
      3_000 -> flunk("no flush traced, after: #{inspect(Enum.reverse(events))}")
    end
  end

  test "a subscriber joining while a batch is pending gets it in its reply, never twice",
       context do
    first = Collector.start!()
    [pending] = publish(context.prefix, [1])
    second = Collector.start!()

    # The pending batch went to the first subscriber when the second joined.
    assert Collector.batches(first) == [[pending]]
    assert List.last(Collector.initial(second)) == pending

    [next] = publish(context.prefix, [2])
    Collector.await(second, &(&1 == [next]))
    Collector.await(first, &(&1 == [pending, next]))
    Process.sleep(AccessLog.batch_ms() + 50)
    assert Collector.lines(second) == [next]
  end

  test "with no subscriber nothing is batched", context do
    publish(context.prefix, 1..5)
    state = sync()
    assert state.subscribers == %{}
    assert state.pending == [] and state.timer == nil
  end

  test "a subscriber whose client has fallen behind is dropped; the others continue",
       context do
    # A socket process stuck in a write: messages queue and are not read.
    stalled = spawn(fn -> receive do: (:never -> :ok) end)
    on_exit(fn -> Process.exit(stalled, :kill) end)
    for n <- 1..AccessLog.max_queued(), do: send(stalled, {:push, n})

    slow = Collector.start!(stalled)
    healthy = Collector.start!()

    log =
      capture_log(fn ->
        publish(context.prefix, [1])
        Collector.await(healthy, &(length(&1) == 1))
        sync()
      end)

    assert Collector.overrun?(slow)
    assert Collector.lines(slow) == []
    refute Map.has_key?(sync().subscribers, slow)
    assert log =~ "Live access subscriber collector disconnected"

    # Nothing more is sent to it; the healthy subscriber keeps receiving.
    [next] = publish(context.prefix, [2])
    Collector.await(healthy, &(List.last(&1) == next))
    assert Collector.lines(slow) == []
  end

  test "a subscriber that exits is forgotten" do
    collector = Collector.start!()
    assert Map.has_key?(sync().subscribers, collector)
    ref = Process.monitor(collector)
    Process.unlink(collector)
    Process.exit(collector, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}
    refute Map.has_key?(sync().subscribers, collector)
  end
end
