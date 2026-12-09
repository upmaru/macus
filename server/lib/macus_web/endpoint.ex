defmodule MacusWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :macus

  # Code reloading can be explicitly enabled under the
  # :code_reloader configuration of your endpoint.
  if code_reloading? do
    plug Phoenix.CodeReloader
  end

  # The read-only live channel (`Macus.Live`). WebSocket only: long polling
  # would be polling by another name. The bearer token comes in the
  # subprotocol header, never the URL, and the TLS peer certificate in
  # `peer_data`. 64 KiB client frames, 60 s without a heartbeat.
  # `auth_token` is a socket option: Phoenix overrides a transport's own.
  socket "/live", MacusWeb.LiveSocket,
    auth_token: true,
    websocket: [
      connect_info: [:peer_data],
      check_origin: {MacusWeb.LiveSocket, :origin?, []},
      error_handler: {MacusWeb.LiveSocket, :refused, []},
      max_frame_size: 65_536,
      timeout: 60_000
    ],
    longpoll: false

  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  # Each protocol boundary owns body framing, authentication and upgrades.
  # Do not consume Incus, Docker or MCP bytes in a shared parser. Docker's
  # paths are dispatched before the router while Docker is served.
  plug MacusWeb.Docker
  plug MacusWeb.Router
end
