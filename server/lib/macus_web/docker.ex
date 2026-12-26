defmodule MacusWeb.Docker do
  @moduledoc """
  Ordinary Docker Engine HTTP on the endpoint (design decision 4 of
  `add-docker-engine`): the Docker paths that
  `Opsmaru.Containers.Docker.CowboyHandler` hands to its fallback reach
  this plug before the router. It admits the request again from the
  certificate the TLS handshake proved (`Macus.Docker.admit/2`), puts the
  resolved peer in `conn.private[:opsmaru_containers_peer]`, so the Plug
  and raw paths see identical identity and register under the same key,
  and calls `Opsmaru.Containers.Docker.Plug`. An admitted request may stay
  silent until its own limit (`Macus.Docker.response_limits/0`,
  `Macus.Gateway.DockerIdle`).

  Other paths, and every path while Docker is not served (the gateway on
  `ssl`), pass through to the router untouched.
  """

  @behaviour Plug

  import Plug.Conn

  alias Macus.Docker.Mutations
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

    admit_options = Keyword.get(opts, :admit, [])
    admission = Macus.Docker.admit(der, admit_options)
    options = plug_options()

    case admission do
      {:ok, _peer} ->
        :ok = Macus.Gateway.DockerIdle.cover(conn, Docker.Plug.response_timeout(conn, options))

        if Mutations.route?(conn.method, conn.request_path) do
          case Mutations.run(options.stream, fn remaining ->
                 # Read readiness and trust again after waiting for another
                 # mutation. In particular, do not admit a revoked peer.
                 admission = Macus.Docker.admit(der, admit_options)
                 respond(conn, admission, der, started, %{options | stream: remaining})
               end) do
            {:ok, result} ->
              result

            :busy ->
              refuse(conn, 503, "Docker engine is busy", der, started)
          end
        else
          respond(conn, admission, der, started, options)
        end

      result ->
        respond(conn, result, der, started, options)
    end
  end

  defp respond(conn, {:ok, peer}, _der, _started, options) do
    Macus.Proxy.AccessLog.put_docker_peer(peer.fingerprint)

    conn
    |> put_private(:opsmaru_containers_peer, peer)
    |> Docker.Plug.call(options)
    |> halt()
  end

  defp respond(conn, {:error, status, message}, der, started, _options),
    do: refuse(conn, status, message, der, started)

  defp respond(conn, :not_served, _der, _started, _options), do: conn

  defp refuse(conn, status, message, der, started) do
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
  end

  defp plug_options do
    :persistent_term.get({__MODULE__, :options}, nil) ||
      (fn ->
         options =
           Docker.Plug.init(
             [host: Macus.Docker, relay_registry: Macus.Docker.registry()] ++
               Macus.Docker.response_limits()
           )

         :persistent_term.put({__MODULE__, :options}, options)
         options
       end).()
  end
end
