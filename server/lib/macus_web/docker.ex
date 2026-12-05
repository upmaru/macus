defmodule MacusWeb.Docker do
  @moduledoc """
  Ordinary Docker Engine HTTP on the endpoint (design decision 4 of
  `add-docker-engine`): the Docker paths that
  `Opsmaru.Containers.Docker.CowboyHandler` hands to its fallback reach
  this plug before the router. It admits the request again from the
  certificate the TLS handshake proved (`Macus.Docker.admit/2`), puts the
  resolved peer in `conn.private[:opsmaru_containers_peer]`, so the Plug
  and raw paths see identical identity and register under the same key,
  and calls `Opsmaru.Containers.Docker.Plug`.

  Other paths, and every path while Docker is not served (the gateway on
  `ssl`), pass through to the router untouched.
  """

  @behaviour Plug

  import Plug.Conn

  alias Opsmaru.Containers.Docker

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    if Macus.Docker.docker_path?(conn.request_path) do
      serve(conn, opts)
    else
      conn
    end
  end

  defp serve(conn, opts) do
    started = System.monotonic_time()

    der =
      case get_peer_data(conn) do
        %{ssl_cert: der} when is_binary(der) -> der
        _ -> nil
      end

    case Macus.Docker.admit(der, Keyword.get(opts, :admit, [])) do
      {:ok, peer} ->
        Macus.Proxy.AccessLog.put_docker_peer(peer.fingerprint)

        conn
        |> put_private(:opsmaru_containers_peer, peer)
        |> Docker.Plug.call(plug_options())
        |> halt()

      {:error, status, message} ->
        %{port: port} = get_peer_data(conn)

        conn =
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, Jason.encode!(%{message: message}))
          |> halt()

        Macus.Gateway.DockerHandler.refused(
          conn.method,
          conn.remote_ip,
          port,
          der,
          status,
          started
        )

        conn

      :not_served ->
        conn
    end
  end

  defp plug_options do
    :persistent_term.get({__MODULE__, :options}, nil) ||
      (fn ->
         options = Docker.Plug.init(host: Macus.Docker, relay_registry: Macus.Docker.registry())
         :persistent_term.put({__MODULE__, :options}, options)
         options
       end).()
  end
end
