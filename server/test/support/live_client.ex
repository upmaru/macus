defmodule Macus.TestSupport.LiveClient do
  @moduledoc """
  A Phoenix Channels V2 client for `/live/websocket` over Mint.WebSocket
  and TLS 1.3, pinned to the gateway certificate, as a native client
  connects: an optional client certificate and an optional bearer token in
  the `Sec-WebSocket-Protocol` header.
  """

  @doc """
  Opens a socket. Options: `:identity` (`%{certfile, keyfile}`), `:token`,
  `:query` (default `"vsn=2.0.0"`) and `:headers`. Returns `{:ok, ws}` after
  a 101, or `{:error, status}`.
  """
  def connect(port, pin, opts \\ []) do
    {:ok, conn} =
      Mint.HTTP.connect(:https, "127.0.0.1", port,
        protocols: [:http1],
        mode: :passive,
        transport_opts: tls_opts(pin, opts[:identity])
      )

    headers =
      Keyword.get(opts, :headers, []) ++
        case opts[:token] do
          nil ->
            []

          token ->
            [
              {"sec-websocket-protocol",
               "phoenix, base64url.bearer.phx." <> Base.encode64(token, padding: false)}
            ]
        end

    path = "/live/websocket?" <> Keyword.get(opts, :query, "vsn=2.0.0")
    {:ok, conn, ref} = Mint.WebSocket.upgrade(:wss, conn, path, headers)
    {conn, status, headers, data} = upgrade_response(conn, ref, [])

    if status == 101 do
      {:ok, conn, websocket} = Mint.WebSocket.new(conn, ref, status, headers)
      {:ok, decode(%{conn: conn, ref: ref, websocket: websocket, frames: [], ref_id: 0}, data)}
    else
      Mint.HTTP.close(conn)
      {:error, status}
    end
  end

  @doc "TLS options pinning `pin`, presenting `identity` when given."
  def tls_opts(pin, identity) do
    [
      versions: [:"tlsv1.3"],
      verify: :verify_peer,
      cacerts: [pin],
      verify_fun: {&pinned/3, pin},
      server_name_indication: :disable
    ] ++
      case identity do
        nil -> []
        %{certfile: certfile, keyfile: keyfile} -> [certfile: certfile, keyfile: keyfile]
      end
  end

  defp pinned(certificate, {:bad_cert, _}, pin) do
    if :public_key.pkix_encode(:OTPCertificate, certificate, :otp) == pin,
      do: {:valid, pin},
      else: {:fail, :not_pinned}
  end

  defp pinned(_certificate, {:extension, _}, pin), do: {:unknown, pin}
  defp pinned(_certificate, _event, pin), do: {:valid, pin}

  @doc "Sends `[join_ref, ref, topic, event, payload]` and returns `{ws, ref}`."
  def push(ws, topic, event, payload \\ %{}, join_ref \\ nil) do
    ref = Integer.to_string(ws.ref_id + 1)

    ws =
      send_frame(
        %{ws | ref_id: ws.ref_id + 1},
        {:text, Jason.encode!([join_ref, ref, topic, event, payload])}
      )

    {ws, ref}
  end

  @doc """
  Sends a binary push (the V2 serializer's binary frame, kind 0) and waits
  for its `phx_reply`: `{ws, status, response}`.
  """
  def call_binary(ws, topic, event, data, join_ref \\ "") do
    ref = Integer.to_string(ws.ref_id + 1)

    frame =
      <<0, byte_size(join_ref), byte_size(ref), byte_size(topic), byte_size(event),
        join_ref::binary, ref::binary, topic::binary, event::binary, data::binary>>

    ws = send_frame(%{ws | ref_id: ws.ref_id + 1}, {:binary, frame})
    await_reply(ws, ref)
  end

  @doc "Sends `text` as one text frame, verbatim."
  def send_text(ws, text), do: send_frame(ws, {:text, text})

  @doc "Waits for the next `count` frames, which must be text: `{ws, texts}`."
  def receive_texts(ws, count) do
    {ws, frames} = frames(ws, count)
    {ws, for({:text, text} <- frames, do: text)}
  end

  @doc "Sends a message and waits for its `phx_reply`: `{ws, status, response}`."
  def call(ws, topic, event, payload \\ %{}, join_ref \\ nil) do
    {ws, ref} = push(ws, topic, event, payload, join_ref)
    await_reply(ws, ref)
  end

  defp await_reply(ws, ref) do
    {ws, [{:text, text}]} = frames(ws, 1)

    case Jason.decode!(text) do
      [_join_ref, ^ref, _topic, "phx_reply", %{"status" => status, "response" => response}] ->
        {ws, status, response}

      _other ->
        await_reply(ws, ref)
    end
  end

  @doc """
  Waits up to `timeout` ms for the server to close the socket: `{:closed,
  code}` for a close frame, `{:closed, :connection}` when the connection
  ends without one, or `:open`.
  """
  def await_close(ws, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    await_close_until(ws, deadline)
  end

  defp await_close_until(ws, deadline) do
    case Enum.find(ws.frames, &match?({:close, _, _}, &1)) do
      {:close, code, _reason} ->
        {:closed, code}

      nil ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining <= 0 do
          :open
        else
          case Mint.WebSocket.recv(ws.conn, 0, remaining) do
            {:ok, conn, responses} ->
              data = for {:data, ref, data} <- responses, ref == ws.ref, into: "", do: data
              await_close_until(decode(%{ws | conn: conn, frames: []}, data), deadline)

            {:error, _conn, reason, _responses} ->
              if timeout?(reason), do: :open, else: {:closed, :connection}
          end
        end
    end
  end

  defp timeout?(%Mint.TransportError{reason: :timeout}), do: true
  defp timeout?(reason), do: reason == :timeout

  @doc "Closes the socket from the client."
  def close(ws) do
    with {:ok, _websocket, data} <- Mint.WebSocket.encode(ws.websocket, {:close, 1000, ""}),
         do: Mint.WebSocket.stream_request_body(ws.conn, ws.ref, data)

    Mint.HTTP.close(ws.conn)
    :ok
  end

  defp upgrade_response(conn, ref, acc) do
    {:ok, conn, responses} = Mint.WebSocket.recv(conn, 0, 5_000)
    acc = acc ++ responses

    if Enum.any?(acc, &match?({:done, ^ref}, &1)) or
         Enum.any?(acc, &match?({:status, ^ref, status} when status != 101, &1)) do
      [status] = for {:status, ^ref, status} <- acc, do: status
      headers = for {:headers, ^ref, headers} <- acc, header <- headers, do: header
      data = for {:data, ^ref, data} <- acc, into: "", do: data
      {conn, status, headers, data}
    else
      upgrade_response(conn, ref, acc)
    end
  end

  defp decode(ws, ""), do: ws

  defp decode(ws, data) do
    {:ok, websocket, frames} = Mint.WebSocket.decode(ws.websocket, data)
    %{ws | websocket: websocket, frames: ws.frames ++ frames}
  end

  defp send_frame(ws, frame) do
    {:ok, websocket, data} = Mint.WebSocket.encode(ws.websocket, frame)
    {:ok, conn} = Mint.WebSocket.stream_request_body(ws.conn, ws.ref, data)
    %{ws | conn: conn, websocket: websocket}
  end

  defp frames(%{frames: frames} = ws, count) when length(frames) >= count do
    {taken, rest} = Enum.split(frames, count)
    {%{ws | frames: rest}, taken}
  end

  defp frames(ws, count) do
    {:ok, conn, responses} = Mint.WebSocket.recv(ws.conn, 0, 5_000)
    data = for {:data, ref, data} <- responses, ref == ws.ref, into: "", do: data
    frames(decode(%{ws | conn: conn}, data), count)
  end
end
