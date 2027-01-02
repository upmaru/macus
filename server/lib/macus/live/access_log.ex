defmodule Macus.Live.AccessLog do
  @moduledoc """
  The live records of the `access` topic (`MacusWeb.AccessChannel`): the
  most recent access records, and batches of new ones for the channels
  joined to the topic.

  `Macus.Proxy.AccessLog` hands this process every line it writes
  (`publish/1`), after writing it: the same JSON object, with exactly the
  record's documented keys, under the same redaction. A record the log
  drops is never formatted and never reaches this process, so subscribers
  see it as a gap in `SEQ` and as `dropped_before` on the next record, as
  a reader of the file does. Publishing is a message send that waits for
  nothing, so recording never holds up an exchange.

  This process keeps the last #{200} records for the join reply
  (`subscribe/2`) and, while any channel is subscribed, sends new records
  in batches of at most #{200} records, at most #{100} ms after the first
  one, so a burst of exchanges is one frame. A channel that subscribes
  while a batch is pending is given that batch's records in its reply, and
  the batch goes to the channels already subscribed first, so no record is
  missed or sent twice.

  Before each batch, a subscriber whose channel and socket processes
  together hold #{16} or more messages is dropped and told to close its
  channel (`{#{inspect(__MODULE__)}, :overrun}`): its client sees the
  topic fail and can rejoin. Its socket is left to the transport's send
  timeout, as for every topic. A subscriber never slows the log or this
  process.
  """

  use GenServer

  require Logger

  @ring 200
  @batch 200
  @batch_ms 100
  @max_queued 16

  @doc false
  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Publishes a written access line. Never waits and never fails: without
  this process the line is not published.
  """
  @spec publish(String.t()) :: :ok
  def publish(line) when is_binary(line) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> send(pid, {:record, line})
    end

    :ok
  end

  @doc """
  Subscribes the calling channel process, whose socket process is
  `transport`, and returns the most recent records, oldest first, with a
  monitor of this process. New records then arrive as
  `{#{inspect(__MODULE__)}, :records, lines}`. `subscriber` names the
  client in the log. The subscription ends when the calling process exits.

  This process forgets its subscribers if it restarts, so a `DOWN` for the
  returned monitor ends the subscription: the caller must close its
  channel, and its client rejoins.
  """
  @spec subscribe(pid(), String.t()) ::
          {:ok, [String.t()], reference()} | {:error, :unavailable}
  def subscribe(transport, subscriber) when is_pid(transport) and is_binary(subscriber) do
    with pid when is_pid(pid) <- Process.whereis(__MODULE__),
         ref = Process.monitor(pid),
         {:ok, lines} <- call(pid, ref, {:subscribe, self(), transport, subscriber}) do
      {:ok, lines, ref}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp call(pid, ref, request) do
    GenServer.call(pid, request)
  catch
    :exit, _ ->
      Process.demonitor(ref, [:flush])
      {:error, :unavailable}
  end

  @doc "The most records kept for a join reply."
  def ring_size, do: @ring

  @doc "The most records in one batch."
  def batch_size, do: @batch

  @doc "The longest a record waits for its batch, in milliseconds."
  def batch_ms, do: @batch_ms

  @doc "The messages a subscriber's channel and socket may hold before it is dropped."
  def max_queued, do: @max_queued

  @impl true
  def init(:ok) do
    {:ok,
     %{
       ring: :queue.new(),
       ring_count: 0,
       pending: [],
       pending_count: 0,
       timer: nil,
       subscribers: %{}
     }}
  end

  @impl true
  def handle_call({:subscribe, channel, transport, subscriber}, _from, state) do
    # The pending batch goes to those already subscribed; the reply holds it.
    state = flush(state)

    subscribers =
      Map.put(state.subscribers, channel, {Process.monitor(channel), transport, subscriber})

    {:reply, {:ok, :queue.to_list(state.ring)}, %{state | subscribers: subscribers}}
  end

  @impl true
  def handle_info({:record, line}, state) do
    state = remember(state, line)

    cond do
      state.subscribers == %{} -> {:noreply, state}
      state.pending_count + 1 >= @batch -> {:noreply, flush(add(state, line))}
      true -> {:noreply, schedule(add(state, line))}
    end
  end

  def handle_info(:flush, state), do: {:noreply, flush(%{state | timer: nil})}

  def handle_info({:DOWN, ref, :process, channel, _reason}, state) do
    case state.subscribers do
      %{^channel => {^ref, _, _}} ->
        {:noreply, %{state | subscribers: Map.delete(state.subscribers, channel)}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp remember(%{ring_count: @ring} = state, line) do
    {_, ring} = :queue.out(state.ring)
    %{state | ring: :queue.in(line, ring)}
  end

  defp remember(state, line),
    do: %{state | ring: :queue.in(line, state.ring), ring_count: state.ring_count + 1}

  defp add(state, line),
    do: %{state | pending: [line | state.pending], pending_count: state.pending_count + 1}

  defp schedule(%{timer: nil} = state),
    do: %{state | timer: Process.send_after(self(), :flush, @batch_ms)}

  defp schedule(state), do: state

  defp flush(%{pending: []} = state), do: cancel(state)

  defp flush(state) do
    batch = Enum.reverse(state.pending)

    subscribers =
      Map.filter(state.subscribers, fn {channel, {ref, transport, subscriber}} ->
        case queued(channel) + queued(transport) do
          queued when queued >= @max_queued ->
            Process.demonitor(ref, [:flush])

            Logger.warning(
              "Live access subscriber #{subscriber} disconnected: #{queued} messages queued for its client"
            )

            send(channel, {__MODULE__, :overrun})

            false

          _ ->
            send(channel, {__MODULE__, :records, batch})
            true
        end
      end)

    cancel(%{state | pending: [], pending_count: 0, subscribers: subscribers})
  end

  defp cancel(%{timer: nil} = state), do: state

  defp cancel(state) do
    Process.cancel_timer(state.timer)

    receive do
      :flush -> :ok
    after
      0 -> :ok
    end

    %{state | timer: nil}
  end

  defp queued(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, length} -> length
      nil -> 0
    end
  end
end
