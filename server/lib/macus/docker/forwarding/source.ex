defmodule Macus.Docker.Forwarding.Source do
  @moduledoc false

  alias Macus.Docker.{Engine, State}
  alias Macus.Docker.Forwarding.Inventory
  alias Opsmaru.Containers.Docker.{EngineRequest, HTTP}
  alias Opsmaru.Containers.Transport
  alias Opsmaru.Containers.Transport.{ExecBridge, Stream}

  @open_timeout 5_000
  @stream_timeout 3_600_000
  @event_timeout @stream_timeout - 10_000
  # dockerd flushes its headers before it registers the subscriber. Replay
  # its bounded event history to cover that window without trusting the Mac
  # and guest clocks to agree.
  @events "/events?since=1&filters=%7B%22type%22%3A%5B%22container%22%5D%7D"

  def policy(config) do
    case State.load(config.state, config.uid) do
      {:ok, %{enabled: true, forward_ports: true}} -> :enabled
      {:ok, _} -> :disabled
      {:error, _} -> {:error, :invalid_state}
    end
  end

  def context(config), do: Engine.forwarding_context(config, @stream_timeout)

  def snapshot(config, expected) do
    with :enabled <- policy(config),
         {:ok, %{identity: ^expected} = context} <- context(config),
         {:ok, 200, data} <-
           EngineRequest.json(context, "GET", "/containers/json", nil, now() + @open_timeout),
         {:ok, inventory} <- Inventory.parse(data),
         {:ok, %{identity: ^expected}} <- context(config) do
      {:ok, inventory}
    else
      _ -> {:error, :inventory_unavailable}
    end
  end

  def events(context, notify) do
    open = now() + @open_timeout

    with {:ok, stream} <- Transport.dial(context.dialer, context.target, open) do
      try do
        with :ok <- HTTP.send_head(stream, "GET", @events, [], :none, open),
             {:ok, %{status: 200} = response} <- HTTP.receive_head(stream, "GET", open) do
          notify.(:ready)
          read_events(%{response | deadline: now() + @event_timeout}, notify, "")
        else
          _ -> {:error, :event_subscription_failed}
        end
      after
        Stream.close(stream)
      end
    end
  end

  def dial(context, port, deadline),
    do:
      Transport.dial(
        {ExecBridge, [helper: context.helper, loopback_port: port, keepalive_interval: 30_000]},
        context.target,
        deadline
      )

  # dockerd emits newline-delimited JSON, independently of its HTTP chunks.
  # A partial record never counts as an event and has a bounded buffer.
  defp read_events(response, notify, pending) do
    case HTTP.next(response) do
      {:ok, bytes, response} ->
        case :binary.split(pending <> bytes, "\n", [:global]) do
          [tail] when byte_size(tail) <= 65_536 ->
            read_events(response, notify, tail)

          records ->
            {tail, complete} = List.pop_at(records, -1)

            if byte_size(tail) <= 65_536 and
                 Enum.all?(complete, &(byte_size(&1) <= 65_536)) do
              if Enum.any?(complete, &(&1 != "")), do: notify.(:changed)
              read_events(response, notify, tail)
            else
              {:error, :invalid_event}
            end
        end

      _ ->
        {:error, :event_subscription_lost}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
