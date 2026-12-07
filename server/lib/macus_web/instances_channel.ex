defmodule MacusWeb.InstancesChannel do
  @moduledoc """
  The `instances` topic on `/live` (`MacusWeb.LiveSocket`): every instance
  in every project, from the instances observer (`Macus.Live.Instances`),
  read-only.

  Joining needs a client certificate that gateway trust grants the `incus`
  scope, as `/1.0` does. A socket admitted by a bearer credential alone, or
  whose certificate is held only as `docker` (which the socket counts as no
  certificate), is refused before anything is observed, so no Incus request
  is made.

  Every payload carries `"v" => 1`. An instance is `%{"project", "name",
  "type", "status", "image"}`, `type` being `"container"` or
  `"virtual-machine"` and `image` the image description or `nil`. Lists are
  ordered by project and name.

  The join reply is `%{"instances" => list}`, or `%{"pending" => true}`
  before the first list, or `%{"unavailable" => reason}`. After that the
  channel pushes:

    * `upsert`: `%{"instances" => list}`, instances that are new or
      changed;
    * `remove`: `%{"instances" => [%{"project", "name"}]}`, instances that
      are gone;
    * `unavailable`: `%{"reason" => reason}`, such as `incus_closed` while
      Incus is closed to clients. The list held so far is no longer
      current.

  The first list after `unavailable` or `pending` is pushed as `upsert`
  with every instance and `"complete" => true`: it replaces the list,
  dropping instances that went away meanwhile.

  Client events other than join, leave and heartbeat are refused.
  """

  use Phoenix.Channel

  alias Macus.Live
  alias Macus.Live.Subscription

  @impl true
  def join("instances", _payload, socket) do
    with %{fingerprint: _} <- socket.assigns[:certificate] do
      case Live.subscribe(Macus.Live.Instances, :instances,
             subscriber: MacusWeb.LiveSocket.subscriber(socket)
           ) do
        {:ok, subscription} ->
          socket = assign(socket, subscription: subscription, shown: shown(subscription.current))
          {:ok, reply(subscription.current), socket}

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
        socket = push_entry(socket, entry)
        {:noreply, assign(socket, :subscription, subscription)}

      :ignore ->
        if Subscription.down?(subscription, message),
          do: observer_down(socket, subscription),
          else: {:noreply, socket}
    end
  end

  # The observer exited: what it held is no longer current. A new one
  # starts from `pending`, and its first list is pushed whole.
  defp observer_down(socket, subscription) do
    push(socket, "unavailable", payload(%{"reason" => "observer_restarted"}))
    socket = assign(socket, :shown, nil)

    case Live.resubscribe(subscription) do
      {:ok, subscription} ->
        socket = push_entry(socket, subscription.current)
        {:noreply, assign(socket, :subscription, subscription)}

      {:error, _} ->
        {:stop, :normal, socket}
    end
  end

  # `shown` is the map the client holds as current, or nil when it holds
  # nothing current.
  defp push_entry(%{assigns: %{shown: nil}} = socket, {:value, instances}) do
    push(socket, "upsert", payload(%{"instances" => list(instances), "complete" => true}))
    assign(socket, :shown, instances)
  end

  defp push_entry(%{assigns: %{shown: shown}} = socket, {:value, instances}) do
    changed =
      for {key, instance} <- instances,
          Map.get(shown, key) != instance,
          into: %{},
          do: {key, instance}

    gone = for {key, _} <- shown, not Map.has_key?(instances, key), do: key

    if changed != %{}, do: push(socket, "upsert", payload(%{"instances" => list(changed)}))

    if gone != [] do
      removed =
        for {project, name} <- Enum.sort(gone), do: %{"project" => project, "name" => name}

      push(socket, "remove", payload(%{"instances" => removed}))
    end

    assign(socket, :shown, instances)
  end

  defp push_entry(socket, {:unavailable, reason}) do
    push(socket, "unavailable", payload(%{"reason" => reason}))
    assign(socket, :shown, nil)
  end

  defp push_entry(socket, :pending), do: assign(socket, :shown, nil)

  defp shown({:value, instances}), do: instances
  defp shown(_entry), do: nil

  defp reply({:value, instances}), do: payload(%{"instances" => list(instances)})
  defp reply({:unavailable, reason}), do: payload(%{"unavailable" => reason})
  defp reply(:pending), do: payload(%{"pending" => true})

  defp list(instances), do: instances |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))

  defp payload(map), do: Map.put(map, "v", 1)
end
