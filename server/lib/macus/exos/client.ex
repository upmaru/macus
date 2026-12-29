defmodule Macus.ExOS.Client do
  @moduledoc """
  Signed requests to exOS over the daemon's private `exos.sock`.

  The server is the only exOS client. Each call opens its own connection,
  signs one request for a caller Macus has authenticated, sends it once and
  reads the answer in the calling process.

  ## What the caller supplies

  `new/3` takes trusted configuration: the state, the signing key, and the
  gateway, host, target and domain the appliance seed names. A request names an
  API, never a host. `:core` is `<domain>`, `:incus` is `incus.<domain>` and
  `:docker` is `docker.<domain>`, and that one name is both signed and sent, so
  the exOS router's choice always agrees with the signature. The client's own
  `Host`, `exos-*` headers and credentials are removed (`Macus.ExOS.Headers`).

  ## Sent at most once

  Nothing here retries. An error says what is known about the request:
  `:not_sent` means no byte of it was written, `:unknown` that exOS may have
  acted on it. A caller must report `:unknown` as such and never send the
  request again.

  ## Bodies

  A body of a known length up to 4 MiB is read first and its digest signed
  with the request. A larger one, or one of unknown length, is refused with
  `:streaming_unavailable` before anything is opened, until such uploads have
  passed through the packaged router to a provider that verifies them
  (upmaru/exos#71). Only a check of these uploads sets `:streamed_bodies`.

  Such a body is sent in chunks as it is read and ends with the signed end
  record. If it ends early, runs past its declared length or fails, the
  connection closes without the record, so exOS discards it. An answer that
  arrives before the body is complete stops the upload the same way.

  ## Deadlines

  `timeout_ms` is the caller's remaining budget and covers everything up to
  the response headers. The signed deadline is never later, unless the request
  has a `lifetime_ms`: exOS may then act on it for that long, up to five
  minutes, whether or not the caller still waits. `next/2` takes its own limit
  for each later part of a response, which may stay open for hours;
  `request/4` keeps one deadline for the whole exchange.
  """

  alias Macus.{Configuration, PrivatePath}
  alias Macus.ExOS.{Error, Headers, Key, Signer}

  @inline_limit 4_194_304
  # The longest lifetime the contract admits.
  @max_lifetime 300_000
  @part 65_536
  @header_limit 65_536
  @response_limit 16 * 1_048_576
  @socket_events [:tcp, :tcp_closed, :tcp_error]
  @labels %{core: "", incus: "incus.", docker: "docker."}
  @domain ~r/\A(?=.{1,240}\z)[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*\z/

  @enforce_keys [:socket, :owner_uid, :key, :gateway, :audience, :target, :domain]
  defstruct @enforce_keys ++ [streamed_bodies: false]

  @type t :: %__MODULE__{
          socket: String.t(),
          owner_uid: non_neg_integer(),
          key: Key.t(),
          gateway: String.t(),
          audience: String.t(),
          target: String.t(),
          domain: String.t(),
          streamed_bodies: boolean()
        }

  @type api :: :core | :incus | :docker

  @typedoc """
  Who asked, as Macus authenticated them. `tls_client_sha256`, `api_version`
  and `generation` are signed when present.
  """
  @type caller :: %{
          required(:principal) => String.t(),
          required(:scopes) => [String.t()],
          optional(:tls_client_sha256) => String.t(),
          optional(:api_version) => String.t(),
          optional(:generation) => non_neg_integer()
        }

  @typedoc """
  A body still to be read: its declared length, if known, and a function that
  returns the next bytes. The function runs in the calling process.
  """
  @type reader ::
          (-> {:more, binary(), reader()} | {:done, binary()} | {:error, term()})
  @type body :: binary() | {:stream, non_neg_integer() | nil, reader()}

  @type request :: %{
          required(:api) => api(),
          required(:method) => String.t(),
          required(:path) => String.t(),
          optional(:headers) => [{String.t(), String.t()}],
          optional(:body) => body(),
          optional(:lifetime_ms) => 1..300_000 | nil
        }

  defmodule Response do
    @moduledoc "A complete exOS response."
    @enforce_keys [:status, :headers, :body]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            status: 200..599,
            headers: [{String.t(), String.t()}],
            body: binary()
          }
  end

  defmodule Exchange do
    @moduledoc "One response being read. Only the process that opened it can use it."
    @derive {Inspect, only: [:status]}
    @enforce_keys [:conn, :ref]
    defstruct [:conn, :ref, :spare, :status, :headers, :failed, parts: [], done: false]

    @type t :: %__MODULE__{}
  end

  @doc """
  The client for a state's `exos.sock`. Required options: `:key`, `:gateway`,
  `:audience`, `:target` and `:domain`. `:streamed_bodies` (`false`) sends the
  bodies that are otherwise refused. Nothing is opened.
  """
  @spec new(Configuration.t(), non_neg_integer(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def new(%Configuration{} = state, uid, opts) when is_integer(uid) and uid >= 0 do
    socket = Configuration.exos_socket(state)
    fields = Map.new([socket: socket, owner_uid: uid] ++ opts)

    with %{key: %Key{}, domain: domain} <- fields,
         true <- is_binary(domain) and Regex.match?(@domain, domain),
         # The longest path a macOS socket address holds.
         true <- byte_size(socket) <= 103 do
      {:ok, struct!(__MODULE__, fields)}
    else
      _ -> failure(:invalid_request, :not_sent)
    end
  end

  @doc "The canonical host of an API, the only host ever signed or sent for it."
  @spec host(t(), api()) :: String.t()
  def host(%__MODULE__{domain: domain}, api), do: Map.fetch!(@labels, api) <> domain

  @doc """
  Sends one request and returns the whole response, up to 16 MiB. Options:
  `:timeout_ms` (15 s) for the complete exchange.
  """
  @spec request(t(), caller(), request(), keyword()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def request(client, caller, request, opts \\ []) do
    deadline = now() + Keyword.get(opts, :timeout_ms, 15_000)

    with {:ok, exchange} <- start(client, caller, request, deadline) do
      try do
        collect(exchange, deadline, [], 0)
      after
        close(exchange)
      end
    end
  end

  @doc """
  Sends one request and returns once exOS has answered with its status and
  headers. Read the body with `next/2` and always `close/1` the exchange.
  Options: `:timeout_ms` (15 s) until the headers arrive.
  """
  @spec open(t(), caller(), request(), keyword()) :: {:ok, Exchange.t()} | {:error, Error.t()}
  def open(client, caller, request, opts \\ []),
    do: start(client, caller, request, now() + Keyword.get(opts, :timeout_ms, 15_000))

  @doc "The next part of the response body, `:done` at its end."
  @spec next(Exchange.t(), non_neg_integer()) ::
          {:ok, binary(), Exchange.t()} | :done | {:error, Error.t()}
  def next(%Exchange{} = exchange, timeout_ms), do: read(exchange, now() + timeout_ms)

  @doc "Closes the connection. Closing twice is harmless."
  @spec close(Exchange.t()) :: :ok
  def close(%Exchange{conn: conn, spare: spare}) do
    # Drops what the runtime still holds of a body. Otherwise the close waits
    # seconds for a router that no longer reads.
    if spare, do: :inet.setopts(Mint.HTTP.get_socket(conn), linger: {true, 0})
    hang_up(conn)
    close_spare(spare)
  end

  defp start(client, caller, request, deadline) do
    with {:ok, request} <- prepare(client, request, deadline),
         {:ok, conn} <- dial(client, request.host, deadline) do
      with {:ok, headers, stream} <- sign(client, caller, request, deadline) do
        dispatch(conn, request, headers, stream, deadline)
      else
        error ->
          hang_up(conn)
          error
      end
    end
  end

  # A body that can be bound inline is read before anything is opened, so a
  # client that fails to deliver it leaves no request behind.
  defp prepare(client, %{api: api, method: method, path: path} = request, deadline)
       when is_map_key(@labels, api) and is_binary(method) and is_binary(path) do
    with {:ok, body} <- plan(Map.get(request, :body, ""), deadline),
         :ok <- sendable(body, client) do
      {:ok,
       %{
         method: method,
         path: path,
         host: host(client, api),
         headers: Headers.forward(Map.get(request, :headers, [])),
         body: body,
         lifetime_ms: Map.get(request, :lifetime_ms)
       }}
    end
  end

  defp prepare(_client, _request, _deadline), do: failure(:invalid_request, :not_sent)

  defp plan(bytes, _deadline) when is_binary(bytes) and byte_size(bytes) <= @inline_limit,
    do: {:ok, bytes}

  defp plan(bytes, _deadline) when is_binary(bytes),
    do: {:ok, {:stream, byte_size(bytes), fn -> {:done, bytes} end}}

  defp plan({:stream, length, reader}, deadline)
       when length in 0..@inline_limit and is_function(reader, 0),
       do: read_inline(reader, length, [], 0, deadline)

  defp plan({:stream, length, reader} = body, _deadline)
       when (is_nil(length) or (is_integer(length) and length > 0)) and is_function(reader, 0),
       do: {:ok, body}

  defp plan(_body, _deadline), do: failure(:invalid_request, :not_sent)

  defp sendable({:stream, _, _}, %{streamed_bodies: false}),
    do: failure(:streaming_unavailable, :not_sent)

  defp sendable(_body, _client), do: :ok

  defp read_inline(reader, length, read, size, deadline) do
    {result, bytes, reader} = take(reader)
    size = size + byte_size(bytes)

    cond do
      result == :error or size > length -> failure(:body_incomplete, :not_sent)
      result == :more and now() >= deadline -> failure(:timeout, :not_sent)
      result == :more -> read_inline(reader, length, [read, bytes], size, deadline)
      size < length -> failure(:body_incomplete, :not_sent)
      true -> {:ok, IO.iodata_to_binary([read, bytes])}
    end
  end

  defp take(reader) do
    case reader.() do
      {:more, bytes, reader} when is_binary(bytes) -> {:more, bytes, reader}
      {:done, bytes} when is_binary(bytes) -> {:done, bytes, nil}
      {:error, _reason} -> {:error, "", nil}
    end
  end

  @doc false
  # Shared with `Macus.ExOS.Channels`, so the server has one way to reach exOS.
  def dial(client, host, deadline) do
    with :ok <- safe_socket(client), do: connect(client, host, deadline)
  end

  defp safe_socket(client) do
    path = PrivatePath.system_alias(client.socket)

    with :ok <- PrivatePath.private_dir(Path.dirname(path), client.owner_uid),
         :ok <- PrivatePath.private_entry(path, client.owner_uid, :socket) do
      :ok
    else
      {:error, :enoent} -> failure(:exos_unavailable, :not_sent)
      _ -> failure(:unsafe_socket, :not_sent)
    end
  end

  defp connect(client, host, deadline) do
    with {:ok, timeout} <- remaining(deadline, :not_sent) do
      opts = [
        hostname: host,
        protocols: [:http1],
        max_header_list_size: @header_limit,
        # The signer has checked the path, which must reach exOS as signed.
        skip_target_validation: true,
        transport_opts: [timeout: timeout, send_timeout: timeout, send_timeout_close: true]
      ]

      case Mint.HTTP.connect(:http, {:local, String.to_charlist(client.socket)}, 0, opts) do
        {:ok, conn} -> {:ok, conn}
        {:error, error} -> failure(code(error), :not_sent)
      end
    end
  end

  # Signed after connecting, so the lifetime starts with the request. Without
  # one of its own it never outlasts what is left of the caller's budget. A
  # caller field the signer does not know fails the request; Macus's own
  # values always win.
  @doc false
  def sign(client, caller, request, deadline) do
    with {:ok, remaining} <- remaining(deadline, :not_sent) do
      issued_at = System.os_time(:millisecond)
      lifetime = request[:lifetime_ms] || min(remaining, @max_lifetime)

      claims =
        caller
        |> Map.new(fn {name, value} -> {to_string(name), value} end)
        |> Map.merge(%{
          "audience" => client.audience,
          "deadline" => issued_at + lifetime,
          "gateway" => client.gateway,
          "host" => request.host,
          "id" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false),
          "issued_at" => issued_at,
          "key_id" => client.key.id,
          "method" => request.method,
          "path" => request.path,
          "target" => client.target
        })

      body = if is_binary(request.body), do: request.body, else: :streamed

      case Signer.sign(client.key.signer, claims, request.headers, body) do
        {:ok, assertion, stream} ->
          {:ok, [{"host", request.host}, {"exos-assertion", assertion} | request.headers], stream}

        {:error, :unavailable} ->
          failure(:signer_unavailable, :not_sent)

        {:error, _} ->
          failure(:invalid_request, :not_sent)
      end
    end
  end

  # The only place a request is written. Mint checks it before its single
  # write, so only a transport error can follow bytes that reached the socket.
  defp dispatch(conn, request, headers, stream, deadline) do
    {headers, body} = frame(request, headers)

    with :ok <- send_within(conn, deadline, :not_sent),
         {:ok, spare} <- spare(conn, body) do
      case Mint.HTTP.request(conn, request.method, request.path, headers, body) do
        {:ok, conn, ref} ->
          answer(%Exchange{conn: conn, ref: ref, spare: spare}, request.body, stream, deadline)

        {:error, conn, %Mint.HTTPError{}} ->
          hang_up(conn)
          close_spare(spare)
          failure(:invalid_request, :not_sent)

        {:error, conn, error} ->
          hang_up(conn)
          close_spare(spare)
          failure(code(error), :unknown)
      end
    else
      error ->
        hang_up(conn)
        error
    end
  end

  # A write that fails closes the socket, and with it goes an answer that nobody
  # has read yet. A second descriptor of the connection keeps it (`stream/2`).
  # Only a body is written after the router can have answered.
  #
  # Closing it makes the connection blocking, for both descriptors. A read of
  # the socket would then hold a whole scheduler, so the socket closes first.
  defp spare(_conn, nil), do: {:ok, nil}

  defp spare(conn, :stream) do
    with {:ok, fd} <- :inet.getfd(Mint.HTTP.get_socket(conn)),
         {:ok, spare} <-
           :socket.open(fd, %{domain: :local, type: :stream, protocol: 0, dup: true}) do
      {:ok, spare}
    else
      _ -> failure(:exos_unavailable, :not_sent)
    end
  end

  defp close_spare(nil), do: :ok

  defp close_spare(spare) do
    _ = :socket.close(spare)
    :ok
  end

  # exOS takes an empty GET without a length; every other inline body states it.
  defp frame(%{body: "", method: method}, headers) when method in ["GET", "HEAD"],
    do: {headers, nil}

  defp frame(%{body: ""}, headers), do: {headers ++ [{"content-length", "0"}], nil}

  defp frame(%{body: body}, headers) when is_binary(body),
    do: {headers ++ [{"content-length", Integer.to_string(byte_size(body))}], :stream}

  # Mint adds the chunked framing.
  defp frame(_request, headers), do: {headers, :stream}

  defp answer(exchange, body, stream, deadline) do
    with {:ok, exchange} <- upload(exchange, body, stream, deadline),
         {:ok, exchange} <- await_headers(exchange, deadline) do
      {:ok, exchange}
    else
      {:error, %Error{} = error, exchange} ->
        close(exchange)
        {:error, error}
    end
  catch
    # The reader is the caller's code. Its failure must not leave the request open.
    kind, reason ->
      close(exchange)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp upload(exchange, "", nil, _deadline), do: {:ok, exchange}

  # Written in parts like a streamed body, so that a refusal is seen before
  # the rest is sent and is not lost when the router closes the connection.
  defp upload(exchange, inline, nil, deadline) do
    size = min(byte_size(inline), @part)
    <<part::binary-size(size), rest::binary>> = inline

    with {:ok, exchange} <- send_part(exchange, part, deadline) do
      cond do
        answered?(exchange) -> {:ok, exchange}
        rest == "" -> send_part(exchange, :eof, deadline)
        true -> upload(exchange, rest, nil, deadline)
      end
    end
  end

  # Reading may wait for the client, so an answer is looked for first.
  defp upload(exchange, {:stream, _, _} = body, stream, deadline) do
    with {:ok, exchange} <- poll(exchange) do
      if answered?(exchange),
        do: {:ok, exchange},
        else: upload_next(exchange, body, stream, deadline)
    end
  end

  defp upload_next(exchange, {:stream, length, reader}, stream, deadline) do
    {result, bytes, reader} = take(reader)
    sent = Signer.sent(stream) + byte_size(bytes)

    if result == :error or (is_integer(length) and sent > length) or
         (is_integer(length) and result == :done and sent < length) do
      last_words(exchange, :body_incomplete)
    else
      with {:ok, exchange} <- send_part(exchange, bytes, deadline) do
        stream = Signer.update(stream, bytes)

        cond do
          answered?(exchange) -> {:ok, exchange}
          result == :more -> upload(exchange, {:stream, length, reader}, stream, deadline)
          true -> send_end(exchange, stream, deadline)
        end
      end
    end
  end

  defp send_end(exchange, stream, deadline) do
    with {:ok, record} <- Signer.finish(stream),
         {:ok, exchange} <- send_part(exchange, record, deadline) do
      send_part(exchange, :eof, deadline)
    else
      {:error, %Error{}, _exchange} = error -> error
      {:error, _} -> failure(:signer_unavailable, :unknown, exchange)
    end
  end

  # Looks for an answer first: exOS refuses a request from its headers, and
  # then nothing more of the body may follow.
  defp send_part(exchange, part, deadline) do
    with {:ok, exchange} <- poll(exchange) do
      cond do
        answered?(exchange) -> {:ok, exchange}
        part == "" -> in_time(exchange, deadline)
        true -> write(exchange, part, deadline)
      end
    end
  end

  defp write(exchange, part, deadline) do
    with :ok <- send_within(exchange.conn, deadline, :unknown),
         {:ok, conn} <- Mint.HTTP.stream_request_body(exchange.conn, exchange.ref, part) do
      {:ok, %{exchange | conn: conn}}
    else
      {:error, %Error{code: :timeout} = error} -> {:error, error, exchange}
      {:error, %Error{code: code}} -> closed(exchange, code)
      {:error, _conn, error} -> closed(exchange, code(error))
    end
  end

  # Closing a socket removes the message that says so from the mailbox. It goes
  # back behind an answer that may be there.
  defp closed(exchange, code) do
    send(self(), {:tcp_closed, Mint.HTTP.get_socket(exchange.conn)})
    last_words(exchange, code)
  end

  # A reader that keeps returning nothing must not outlast the deadline.
  defp in_time(exchange, deadline) do
    case remaining(deadline, :unknown) do
      {:ok, _} -> {:ok, exchange}
      {:error, error} -> {:error, error, exchange}
    end
  end

  # The router may answer and close while a part is being read or written. Its
  # answer has then already arrived and says more than the failure.
  defp last_words(exchange, code) do
    case poll(exchange) do
      {:ok, %{headers: headers} = exchange} when headers != nil -> {:ok, exchange}
      _ -> failure(code, :unknown, exchange)
    end
  end

  defp answered?(%Exchange{status: status}), do: status != nil

  defp await_headers(%Exchange{headers: nil} = exchange, deadline) do
    with {:ok, exchange} <- take_message(exchange, deadline),
         do: await_headers(exchange, deadline)
  end

  defp await_headers(exchange, _deadline), do: {:ok, exchange}

  defp read(%Exchange{parts: [bytes | rest]} = exchange, _deadline),
    do: {:ok, bytes, %{exchange | parts: rest}}

  defp read(%Exchange{done: true}, _deadline), do: :done

  defp read(exchange, deadline) do
    case take_message(exchange, deadline) do
      {:ok, exchange} -> read(exchange, deadline)
      {:error, error, _exchange} -> {:error, error}
    end
  end

  defp collect(exchange, deadline, body, size) do
    case read(exchange, deadline) do
      {:ok, bytes, exchange} when byte_size(bytes) <= @response_limit - size ->
        collect(exchange, deadline, [body, bytes], size + byte_size(bytes))

      {:ok, _bytes, _exchange} ->
        failure(:response_too_large, :unknown)

      :done ->
        body = IO.iodata_to_binary(body)
        {:ok, %Response{status: exchange.status, headers: exchange.headers, body: body}}

      error ->
        error
    end
  end

  # Takes what has already arrived without waiting.
  defp poll(%Exchange{done: done, failed: failed} = exchange) when done or failed != nil,
    do: {:ok, exchange}

  defp poll(exchange) do
    socket = Mint.HTTP.get_socket(exchange.conn)

    receive do
      message when elem(message, 0) in @socket_events and elem(message, 1) == socket ->
        with {:ok, exchange} <- consume(exchange, message), do: poll(exchange)
    after
      0 -> {:ok, exchange}
    end
  end

  defp take_message(%Exchange{failed: code} = exchange, _deadline) when code != nil,
    do: failure(code, :unknown, exchange)

  defp take_message(exchange, deadline) do
    socket = Mint.HTTP.get_socket(exchange.conn)

    receive do
      message when elem(message, 0) in @socket_events and elem(message, 1) == socket ->
        consume(exchange, message)
    after
      max(deadline - now(), 0) -> failure(:timeout, :unknown, exchange)
    end
  end

  # What arrived before a failure is still delivered; the failure follows it.
  defp consume(exchange, message) do
    {conn, responses, failed} =
      case stream(exchange, message) do
        {:ok, conn, responses} -> {conn, responses, nil}
        {:error, conn, error, responses} -> {conn, responses, code(error)}
      end

    case Enum.reduce_while(responses, %{exchange | conn: conn}, &event/2) do
      %Exchange{done: true} = exchange -> {:ok, exchange}
      %Exchange{} = exchange -> {:ok, %{exchange | failed: failed}}
      :invalid -> failure(:invalid_response, :unknown, exchange)
    end
  end

  # The runtime closes the socket as soon as a write fails, also a write that it
  # had accepted and still held. What the kernel then has is read from the spare
  # descriptor. Without an answer in it the failure stands.
  defp stream(%{conn: conn, spare: spare}, {:tcp, socket, bytes} = message) do
    with {:error, _conn, %Mint.TransportError{}, _responses} = failed <-
           Mint.HTTP.stream(conn, message) do
      case unread(spare, []) do
        "" -> failed
        more -> Mint.HTTP.stream(conn, {:tcp, socket, bytes <> more})
      end
    end
  end

  defp stream(%{conn: conn, spare: spare}, message) do
    case unread(spare, []) do
      "" -> Mint.HTTP.stream(conn, message)
      bytes -> Mint.HTTP.stream(conn, {:tcp, elem(message, 1), bytes})
    end
  end

  # Only for a socket that is closed: both descriptors read the same bytes.
  # Does not wait, because nothing more arrives.
  defp unread(nil, _read), do: ""

  defp unread(spare, read) do
    with true <- IO.iodata_length(read) <= @response_limit,
         {:ok, bytes} <- :socket.recv(spare, 0, [], 0) do
      unread(spare, [read, bytes])
    else
      _ -> IO.iodata_to_binary(read)
    end
  end

  # An interim response is not the answer. Nothing here asks for an upgrade,
  # so 101 is not an answer either.
  defp event({:status, _ref, 101}, _exchange), do: {:halt, :invalid}
  defp event({:status, _ref, status}, exchange) when status in 100..199, do: {:cont, exchange}

  defp event({:status, _ref, status}, exchange) when status in 200..599,
    do: {:cont, %{exchange | status: status}}

  defp event({:headers, _ref, headers}, %{status: status, headers: nil} = exchange)
       when status != nil,
       do: {:cont, %{exchange | headers: headers}}

  # Interim headers, and the trailers of a response.
  defp event({:headers, _ref, _headers}, exchange), do: {:cont, exchange}

  defp event({:data, _ref, bytes}, exchange),
    do: {:cont, %{exchange | parts: exchange.parts ++ [bytes]}}

  defp event({:done, _ref}, exchange), do: {:cont, %{exchange | done: true}}
  defp event(_other, _exchange), do: {:halt, :invalid}

  defp send_within(conn, deadline, outcome) do
    with {:ok, timeout} <- remaining(deadline, outcome) do
      case :inet.setopts(Mint.HTTP.get_socket(conn), send_timeout: timeout) do
        :ok -> :ok
        {:error, _} -> failure(:exos_unavailable, outcome)
      end
    end
  end

  # Leaves no message of the socket in the caller's mailbox.
  defp hang_up(conn) do
    socket = Mint.HTTP.get_socket(conn)
    {:ok, _} = Mint.HTTP.close(conn)
    flush(socket)
  end

  defp flush(socket) do
    receive do
      message when elem(message, 0) in @socket_events and elem(message, 1) == socket ->
        flush(socket)
    after
      0 -> :ok
    end
  end

  defp remaining(deadline, outcome) do
    case deadline - now() do
      remaining when remaining > 0 -> {:ok, remaining}
      _ -> failure(:timeout, outcome)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp code(%Mint.TransportError{reason: :timeout}), do: :timeout
  defp code(%Mint.HTTPError{}), do: :invalid_response
  defp code(_), do: :exos_unavailable

  defp failure(code, outcome), do: {:error, %Error{code: code, outcome: outcome}}

  defp failure(code, outcome, exchange),
    do: {:error, %Error{code: code, outcome: outcome}, exchange}
end
