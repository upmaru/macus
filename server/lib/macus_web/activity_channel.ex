defmodule MacusWeb.ActivityChannel do
  @moduledoc """
  The `activity:TARGET` topic on `/live` (`MacusWeb.LiveSocket`): the
  executions that the caller may see at exOS, from its own observer
  (`Macus.Live.Activity`), read-only.

  The topic exists only while agents use exOS. On the direct route a join is
  answered with `unmatched topic`, as for any topic that does not exist.

  Joining needs a bearer credential that may read its executions at exOS, which
  takes `incus.read`, and the target this Macus runs. Every other join is
  refused with `unauthorized` before anything is asked of exOS. A certificate
  names no caller that exOS knows, so it is not enough.

  Every payload carries `"v" => 1`. An execution is `%{"execution_id",
  "stage", "sequence"}`, `sequence` being the journal sequence of the
  transition to that stage. One that was not submitted also has the `"reason"`,
  if it is known (`Macus.ExOS.Executions.reasons/0`). Lists are ordered by
  sequence.

  The join reply is `%{"sequence" => sequence, "executions" => list}`, or
  `%{"pending" => true}` before the first view, or `%{"unavailable" =>
  reason}`. After that the channel pushes:

    * `upsert`: `%{"sequence" => sequence, "executions" => list}`, executions
      that are new or changed. No transition is pushed twice. One can be left
      out only when a later stage of the same execution is already known;
    * `remove`: `%{"sequence" => sequence, "executions" => ids}`, executions
      that exOS no longer shows the caller;
    * `unavailable`: `%{"reason" => reason}`. The view held so far must be
      discarded. `activity_gap` says that exOS removed entries which the view
      may have missed, `exos_unavailable` that exOS does not answer, and
      `execution_forbidden` that exOS lets the caller read nothing now, which
      can also be a caller without executions. It is asked again by itself.

  The first view after `unavailable` or `pending` is pushed as `upsert` with
  every execution and `"complete" => true`: it replaces the view. An execution
  that it lacks is not shown any more, and its outcome is not known here. That
  is no reason to submit anything again.

  When the credential may no longer read, or agents go back to the direct route,
  `unavailable` with `not_permitted` is pushed and the channel closes.

  Client events other than join, leave and heartbeat are refused.
  """

  use Phoenix.Channel

  alias Macus.Live
  alias Macus.Live.{Activity, Subscription}

  @impl true
  def join(topic, _payload, socket) do
    key = {token_id(socket.assigns[:bearer]), topic}

    with :ok <- Activity.authorize(key),
         {:ok, subscription} <-
           Live.subscribe(Activity, key, subscriber: MacusWeb.LiveSocket.subscriber(socket)) do
      socket = assign(socket, subscription: subscription, shown: shown(subscription.current))
      {:ok, reply(subscription.current), socket}
    else
      {:error, :no_topic} -> {:error, %{reason: "unmatched topic"}}
      {:error, :not_permitted} -> {:error, %{reason: "unauthorized"}}
      {:error, _} -> {:error, %{reason: "unavailable"}}
    end
  end

  # No token has an empty ID, so a caller without one is refused by the store.
  defp token_id(%{claims: %{"token_id" => id}}) when is_binary(id), do: id
  defp token_id(_bearer), do: ""

  @impl true
  def handle_in(_event, _payload, socket),
    do: {:reply, {:error, %{reason: "not_allowed"}}, socket}

  @impl true
  def handle_info(message, %{assigns: %{subscription: subscription}} = socket) do
    case Subscription.accept(subscription, message) do
      {:ok, subscription, entry} ->
        socket |> assign(:subscription, subscription) |> push_entry(entry) |> continue(entry)

      :ignore ->
        if Subscription.down?(subscription, message),
          do: observer_down(socket, subscription),
          else: {:noreply, socket}
    end
  end

  # The observer exited: what it held is no longer current. A new one starts
  # from `pending`, and its first view is pushed whole.
  defp observer_down(socket, subscription) do
    push(socket, "unavailable", payload(%{"reason" => "observer_restarted"}))
    socket = assign(socket, :shown, nil)

    case Live.resubscribe(subscription) do
      {:ok, %{current: entry} = subscription} ->
        socket |> assign(:subscription, subscription) |> push_entry(entry) |> continue(entry)

      {:error, _} ->
        {:stop, :normal, socket}
    end
  end

  defp continue(socket, {:unavailable, reason}) do
    if reason == Activity.not_permitted(),
      do: {:stop, :normal, socket},
      else: {:noreply, socket}
  end

  defp continue(socket, _entry), do: {:noreply, socket}

  # `shown` is the map the client holds as current, or nil when it holds
  # nothing current.
  defp push_entry(%{assigns: %{shown: nil}} = socket, {:value, view}) do
    push(socket, "upsert", payload(Map.put(view(view), "complete", true)))
    assign(socket, :shown, view.executions)
  end

  defp push_entry(%{assigns: %{shown: shown}} = socket, {:value, view}) do
    changed = Map.reject(view.executions, fn {id, execution} -> shown[id] == execution end)
    gone = Enum.sort(Map.keys(shown) -- Map.keys(view.executions))

    if changed != %{}, do: push(socket, "upsert", payload(view(%{view | executions: changed})))

    if gone != [],
      do: push(socket, "remove", payload(%{"sequence" => view.sequence, "executions" => gone}))

    assign(socket, :shown, view.executions)
  end

  defp push_entry(socket, {:unavailable, reason}) do
    push(socket, "unavailable", payload(%{"reason" => reason}))
    assign(socket, :shown, nil)
  end

  defp push_entry(socket, :pending), do: assign(socket, :shown, nil)

  defp shown({:value, view}), do: view.executions
  defp shown(_entry), do: nil

  defp reply({:value, view}), do: payload(view(view))
  defp reply({:unavailable, reason}), do: payload(%{"unavailable" => reason})
  defp reply(:pending), do: payload(%{"pending" => true})

  defp view(%{sequence: sequence, executions: executions}) do
    list = executions |> Map.values() |> Enum.sort_by(& &1.sequence) |> Enum.map(&execution/1)
    %{"sequence" => sequence, "executions" => list}
  end

  defp execution(%{id: id, stage: stage, sequence: sequence, reason: reason}) do
    execution = %{"execution_id" => id, "stage" => stage, "sequence" => sequence}
    if reason, do: Map.put(execution, "reason", reason), else: execution
  end

  defp payload(map), do: Map.put(map, "v", 1)
end
