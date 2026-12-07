defmodule MacusWeb.InstanceChannel do
  @moduledoc """
  The `instance:PROJECT:NAME` topics on `/live` (`MacusWeb.LiveSocket`):
  one instance's processes, addresses and resource use, from its instance
  observer (`Macus.Live.Instance`), read-only.

  Joining needs a client certificate that gateway trust grants the `incus`
  scope, as `/1.0` does: joining makes the server exec inside the instance,
  which neither a bearer credential alone nor a `docker` certificate may
  cause. Such a join is refused before anything is observed, so no exec is
  started. A topic whose names are not 1 to 255 bytes of printable ASCII
  without `/` (and, for the instance, without `:`) is refused with
  `invalid_topic`; one that would make more than eight instances watched at
  once is refused with `watch_limit`, and existing subscriptions continue.

  Every payload carries `"v" => 1`. The join reply is
  `%{"snapshot" => snapshot}`, `%{"pending" => true}` or
  `%{"unavailable" => reason}`. After that the channel pushes `snapshot`
  (`%{"snapshot" => snapshot}`, the whole snapshot each time it changes)
  and `unavailable` (`%{"reason" => reason}`: the last snapshot is no
  longer current). The snapshot is described in `Macus.Live.Instance`.

  Client events other than join, leave and heartbeat are refused.
  """

  use Phoenix.Channel

  alias Macus.Live
  alias Macus.Live.Instance
  alias Macus.Live.Subscription

  @impl true
  def join(topic, _payload, socket) do
    with {:certificate, %{fingerprint: _}} <- {:certificate, socket.assigns[:certificate]},
         {:ok, key} <- Instance.key(topic) do
      case Live.subscribe(Instance, key,
             limit: Instance.max_watched(),
             subscriber: MacusWeb.LiveSocket.subscriber(socket)
           ) do
        {:ok, subscription} ->
          {:ok, reply(subscription.current), assign(socket, :subscription, subscription)}

        {:error, :limit} ->
          {:error, %{reason: "watch_limit"}}

        {:error, _} ->
          {:error, %{reason: "unavailable"}}
      end
    else
      {:certificate, _} -> {:error, %{reason: "unauthorized"}}
      :error -> {:error, %{reason: "invalid_topic"}}
    end
  end

  @impl true
  def handle_in(_event, _payload, socket),
    do: {:reply, {:error, %{reason: "not_allowed"}}, socket}

  @impl true
  def handle_info(message, %{assigns: %{subscription: subscription}} = socket) do
    case Subscription.accept(subscription, message) do
      {:ok, subscription, entry} ->
        push_entry(socket, entry)
        {:noreply, assign(socket, :subscription, subscription)}

      :ignore ->
        if Subscription.down?(subscription, message),
          do: observer_down(socket, subscription),
          else: {:noreply, socket}
    end
  end

  # The observer exited: the snapshot shown is no longer current.
  defp observer_down(socket, subscription) do
    push(socket, "unavailable", payload(%{"reason" => "observer_restarted"}))

    case Live.resubscribe(subscription) do
      {:ok, subscription} ->
        push_entry(socket, subscription.current)
        {:noreply, assign(socket, :subscription, subscription)}

      {:error, _} ->
        {:stop, :normal, socket}
    end
  end

  defp push_entry(socket, {:value, snapshot}),
    do: push(socket, "snapshot", payload(%{"snapshot" => snapshot}))

  defp push_entry(socket, {:unavailable, reason}),
    do: push(socket, "unavailable", payload(%{"reason" => reason}))

  defp push_entry(_socket, :pending), do: :ok

  defp reply({:value, snapshot}), do: payload(%{"snapshot" => snapshot})
  defp reply({:unavailable, reason}), do: payload(%{"unavailable" => reason})
  defp reply(:pending), do: payload(%{"pending" => true})

  defp payload(map), do: Map.put(map, "v", 1)
end
