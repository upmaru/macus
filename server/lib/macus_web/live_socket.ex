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

  When the socket process starts it claims a slot in `Macus.Live.Sockets`,
  recording its certificate for `Macus.Live.Revocation`, and registers its
  bearer credential with `Macus.Auth.Streams`; if either fails it closes at
  once. Revoking either credential closes the socket with code 1008.
  """

  use Phoenix.Socket

  channel "runtime", MacusWeb.RuntimeChannel
  channel "instances", MacusWeb.InstancesChannel
  channel "instance:*", MacusWeb.InstanceChannel
  channel "access", MacusWeb.AccessChannel

  alias Macus.Auth.{Bearer, Streams}
  alias Macus.Live.Sockets
  alias Macus.Proxy.Trust

  @revoke :macus_live_revoked

  @doc "Tells the socket process `pid` to close because a credential was revoked."
  @spec revoke(pid()) :: :ok
  def revoke(pid) do
    send(pid, @revoke)
    :ok
  end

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
        {:ok, assign(socket, bearer: bearer, certificate: certificate)}
      else
        {:error, :capacity}
      end
    else
      _ -> :error
    end
  end

  @impl true
  def id(_socket), do: nil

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

  defoverridable init: 1, handle_info: 2

  # Runs in the socket process, which holds the slot and the stream
  # registration for its life.
  @impl true
  def init({_state, %{assigns: assigns}} = arg) do
    with :ok <- Sockets.claim(assigns.certificate),
         :ok <- register(assigns.bearer) do
      super(arg)
    else
      _ -> {:stop, :normal, {1008, "refused"}, arg}
    end
  end

  @impl true
  def handle_info(@revoke, state),
    do: {:stop, {:shutdown, :revoked}, {1008, "credential revoked"}, state}

  # `Macus.Auth.Streams.Watcher` ends a revoked bearer credential's streams
  # with this exit, which arrives as a message when the connection traps
  # exits.
  def handle_info({:EXIT, _from, {:shutdown, :credential_revoked}}, state),
    do: {:stop, {:shutdown, :revoked}, {1008, "credential revoked"}, state}

  def handle_info(message, state), do: super(message, state)

  defp register(nil), do: :ok

  defp register(%{credential: credential, expires_at: expires_at}),
    do: Streams.register(credential, expires_at)
end
