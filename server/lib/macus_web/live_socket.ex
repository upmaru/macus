defmodule MacusWeb.LiveSocket do
  @moduledoc """
  The `/live` socket (`Macus.Live`): Phoenix Channels over WebSocket only,
  at `/live/websocket`.

  ## Connect

  A socket is admitted with a bearer credential, a client certificate that
  gateway trust grants the `incus` scope, or both:

    * the bearer token travels in the `Sec-WebSocket-Protocol` header
      (Phoenix's `auth_token`), never in the URL. A connection whose query
      carries anything but the protocol version `vsn` is refused, so a
      token in the URL is never accepted, and a token that does not verify
      refuses the connection even with a trusted certificate;
    * the certificate is the TLS peer certificate (`peer_data`), resolved
      with `Macus.Proxy.Trust.lookup/4` and the `incus` scope, as
      `Macus.Proxy.Host` resolves it. A certificate trust does not hold, or
      holds only as `docker`, counts as none.

  With neither, the upgrade is refused with 403 before any topic exists. A
  request with an `Origin` header is refused too: the clients are native,
  and a browser page must not open a socket with a certificate the browser
  presents. An admitted client that finds every socket slot taken
  (`Macus.Live.Sockets`) is refused with 503 instead (`refused/2`), so it
  can tell a temporary limit, worth retrying, from refused credentials.
  Credentials are checked first: a caller without them learns nothing
  about the slots.

  ## Lifetime

  Every admitted socket gets a unique id (`id/1`, `"live_socket:"` and 16
  random bytes), so Phoenix subscribes its process to that id and a
  `"disconnect"` broadcast to it (`disconnect/1`) closes it. One id per
  socket, not per credential, because a socket can be admitted with a
  bearer credential, a certificate or both, and Phoenix allows one id.

  When the socket process starts it claims a slot in `Macus.Live.Sockets`,
  recording its id and certificate for `Macus.Live.Revocation`, and
  registers its bearer credential with `Macus.Auth.Streams`, with
  `disconnect/1` as the way to close it; if either fails it closes at once.
  Revoking either credential broadcasts `"disconnect"` to the socket's id,
  which closes it normally (code 1000), the way Phoenix closes any
  disconnected socket. A client cannot tell revocation from the close code;
  its reconnect is refused with 403.
  """

  use Phoenix.Socket

  channel "runtime", MacusWeb.RuntimeChannel
  channel "instances", MacusWeb.InstancesChannel
  channel "instance:*", MacusWeb.InstanceChannel
  channel "access", MacusWeb.AccessChannel
  channel "activity:*", MacusWeb.ActivityChannel

  alias Macus.Auth.{Bearer, Streams}
  alias Macus.Live.Sockets
  alias Macus.Proxy.Trust

  @doc """
  Closes the socket with id `id` (`id/1`), wherever it runs, with Phoenix's
  `"disconnect"` broadcast. Returns `:ok` once broadcast, whether or not a
  socket still has the id.
  """
  @spec disconnect(String.t()) :: :ok | {:error, term()}
  def disconnect("live_socket:" <> _ = id),
    do: MacusWeb.Endpoint.broadcast(id, "disconnect", %{})

  @doc """
  Names the client of `socket` in the observer log (`Macus.Live.Observer`):
  the certificate it was admitted with, or else the principal of its
  bearer credential.
  """
  @spec subscriber(Phoenix.Socket.t()) :: String.t()
  def subscriber(%Phoenix.Socket{assigns: assigns}) do
    case assigns do
      %{certificate: %{fingerprint: fingerprint}} -> "certificate " <> fingerprint
      %{bearer: %{principal: principal}} -> "bearer credential of " <> principal
      _ -> "unknown client"
    end
  end

  @doc false
  # `check_origin`: called only for a request with an `Origin` header.
  def origin?(_uri), do: false

  @doc false
  # The WebSocket transport's `error_handler`: `connect/3` returns
  # `{:error, :capacity}` only for an admitted client that found every slot
  # taken.
  @spec refused(Plug.Conn.t(), term()) :: Plug.Conn.t()
  def refused(conn, :capacity), do: Plug.Conn.send_resp(conn, 503, "")
  def refused(conn, _reason), do: Plug.Conn.send_resp(conn, 403, "")

  @impl true
  def connect(params, socket, connect_info) do
    with [] <- Map.keys(params) -- ["vsn"],
         {:ok, bearer} <- bearer(connect_info[:auth_token]),
         certificate = certificate(connect_info[:peer_data]),
         true <- bearer != nil or certificate != nil do
      if Sockets.available?() do
        {:ok, assign(socket, socket_id: new_id(), bearer: bearer, certificate: certificate)}
      else
        {:error, :capacity}
      end
    else
      _ -> :error
    end
  end

  @impl true
  def id(socket), do: socket.assigns.socket_id

  defp new_id,
    do: "live_socket:" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  defp bearer(nil), do: {:ok, nil}

  defp bearer(token) do
    case Bearer.verify(token) do
      {:ok, verified} -> {:ok, verified}
      {:error, _} -> :error
    end
  end

  defp certificate(%{ssl_cert: der}) when is_binary(der) do
    with {:ok, store} <- Macus.Proxy.store(),
         {:ok, entry} <- Trust.lookup(store, der, DateTime.utc_now(), "incus") do
      %{fingerprint: entry["fingerprint"], certificate: der}
    else
      _ -> nil
    end
  end

  defp certificate(_peer_data), do: nil

  defoverridable init: 1

  # Runs in the socket process, which holds the slot and the stream
  # registration for its life. Phoenix offers no hook in that process, and
  # `connect/3` runs before it exists, so a slot claimed there would belong
  # to the wrong process and race other connects. Phoenix subscribes the
  # process to its id first (`super/1`), so a revocation that finds the slot
  # or the registration always reaches a subscribed socket.
  @impl true
  def init({_state, %{id: id, assigns: assigns}} = arg) do
    {:ok, state} = super(arg)

    with :ok <- Sockets.claim(id, assigns.certificate),
         :ok <- register(id, assigns.bearer) do
      {:ok, state}
    else
      _ -> {:stop, :normal, {1008, "refused"}, state}
    end
  end

  defp register(_id, nil), do: :ok

  defp register(id, %{credential: credential, expires_at: expires_at}),
    do: Streams.register(credential, expires_at, close: fn -> disconnect(id) end)
end
