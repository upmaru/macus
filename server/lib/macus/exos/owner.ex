defmodule Macus.ExOS.Owner do
  @moduledoc """
  Prepares the owner's execution view for the private client. Sends nothing.
  No control route or live topic uses it yet. Policy requests remain internal
  to `Macus.ExOS.Policy`, and the host journal is not an owner view.

  Only the control router marks the connection after checking the peer UID.
  Never take a path, scope or target from the request. A waiting item must
  come from exOS's snapshot, never from the owner or an agent. The relay must
  still check the pending plan, withdrawal and owner decision before sending.
  """

  alias Macus.{Configuration, Store}
  alias Macus.ExOS.{Agent, Client, Preview}

  @view ["approvals.decide", "journal.read"]
  @denied {:error, :not_permitted}

  @type action :: :executions | :activity | :journal | {:preview | :decision, map()}

  @doc """
  Returns the identity to sign and the exact core route to which it applies.
  The decision body is for the decision relay to construct, never to forward.
  """
  @spec prepare(Plug.Conn.t(), Client.t(), action()) ::
          {:ok, Client.caller(), Client.request()} | {:error, :not_permitted}
  def prepare(conn, client, action) do
    with true <- control?(conn, client),
         {method, path, scopes} <- route(action),
         true <- method == "GET" or conn.method == "POST" do
      {:ok, caller(scopes), %{api: :core, method: method, path: path}}
    else
      _ -> @denied
    end
  end

  @doc "The owner's activity join. The socket upgrade itself carries no scopes."
  @spec join(Plug.Conn.t(), Client.t()) ::
          {:ok, String.t(), Client.caller()} | {:error, :not_permitted}
  def join(conn, client) do
    if control?(conn, client),
      do: {:ok, "activity:" <> client.target, caller(@view)},
      else: @denied
  end

  defp control?(
         %Plug.Conn{
           path_info: ["control" | _],
           private: %{macus_store: %Store{state: state, uid: uid}},
           req_headers: headers
         },
         %Client{owner_uid: uid, socket: socket}
       ) do
    socket == Configuration.exos_socket(state) and
      not Enum.any?(headers, fn {name, _} -> String.downcase(name, :ascii) == "authorization" end)
  end

  defp control?(_, _), do: false

  defp route(:executions), do: {"GET", "/executions", @view}
  defp route(:activity), do: {"GET", "/activity", @view}
  defp route(:journal), do: {"GET", "/journal", ["journal.read"]}

  defp route({action, item}) when action in [:preview, :decision] do
    if Preview.waiting?(item) do
      case action do
        :preview ->
          {"GET", "/journal/#{item["sequence"]}/content", ["approvals.decide"]}

        :decision ->
          {"POST", "/executions/#{item["execution_id"]}/approvals", ["approvals.decide"]}
      end
    end
  end

  defp route(_), do: @denied

  defp caller(scopes), do: %{principal: Agent.owner_principal(), scopes: scopes, api_version: "1"}
end
