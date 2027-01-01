defmodule Macus.TestSupport.AccessCollector do
  @moduledoc false
  # A subscriber of Macus.Live.AccessLog in its own process, as a channel is,
  # with itself as its socket: it keeps the join reply and every batch in
  # the order they came.

  alias Macus.Live.AccessLog

  @doc "Starts and subscribes a collector, linked to the caller."
  def start!(transport \\ nil) do
    test = self()

    pid =
      spawn_link(fn ->
        {:ok, initial, _ref} = AccessLog.subscribe(transport || self(), "collector")
        send(test, {:collector, self(), :subscribed})
        loop(%{initial: initial, batches: [], overrun: false})
      end)

    receive do
      {:collector, ^pid, :subscribed} -> pid
    after
      2_000 -> raise "the collector did not subscribe"
    end
  end

  @doc "The join reply's records."
  def initial(pid), do: get(pid, :initial)

  @doc "The batches pushed so far, oldest first."
  def batches(pid), do: Enum.reverse(get(pid, :batches))

  @doc "Every record pushed so far, in order."
  def lines(pid), do: Enum.concat(batches(pid))

  @doc "Whether the collector was told it fell behind."
  def overrun?(pid), do: get(pid, :overrun)

  @doc "Waits until `fun` holds for the pushed records, and returns them."
  def await(pid, fun, timeout \\ 3_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    await_until(pid, fun, deadline)
  end

  defp await_until(pid, fun, deadline) do
    lines = lines(pid)

    cond do
      fun.(lines) ->
        lines

      System.monotonic_time(:millisecond) > deadline ->
        raise ExUnit.AssertionError,
          message: "pushed records never matched:\n" <> Enum.join(lines, "\n")

      true ->
        Process.sleep(20)
        await_until(pid, fun, deadline)
    end
  end

  defp get(pid, key) do
    ref = make_ref()
    send(pid, {:get, self(), ref, key})

    receive do
      {^ref, value} -> value
    after
      2_000 -> raise "the collector did not answer"
    end
  end

  defp loop(state) do
    receive do
      {AccessLog, :records, lines} ->
        loop(%{state | batches: [lines | state.batches]})

      {AccessLog, :overrun} ->
        loop(%{state | overrun: true})

      {:DOWN, _ref, :process, _pid, _reason} ->
        loop(state)

      {:get, from, ref, key} ->
        send(from, {ref, Map.fetch!(state, key)})
        loop(state)
    end
  end
end
