defmodule Macus.Docker.ReadinessTest do
  use ExUnit.Case, async: true

  alias Macus.Docker.Readiness

  defp snapshot(ttl) do
    %{
      target: :target,
      dialer: :dialer,
      shares: [],
      capabilities: %{expires_at: System.monotonic_time(:millisecond) + ttl}
    }
  end

  # An observer that counts its calls and answers from a script.
  defp start!(script, opts \\ []) do
    calls = :counters.new(1, [])
    name = :"readiness_#{System.unique_integer([:positive])}"

    observe = fn ->
      n = :counters.get(calls, 1) + 1
      :counters.add(calls, 1, 1)
      script.(n)
    end

    start_supervised!(
      {Readiness, Keyword.merge([name: name, observe: observe, failure_ttl: 200], opts)}
    )

    {name, calls}
  end

  test "a refresh that a put or an invalidation made obsolete stores nothing" do
    test = self()

    {name, calls} =
      start!(fn n ->
        send(test, {:observing, n})
        Process.sleep(200)
        {:ok, Map.put(snapshot(5_000), :from, {:refresh, n})}
      end)

    # A put while a refresh runs: the refresh's result is discarded and its
    # waiter gets the lifecycle's snapshot.
    waiter = Task.async(fn -> Readiness.check(name, 2_000) end)
    assert_receive {:observing, 1}
    :ok = Readiness.put(name, Map.put(snapshot(5_000), :from, :lifecycle))
    assert {:ok, %{from: :lifecycle}} = Task.await(waiter)
    Process.sleep(250)
    assert {:ok, %{from: :lifecycle}, true} = Readiness.current(name)
    assert :counters.get(calls, 1) == 1

    # An invalidation while a refresh runs: that refresh cannot restore a
    # snapshot; a new one observes again.
    :ok = Readiness.invalidate(name)
    assert_receive {:observing, 2}
    :ok = Readiness.invalidate(name)
    assert Readiness.current(name) == :none
    assert_receive {:observing, 3}, 1_000
    Process.sleep(250)
    assert {:ok, %{from: {:refresh, 3}}, true} = Readiness.current(name)
  end

  test "an engine failure in a Docker exchange invalidates the snapshot" do
    {name, calls} = start!(fn _ -> {:ok, snapshot(5_000)} end, exchange_events: true)
    assert {:ok, _} = Readiness.check(name)
    stop = [:opsmaru_containers, :docker, :exchange, :stop]

    :telemetry.execute(stop, %{}, %{reason: :not_found})
    assert {:ok, _, true} = Readiness.current(name)

    :telemetry.execute(stop, %{}, %{reason: :upstream_failed})
    Process.sleep(50)
    assert :counters.get(calls, 1) == 2
  end

  test "a fresh snapshot answers without observing; an expired one refreshes once" do
    {name, calls} = start!(fn _ -> {:ok, snapshot(150)} end)

    assert {:ok, _} = Readiness.check(name)
    assert {:ok, _} = Readiness.check(name)
    assert :counters.get(calls, 1) == 1

    Process.sleep(200)
    assert {:ok, _snapshot, false} = Readiness.current(name)
    assert {:ok, _} = Readiness.check(name)
    assert :counters.get(calls, 1) == 2
  end

  test "concurrent callers wait on one refresh" do
    {name, calls} =
      start!(fn _ ->
        Process.sleep(200)
        {:ok, snapshot(10_000)}
      end)

    results =
      1..20
      |> Enum.map(fn _ -> Task.async(fn -> Readiness.check(name) end) end)
      |> Task.await_many()

    assert Enum.all?(results, &match?({:ok, _}, &1))
    assert :counters.get(calls, 1) == 1
  end

  test "a stopped engine is named, remembered briefly and observed again after" do
    {name, calls} =
      start!(fn
        n when n < 3 -> {:error, :engine_stopped}
        _ -> {:ok, snapshot(10_000)}
      end)

    assert Readiness.check(name) == {:error, :engine_stopped}
    assert Readiness.check(name) == {:error, :engine_stopped}
    assert :counters.get(calls, 1) == 1

    Process.sleep(250)
    assert Readiness.check(name) == {:error, :engine_stopped}
    Process.sleep(250)
    assert {:ok, _} = Readiness.check(name)
    assert :counters.get(calls, 1) == 3
  end

  test "an engine stopped while the snapshot is fresh costs one request" do
    stopped = :atomics.new(1, [])

    {name, calls} =
      start!(fn _ ->
        if :atomics.get(stopped, 1) == 1,
          do: {:error, :engine_stopped},
          else: {:ok, snapshot(10_000)}
      end)

    assert {:ok, _} = Readiness.check(name)
    # The engine stops outside Macus; the next dial fails and invalidates.
    :atomics.put(stopped, 1, 1)
    Readiness.invalidate(name)

    assert Readiness.check(name) == {:error, :engine_stopped}
    assert Readiness.current(name) == :none
    assert :counters.get(calls, 1) == 2
  end

  test "a crashing or raising observer is engine_not_ready, and the cache keeps working" do
    {name, _calls} =
      start!(
        fn
          1 -> raise "boom"
          2 -> exit(:boom)
          _ -> {:ok, snapshot(10_000)}
        end,
        failure_ttl: 1
      )

    assert Readiness.check(name) == {:error, :engine_not_ready}
    Process.sleep(5)
    assert Readiness.check(name) == {:error, :engine_not_ready}
    Process.sleep(5)
    assert {:ok, _} = Readiness.check(name)
  end

  test "without the process, readers fail fast" do
    assert Readiness.check(:no_such_readiness, 100) == {:error, :unavailable}
    assert Readiness.current(:no_such_readiness) == :none
  end

  test "clear and put follow lifecycle changes" do
    {name, calls} = start!(fn _ -> {:error, :engine_missing} end)
    assert Readiness.check(name) == {:error, :engine_missing}

    :ok = Readiness.put(name, snapshot(10_000))
    assert {:ok, _} = Readiness.check(name)
    :ok = Readiness.clear(name)
    assert Readiness.current(name) == :none
    assert :counters.get(calls, 1) == 1
  end
end
