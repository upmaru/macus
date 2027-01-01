defmodule Macus.Runtime.Client do
  @moduledoc """
  One request per private Swift Unix socket, without VM lifecycle ownership.

  Callers supply trusted configuration and the host's verified owner UID, never
  request-selected paths or identities. Validation is observational. The same
  monotonic deadline covers connect, send and receive. Request bodies are
  limited to 1 MiB, response headers to 16 KiB and response bodies to 16 MiB,
  matching the native control API/client bounds. Connections are always closed
  and potentially accepted mutations are never retried.
  """

  alias Macus.{Configuration, PrivatePath, Runtime.Error, Runtime.Response}

  @request_limit 1_048_576
  @header_limit 16_384
  @response_limit 16 * 1_048_576
  @routes [
    {"GET", "/runtime/status"},
    {"GET", "/runtime/capabilities"},
    {"GET", "/runtime/health"},
    {"GET", "/runtime/config"},
    {"GET", "/runtime/progress"},
    {"POST", "/runtime/create"},
    {"POST", "/runtime/start"},
    {"POST", "/runtime/stop"},
    {"POST", "/runtime/restart"},
    {"PUT", "/runtime/config"},
    {"DELETE", "/runtime"},
    {"POST", "/runtime/upgrade/plan"},
    {"POST", "/runtime/upgrade"},
    {"POST", "/runtime/upgrade/rollback"},
    {"GET", "/runtime/backups"},
    {"POST", "/runtime/backups/prune"},
    # Private to this server: `MacusWeb.Runtime` publishes no route for these.
    {"PUT", "/exos/seed"},
    {"GET", "/exos/incus-access"},
    {"PUT", "/exos/incus-access"},
    {"GET", "/exos/policy"},
    {"PUT", "/exos/policy"}
  ]

  @enforce_keys [:socket, :owner_uid]
  defstruct [:socket, :owner_uid]
  @type t :: %__MODULE__{socket: binary(), owner_uid: non_neg_integer()}

  @spec new(Configuration.t(), non_neg_integer()) :: {:ok, t()} | {:error, Error.t()}
  def new(%Configuration{} = config, uid) when is_integer(uid) and uid >= 0 do
    path = Configuration.runtime_socket(config)

    if String.starts_with?(path, "/") and byte_size(path) <= 103 and
         not String.contains?(path, <<0>>) do
      {:ok, %__MODULE__{socket: path, owner_uid: uid}}
    else
      failure(:invalid_request, :not_dispatched)
    end
  end

  def new(_, _), do: failure(:invalid_request, :not_dispatched)

  @spec request(t(), binary(), binary(), binary(), keyword()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def request(client, method, path, body \\ "", opts \\ [])

  def request(%__MODULE__{} = client, method, path, body, opts) when is_binary(body) do
    timeout = Keyword.get(opts, :timeout_ms, 15_000)

    if {method, path} in @routes and byte_size(body) <= @request_limit and
         is_integer(timeout) and timeout in 1..3_600_000 do
      deadline = now() + timeout

      with :ok <- safe_socket(client), {:ok, remaining} <- remaining(deadline) do
        connect(client, method, path, body, deadline, remaining)
      end
    else
      failure(:invalid_request, :not_dispatched)
    end
  end

  def request(_, _, _, _, _), do: failure(:invalid_request, :not_dispatched)

  defp connect(client, method, path, body, deadline, timeout) do
    opts = [
      hostname: "localhost",
      mode: :passive,
      protocols: [:http1],
      max_header_list_size: @header_limit,
      transport_opts: [
        timeout: timeout,
        send_timeout: timeout,
        send_timeout_close: true,
        buffer: 65_536
      ]
    ]

    case Mint.HTTP.connect(:http, {:local, String.to_charlist(client.socket)}, 0, opts) do
      {:ok, conn} ->
        try do
          with {:ok, remaining} <- remaining(deadline) do
            case :inet.setopts(Mint.HTTP.get_socket(conn), send_timeout: remaining) do
              :ok ->
                send_request(conn, method, path, body, deadline)

              {:error, reason} ->
                failure(transport_code(%Mint.TransportError{reason: reason}), :not_dispatched)
            end
          end
        after
          Mint.HTTP.close(conn)
        end

      {:error, error} ->
        failure(transport_code(error), :not_dispatched)
    end
  end

  defp send_request(conn, method, path, body, deadline) do
    headers = [
      {"host", "localhost"},
      {"accept", "application/json"},
      {"content-type", "application/json"},
      {"content-length", Integer.to_string(byte_size(body))},
      {"connection", "close"}
    ]

    outcome = if method == "GET", do: :read_only, else: :unknown

    case Mint.HTTP.request(conn, method, path, headers, body) do
      {:ok, conn, ref} ->
        receive_response(conn, ref, deadline, outcome, %{
          status: nil,
          headers: [],
          chunks: [],
          size: 0,
          done: false
        })

      {:error, _conn, error} ->
        failure(transport_code(error), outcome)
    end
  end

  defp receive_response(conn, ref, deadline, outcome, state) do
    case remaining(deadline) do
      {:ok, timeout} ->
        case Mint.HTTP.recv(conn, 0, timeout) do
          {:ok, conn, events} ->
            case consume(events, ref, state) do
              {:ok, %{done: true} = state} ->
                {:ok,
                 %Response{
                   status: state.status,
                   headers: state.headers,
                   body: state.chunks |> Enum.reverse() |> IO.iodata_to_binary()
                 }}

              {:ok, state} ->
                receive_response(conn, ref, deadline, outcome, state)

              {:error, code} ->
                failure(code, outcome)
            end

          {:error, _conn, %Mint.TransportError{reason: :closed}, events} ->
            code =
              if state.status != nil or Enum.any?(events, &match?({:status, _, _}, &1)),
                do: :invalid_response,
                else: :unavailable

            failure(code, outcome)

          {:error, _conn, error, _events} ->
            failure(transport_code(error), outcome)
        end

      {:error, _} ->
        failure(:timeout, outcome)
    end
  end

  defp consume([], _ref, state), do: {:ok, state}

  defp consume([{:status, ref, status} | rest], ref, %{status: nil} = state)
       when status in 200..599,
       do: consume(rest, ref, %{state | status: status})

  defp consume([{:headers, ref, headers} | rest], ref, state) do
    headers = state.headers ++ headers

    with :ok <- valid_headers(headers) do
      consume(rest, ref, %{state | headers: headers})
    end
  end

  defp consume([{:data, ref, bytes} | rest], ref, state) do
    if byte_size(bytes) <= @response_limit - state.size do
      consume(rest, ref, %{
        state
        | size: state.size + byte_size(bytes),
          chunks: [bytes | state.chunks]
      })
    else
      {:error, :response_too_large}
    end
  end

  defp consume([{:done, ref} | rest], ref, %{status: status} = state) when is_integer(status),
    do: consume(rest, ref, %{state | done: true})

  defp consume(_, _, _), do: {:error, :invalid_response}

  defp valid_headers(headers) do
    lengths = for {"content-length", value} <- headers, do: value
    encodings = for {"transfer-encoding", value} <- headers, do: String.downcase(value)

    bytes =
      Enum.reduce(headers, 2, fn {key, value}, acc ->
        acc + byte_size(key) + byte_size(value) + 4
      end)

    cond do
      bytes > @header_limit ->
        {:error, :invalid_response}

      length(lengths) > 1 or length(encodings) > 1 ->
        {:error, :invalid_response}

      lengths != [] and encodings != [] ->
        {:error, :invalid_response}

      encodings not in [[], ["chunked"]] ->
        {:error, :invalid_response}

      lengths != [] ->
        value = hd(lengths)

        if Regex.match?(~r/\A[0-9]+\z/, value) do
          if String.to_integer(value) <= @response_limit,
            do: :ok,
            else: {:error, :response_too_large}
        else
          {:error, :invalid_response}
        end

      true ->
        :ok
    end
  end

  # Runtime events stream: the runtime observer's only reader.

  @event_line_limit 65_536
  @event_states ~w(absent stopped starting ready stopping failed)
  @event_keys ~w(api_version schema_version state ready operation phase elapsed_seconds
                 expected_reboot detail last_error incus_access)

  defmodule EventStream do
    @moduledoc false
    @enforce_keys [:conn, :ref]
    defstruct [:conn, :ref, status: nil, buffer: ""]
  end

  @doc """
  Opens `GET /runtime/events` in active mode: the calling process
  receives the socket's messages and passes each to `event_message/2`.
  The route is private and served only to the runtime observer.
  """
  @spec open_events(t(), keyword()) :: {:ok, EventStream.t()} | {:error, Error.t()}
  def open_events(%__MODULE__{} = client, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, 5_000)

    with :ok <- safe_socket(client) do
      conn_opts = [
        hostname: "localhost",
        mode: :active,
        protocols: [:http1],
        max_header_list_size: @header_limit,
        transport_opts: [timeout: timeout, send_timeout: timeout, send_timeout_close: true]
      ]

      case Mint.HTTP.connect(:http, {:local, String.to_charlist(client.socket)}, 0, conn_opts) do
        {:ok, conn} ->
          headers = [{"host", "localhost"}, {"accept", "application/x-ndjson"}]

          case Mint.HTTP.request(conn, "GET", "/runtime/events", headers, nil) do
            {:ok, conn, ref} ->
              {:ok, %EventStream{conn: conn, ref: ref}}

            {:error, conn, error} ->
              Mint.HTTP.close(conn)
              failure(transport_code(error), :read_only)
          end

        {:error, error} ->
          failure(transport_code(error), :not_dispatched)
      end
    end
  end

  @doc """
  Feeds one process message to an open events stream. Returns
  `{:ok, stream, statuses}` with each complete status line decoded and
  restricted to the documented keys (keep-alive lines are dropped),
  `:unknown` for a message of another origin, or `{:error, code}` once the
  stream has failed or ended, after which it is closed.
  """
  @spec event_message(EventStream.t(), term()) ::
          {:ok, EventStream.t(), [map()]} | :unknown | {:error, atom()}
  def event_message(%EventStream{} = stream, message) do
    case Mint.HTTP.stream(stream.conn, message) do
      :unknown ->
        :unknown

      {:ok, conn, responses} ->
        case consume_events(responses, %{stream | conn: conn}, []) do
          {:ok, stream, statuses} ->
            {:ok, stream, statuses}

          {:error, code} ->
            Mint.HTTP.close(conn)
            {:error, code}
        end

      {:error, conn, error, _responses} ->
        Mint.HTTP.close(conn)
        {:error, transport_code(error)}
    end
  end

  @doc "Closes an events stream."
  @spec close_events(EventStream.t()) :: :ok
  def close_events(%EventStream{conn: conn}) do
    Mint.HTTP.close(conn)
    :ok
  end

  defp consume_events([], stream, statuses), do: {:ok, stream, Enum.reverse(statuses)}

  defp consume_events([{:status, ref, 200} | rest], %{ref: ref, status: nil} = stream, acc),
    do: consume_events(rest, %{stream | status: 200}, acc)

  # The reader bound or a stopped daemon; the body is a bounded error object.
  defp consume_events([{:status, ref, status} | _], %{ref: ref, status: nil}, _acc)
       when status in 500..599,
       do: {:error, :unavailable}

  defp consume_events([{:headers, ref, _headers} | rest], %{ref: ref, status: 200} = stream, acc),
    do: consume_events(rest, stream, acc)

  defp consume_events([{:data, ref, bytes} | rest], %{ref: ref, status: 200} = stream, acc) do
    case split_lines(stream.buffer <> bytes, acc) do
      {:ok, buffer, acc} -> consume_events(rest, %{stream | buffer: buffer}, acc)
      {:error, _} = error -> error
    end
  end

  defp consume_events([{:done, ref} | _], %{ref: ref}, _acc), do: {:error, :unavailable}
  defp consume_events(_responses, _stream, _acc), do: {:error, :invalid_response}

  defp split_lines(buffer, acc) do
    case :binary.split(buffer, "\n") do
      [rest] when byte_size(rest) > @event_line_limit ->
        {:error, :response_too_large}

      [rest] ->
        {:ok, rest, acc}

      ["", rest] ->
        split_lines(rest, acc)

      [line, rest] ->
        with {:ok, status} <- decode_status(line), do: split_lines(rest, [status | acc])
    end
  end

  defp decode_status(line) when byte_size(line) > @event_line_limit,
    do: {:error, :response_too_large}

  defp decode_status(line) do
    case Jason.decode(line) do
      {:ok, %{"state" => state, "incus_access" => access} = status}
      when state in @event_states and access in ["open", "closed"] ->
        {:ok, Map.take(status, @event_keys)}

      _ ->
        {:error, :invalid_response}
    end
  end

  defp safe_socket(client) do
    path = PrivatePath.system_alias(client.socket)

    with :ok <- PrivatePath.private_dir(Path.dirname(path), client.owner_uid),
         :ok <- PrivatePath.private_entry(path, client.owner_uid, :socket) do
      :ok
    else
      {:error, :enoent} -> failure(:unavailable, :not_dispatched)
      _ -> failure(:unsafe_socket, :not_dispatched)
    end
  end

  defp remaining(deadline) do
    case deadline - now() do
      remaining when remaining > 0 -> {:ok, remaining}
      _ -> failure(:timeout, :not_dispatched)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp transport_code(%Mint.TransportError{reason: :timeout}), do: :timeout

  defp transport_code(%Mint.TransportError{reason: reason})
       when reason in [:closed, :econnrefused, :enoent],
       do: :unavailable

  defp transport_code(%Mint.HTTPError{}), do: :invalid_response
  defp transport_code(_), do: :unavailable
  defp failure(code, outcome), do: {:error, %Error{code: code, outcome: outcome}}
end
