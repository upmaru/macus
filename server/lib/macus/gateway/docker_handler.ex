defmodule Macus.Gateway.DockerHandler do
  @moduledoc """
  The Docker dispatch on the gateway listener (design decision 4 of
  `add-docker-engine`), mounted as the `fallback` of
  `Opsmaru.Incus.Gateway.CowboyHandler` while the gateway runs on `teals`:

  1. `Opsmaru.Incus.Gateway.CowboyHandler` (native SFTP and NBD upgrades)
  2. this handler, for Docker's paths (`Macus.Docker.docker_path?/1`)
  3. `Plug.Cowboy.Handler` with `MacusWeb.Endpoint`, for everything else

  For a Docker path it reads the certificate the TLS handshake proved
  (`:cowboy_req.cert/1`) and admits the request (`Macus.Docker.admit/2`):
  an enrolled certificate with the `docker` scope and a fresh engine
  snapshot. A request without one never reaches the library; it gets a
  Docker-shaped 403 or a 503 naming the engine's state. An admitted
  request goes to `Opsmaru.Containers.Docker.CowboyHandler` with the
  resolved peer as `host_peer`, so its raw relays register under that
  peer in `Macus.Docker.Relays` and revocation ends them; requests that
  handler does not take reach `MacusWeb.Docker` through the endpoint,
  which resolves the same peer for `Docker.Plug`.

  Results are wrapped so Cowboy's `upgrade/4,5` and `terminate/3` reach the
  handler that answered, as the Incus handler does for its fallback.
  """

  @behaviour :cowboy_handler

  @doc "The handler options the gateway mounts it with."
  def options do
    %{
      plug: {Plug.Cowboy.Handler, {MacusWeb.Endpoint, []}},
      docker: Opsmaru.Containers.Docker.CowboyHandler
    }
  end

  @impl true
  def init(req, opts) do
    {plug, plug_opts} = Map.fetch!(opts, :plug)

    if Macus.Docker.docker_path?(req.path) do
      started = System.monotonic_time()
      der = der(:cowboy_req.cert(req))

      case Macus.Docker.admit(der, Map.get(opts, :admit, [])) do
        {:ok, peer} ->
          docker = Map.fetch!(opts, :docker)

          docker_opts = %{
            host: Macus.Docker,
            fallback: {plug, plug_opts},
            host_peer: peer,
            relay_registry: Macus.Docker.registry()
          }

          wrap(docker, docker.init(req, docker_opts))

        {:error, status, message} ->
          {address, port} = :cowboy_req.peer(req)
          req = reply(req, status, message)
          refused(req.method, address, port, der, status, started)
          {:ok, req, :refused}

        :not_served ->
          wrap(plug, plug.init(req, plug_opts))
      end
    else
      wrap(plug, plug.init(req, plug_opts))
    end
  end

  @doc false
  # The access record of a request refused before the library: never its
  # path, as the libraries record refusals.
  def refused(method, address, port, der, status, started) do
    Macus.Proxy.AccessLog.docker_refused(
      %{
        method: method,
        path: nil,
        peer_address: address,
        peer_port: port,
        peer_fingerprint: der && Base.encode16(:crypto.hash(:sha256, der), case: :lower),
        status: status
      },
      started
    )
  end

  defp der(der) when is_binary(der), do: der
  defp der(_), do: nil

  defp wrap(handler, {:ok, req, state}), do: {:ok, req, {:delegate, handler, state}}

  defp wrap(handler, {protocol, req, state}),
    do: {__MODULE__, req, {protocol, handler, state}}

  defp wrap(handler, {protocol, req, state, upgrade_opts}),
    do: {__MODULE__, req, {protocol, handler, state}, upgrade_opts}

  @doc false
  def upgrade(req, env, __MODULE__, {protocol, handler, state}),
    do: protocol.upgrade(req, env, handler, state)

  @doc false
  def upgrade(req, env, __MODULE__, {protocol, handler, state}, opts),
    do: protocol.upgrade(req, env, handler, state, opts)

  @impl true
  def terminate(reason, req, {:delegate, handler, state}) do
    if function_exported?(handler, :terminate, 3),
      do: handler.terminate(reason, req, state),
      else: :ok
  end

  def terminate(_reason, _req, _state), do: :ok

  defp reply(req, status, message) do
    :cowboy_req.reply(
      status,
      %{"content-type" => "application/json"},
      Jason.encode!(%{message: message}),
      req
    )
  end
end
