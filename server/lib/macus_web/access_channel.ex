defmodule MacusWeb.AccessChannel do
  @moduledoc """
  The `access` topic on `/live` (`MacusWeb.LiveSocket`): the gateway access
  records as they are written (`Macus.Live.AccessLog`), read-only.

  Joining needs the owner-local credential: the bearer credential whose
  principal is `#{"macus-local-cli"}`, which `macus start` writes to the
  owner-private `STATE/server/local-cli.token`. Whoever can read that token
  can read the log file itself. A certificate of either scope and every
  other bearer credential, whatever its scopes, are refused, so a remote
  client never learns what other callers do.

  Every payload carries `"v" => 1`. The join reply is `%{"records" =>
  [...]}`, the most recent records, oldest first. After that the channel
  pushes `records` with each batch of new ones. A record is the JSON object
  of its line in `gateway-access.log`, byte for byte (see
  `Macus.Proxy.AccessLog.line/5`), and pushes repeat no record of the join
  reply. A record the log dropped is a gap in `SEQ` and `dropped_before` on
  the next record. A subscriber that falls behind has its channel closed
  and can rejoin, as do subscribers when `Macus.Live.AccessLog` restarts.

  Client events other than join, leave and heartbeat are refused.
  """

  use Phoenix.Channel

  alias Macus.Live.AccessLog

  @local_principal "macus-local-cli"

  @doc "The principal of the owner-local credential."
  def local_principal, do: @local_principal

  @impl true
  def join("access", _payload, socket) do
    case socket.assigns[:bearer] do
      %{principal: @local_principal} ->
        case AccessLog.subscribe(socket.transport_pid, MacusWeb.LiveSocket.subscriber(socket)) do
          {:ok, lines, ref} -> {:ok, payload(lines), assign(socket, :access, ref)}
          {:error, _} -> {:error, %{reason: "unavailable"}}
        end

      _ ->
        {:error, %{reason: "unauthorized"}}
    end
  end

  @impl true
  def handle_in(_event, _payload, socket),
    do: {:reply, {:error, %{reason: "not_allowed"}}, socket}

  @impl true
  def handle_info({AccessLog, :records, lines}, socket) do
    push(socket, "records", payload(lines))
    {:noreply, socket}
  end

  def handle_info({AccessLog, :overrun}, socket),
    do: {:stop, {:shutdown, :overrun}, socket}

  # The records process restarted and no longer knows this subscriber:
  # the client rejoins and is given the records it holds then.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{assigns: %{access: ref}} = socket),
    do: {:stop, {:shutdown, :access_restarted}, socket}

  def handle_info(_message, socket), do: {:noreply, socket}

  # Each line is already the record's JSON object; it is sent as written.
  defp payload(lines),
    do: %{"v" => 1, "records" => Enum.map(lines, &Jason.Fragment.new/1)}
end
