defmodule MacusWeb.RuntimeChannel do
  @moduledoc """
  The `runtime` topic on `/live` (`MacusWeb.LiveSocket`): the runtime
  observer's value (`Macus.Live.Runtime`), read-only.

  Joining needs a bearer credential with `runtime.read`. A socket admitted
  by certificate alone is refused before anything is observed.

  Every payload carries `"v" => 1`. The join reply is the current value,
  `%{"status" => ..., "incus" => ...}` (see `Macus.Live.Runtime`), or
  `%{"pending" => true}` before the first status, or `%{"unavailable" =>
  reason}`. After that the channel pushes:

    * `status`: the value, each time it changes;
    * `unavailable`: `%{"reason" => reason}` when the runtime cannot be
      observed. Nothing earlier is current until the next `status`.

  Client events other than join, leave and heartbeat are refused.
  """

  use Phoenix.Channel

  alias Macus.Live
  alias Macus.Live.Subscription

  @impl true
  def join("runtime", _payload, socket) do
    with %{scopes: scopes} when is_list(scopes) <- socket.assigns[:bearer],
         true <- "runtime.read" in scopes do
      case Live.subscribe(Macus.Live.Runtime, :runtime,
             subscriber: MacusWeb.LiveSocket.subscriber(socket)
           ) do
        {:ok, subscription} ->
          {:ok, reply(subscription.current), assign(socket, :subscription, subscription)}

        {:error, _} ->
          {:error, %{reason: "unavailable"}}
      end
    else
      _ -> {:error, %{reason: "unauthorized"}}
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

  # The observer exited: what it held is no longer current. A new one
  # starts from `pending`, and its first status is pushed when it comes.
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

  defp push_entry(socket, {:value, value}), do: push(socket, "status", payload(value))

  defp push_entry(socket, {:unavailable, reason}),
    do: push(socket, "unavailable", payload(%{"reason" => reason}))

  defp push_entry(_socket, :pending), do: :ok

  defp reply({:value, value}), do: payload(value)
  defp reply({:unavailable, reason}), do: payload(%{"unavailable" => reason})
  defp reply(:pending), do: payload(%{"pending" => true})

  defp payload(map), do: Map.put(map, "v", 1)
end
