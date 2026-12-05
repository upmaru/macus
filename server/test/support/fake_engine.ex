defmodule Macus.TestSupport.FakeEngine do
  @moduledoc """
  A scripted dockerd behind a test dialer: a Cowboy listener on loopback
  that answers `/_ping`, `/version` (API 1.24 to 1.57) and a few versioned
  routes, reached through `Macus.TestSupport.FakeEngine.Dialer` instead of
  an Incus exec. Every request is reported to `observer` as
  `{:engine, method, path, body}`.
  """

  def start!(observer) do
    ref = {__MODULE__, make_ref()}
    dispatch = :cowboy_router.compile([{:_, [{:_, __MODULE__.Handler, %{observer: observer}}]}])

    {:ok, _} =
      :cowboy.start_clear(ref, %{socket_opts: [ip: {127, 0, 0, 1}, port: 0]}, %{
        env: %{dispatch: dispatch}
      })

    ExUnit.Callbacks.on_exit(fn -> :cowboy.stop_listener(ref) end)
    %{port: :ranch.get_port(ref), ref: ref}
  end

  @doc "The dialer for a running fake engine; `:down` makes every dial fail."
  def dialer(%{port: port}, observer \\ nil),
    do: {__MODULE__.Dialer, %{port: port, observer: observer}}

  defmodule Dialer do
    @moduledoc false
    @behaviour Opsmaru.Containers.Transport
    @behaviour Opsmaru.Containers.Transport.Stream

    alias Opsmaru.Containers.Transport.Stream

    @impl Opsmaru.Containers.Transport
    def dial(_target, %{port: port} = options, _deadline) do
      if options[:observer], do: send(options[:observer], :engine_dial)

      case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000) do
        {:ok, socket} -> {:ok, %Stream{adapter: __MODULE__, handle: socket}}
        error -> error
      end
    end

    @impl Opsmaru.Containers.Transport.Stream
    def recv(socket, limit, deadline) do
      case Process.delete({__MODULE__, socket}) do
        rest when is_binary(rest) -> split(socket, rest, limit)
        nil -> read(socket, limit, deadline)
      end
    end

    defp read(socket, limit, deadline) do
      timeout = max(deadline - System.monotonic_time(:millisecond), 0)

      case :gen_tcp.recv(socket, 0, timeout) do
        {:ok, data} -> split(socket, data, limit)
        {:error, :closed} -> :eof
        error -> error
      end
    end

    # One reader per stream: bytes past `limit` wait for the next recv.
    defp split(_socket, data, limit) when byte_size(data) <= limit, do: {:ok, data}

    defp split(socket, data, limit) do
      <<head::binary-size(limit), rest::binary>> = data
      Process.put({__MODULE__, socket}, rest)
      {:ok, head}
    end

    @impl Opsmaru.Containers.Transport.Stream
    def send(socket, bytes, _deadline), do: :gen_tcp.send(socket, bytes)

    @impl Opsmaru.Containers.Transport.Stream
    def shutdown_write(socket, _deadline), do: :gen_tcp.shutdown(socket, :write)

    @impl Opsmaru.Containers.Transport.Stream
    def close(socket), do: :gen_tcp.close(socket)
  end

  defmodule Handler do
    @moduledoc false

    def init(req, state) do
      {:ok, body, req} = :cowboy_req.read_body(req)
      send(state.observer, {:engine, req.method, req.path, body})
      {:ok, reply(req.method, req.path, body, req), state}
    end

    defp reply("GET", "/_ping", _body, req), do: text(req, "OK")
    defp reply("HEAD", "/_ping", _body, req), do: text(req, "")

    defp reply("GET", "/version", _body, req), do: json(req, 200, version())
    defp reply("GET", "/v1.57/version", _body, req), do: json(req, 200, version())

    defp reply("GET", "/v1.57/containers/json", _body, req),
      do: json(req, 200, [%{"Id" => "abc", "Names" => ["/web"]}])

    defp reply("POST", "/v1.57/containers/create", body, req),
      do: json(req, 201, %{"Id" => "def", "Warnings" => [], "Echo" => Jason.decode!(body)})

    defp reply(_method, _path, _body, req), do: json(req, 404, %{"message" => "page not found"})

    defp version,
      do: %{"ApiVersion" => "1.57", "MinAPIVersion" => "1.24", "Version" => "29.10.0"}

    defp text(req, body),
      do:
        :cowboy_req.reply(
          200,
          %{"content-type" => "text/plain", "api-version" => "1.57"},
          body,
          req
        )

    defp json(req, status, body),
      do:
        :cowboy_req.reply(
          status,
          %{"content-type" => "application/json", "api-version" => "1.57"},
          Jason.encode!(body),
          req
        )
  end
end
