defmodule Macus.TestSupport.LiveFixtureSource do
  @moduledoc """
  A `Macus.Live.Source` driven by the test. `init/2` reports
  `{:source_started, key, observer, at}` to `opts[:test]`, and answers with
  `opts[:init]` (a function of the start count returning `:ok`, `:raise`,
  `{:error, reason}`, `{:value, value}` or `:wait`, which waits for the
  message `:start`, default `:ok`).
  Sending `{:emit, result}` to the observer returns `result` from
  `handle_info/2`, where `:raise` raises and `:exit` exits. `terminate/1`
  reports `{:source_stopped, key, at}`. Each `at` is the monotonic time in
  milliseconds.
  """

  @behaviour Macus.Live.Source

  @impl true
  def topic(key), do: "fixture:#{key}"

  @impl true
  def init(key, opts) do
    test = Keyword.fetch!(opts, :test)
    count = Keyword.fetch!(opts, :starts) |> :counters.get(1)
    :counters.add(Keyword.fetch!(opts, :starts), 1, 1)
    send(test, {:source_started, key, self(), System.monotonic_time(:millisecond)})
    state = %{key: key, test: test}

    case Keyword.get(opts, :init, fn _ -> :ok end).(count) do
      :ok ->
        {:ok, state}

      :raise ->
        raise "init failed"

      {:error, reason} ->
        {:error, reason}

      {:value, value} ->
        {:value, value, state}

      :wait ->
        receive do: (:start -> {:ok, state})
    end
  end

  @impl true
  def handle_info({:emit, :raise}, _state), do: raise("boom")
  def handle_info({:emit, :exit}, _state), do: exit(:boom)
  def handle_info({:emit, {kind, payload}}, state), do: {kind, payload, state}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(state),
    do: send(state.test, {:source_stopped, state.key, System.monotonic_time(:millisecond)})
end
