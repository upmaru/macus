defmodule MacusWeb.MCPExecTest do
  # Commands that run longer than the limits of other calls, from an MCP
  # client through the gateway's own TLS listener to an Incus fixture. The
  # listener, bearer configuration, limits and index are global.
  use ExUnit.Case, async: false

  @moduletag capture_log: true
  @moduletag transport: "ssl"

  alias Macus.MCP.{CallLimit, IncusHost}
  alias Macus.TestSupport.{AuthFixtures, DexFixtures, IncusBackend}
  alias Opsmaru.Incus.Operations.Composite

  @revision String.duplicate("ab12", 10)
  @exec "/1.0/instances/c1/exec"

  # The lowered limits, and a command that outlasts each of them.
  @idle_ms 1_000
  @call_ms 1_000
  @command_ms 2_000

  setup_all do
    dir = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(dir) end)
    cassette = DexFixtures.cassette!(dir, "opsmaru_incus", "0.2.0", [Composite.openapi()])
    start_supervised!({TamaDEX.Index, path: :memory, name: Macus.Dex.Index})
    {:ok, _} = TamaDEX.import(Macus.Dex.Index, cassette.path, sha256: cassette.sha256)
    :ok
  end

  setup context do
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    {state_dir, uid} = AuthFixtures.state!(root)
    AuthFixtures.configure!(state_dir, uid)
    {:ok, state} = Macus.Configuration.new(state_dir)
    {token, record} = AuthFixtures.token!(["incus.read", "incus.exec"])
    AuthFixtures.store!(state_dir, [record])

    put_env(Macus.Build, revision: @revision)
    on_exit(&Macus.Gateway.clear_current/0)

    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    path = Path.join(Macus.Configuration.gateway_dir(state), "gateway.json")

    File.write!(
      path,
      Jason.encode!(%{"schema_version" => 1, "port" => port, "transport" => context.transport})
    )

    File.chmod!(path, 0o600)

    {:ok, gateway} =
      Macus.Gateway.prepare(
        state: state,
        uid: uid,
        expected_revision: @revision,
        now: DateTime.utc_now()
      )

    start_supervised!(Macus.Gateway.listener(gateway))
    start_supervised!({Macus.Gateway.Publisher, gateway})

    %{port: port, token: token, incus: Macus.Configuration.incus_socket(state)}
  end

  for transport <- ["ssl", "teals"] do
    @tag transport: transport
    test "a silent command outlives every other limit and is sent once (#{transport})", context do
      lower_limits()
      backend(context, exec_output_delay: @command_ms)

      {elapsed, result} = timed(fn -> exec(context, %{"timeout_seconds" => 10}) end)

      assert %{
               "status" => "completed",
               "exit_status" => 0,
               "stdout" => "hello world\n",
               "timed_out" => false,
               "timeout_seconds" => 10
             } = result["result"]

      assert elapsed >= @command_ms
      assert_submitted_once()
      refute_received {:incus_control, _, _}
    end

    @tag transport: transport
    test "a caller that disconnects ends its command's channels (#{transport})", context do
      backend(context, operation: IncusBackend.exec_hang())
      socket = send_call(context, "incus_instance_exec", command(%{"timeout_seconds" => 300}))
      for secret <- ~w(sc s0 s1 s2), do: assert_receive({:incus_channel, _, ^secret}, 5_000)

      :ok = :ssl.close(socket)

      # Incus kills a command that loses its control channel.
      for secret <- ~w(sc s0 s1 s2),
          do: assert_receive({:incus_channel_closed, _, ^secret}, 5_000)

      assert_submitted_once()
    end
  end

  test "a command may ask for the documented 300 seconds", context do
    backend(context)

    assert %{"status" => "completed", "timeout_seconds" => 300} =
             exec(context, %{"timeout_seconds" => 300})["result"]

    assert %{"timeout_seconds" => 30} = exec(context, %{})["result"]
  end

  test "a command still running at its own timeout is killed and reported", context do
    lower_limits()
    backend(context, operation: IncusBackend.exec_hang())

    assert %{"timed_out" => true, "stdout" => "partial", "timeout_seconds" => 1} =
             exec(context, %{"timeout_seconds" => 1})["result"]

    assert_received {:incus_control, _, %{"command" => "signal", "signal" => 9}}
    refute_received {:incus_control, _, _}
    assert_submitted_once()
  end

  test "a submission Incus never answers is reported as dispatched and not repeated", context do
    lower_limits()
    backend(context, submit_delay: 4_000)

    {elapsed, answer} = timed(fn -> exec(context, %{"timeout_seconds" => 1}) end)

    assert %{"error" => %{"kind" => "dispatch_failed", "dispatched" => true}} = answer
    assert elapsed in (@call_ms + 1_000)..3_900
    assert_submitted_once()
  end

  test "any other call keeps the shorter limit, and says it was dispatched", context do
    lower_limits()
    # Incus's own request timeout would otherwise answer first.
    put_env(IncusHost, timeout: 30_000)
    backend(context)

    {elapsed, answer} =
      timed(fn -> call(context, "incus_instance_get", %{"name" => "slow"}) end)

    assert %{
             "error" => %{"kind" => "dispatch_failed", "dispatched" => true, "message" => message}
           } =
             answer

    assert message =~ "No result within 1 seconds"
    assert elapsed in @call_ms..3_900
    assert_received {:incus, "GET", "/1.0/instances/slow", _, _}
    refute_received {:incus, "GET", "/1.0/instances/slow", _, _}
  end

  test "a caller that stalls its body is still closed at the idle limit", context do
    lower_limits()
    backend(context)
    socket = connect(context.port)
    :ok = :ssl.send(socket, [head(context, 4_096), "{"])

    {elapsed, answer} = timed(fn -> read(socket, "") end)
    assert answer == ""
    assert elapsed < 4_000
    refute_received {:incus, _, _, _, _}
  end

  # Every limit a command must outlive; only the lengths differ from
  # production.
  defp lower_limits do
    put_env(CallLimit, call_ms: @call_ms)
    put_env(IncusHost, timeout: @call_ms)
    options = :ranch.get_protocol_options(Macus.Gateway.Listener)
    refute Map.has_key?(options, :idle_timeout)

    :ok =
      :ranch.set_protocol_options(
        Macus.Gateway.Listener,
        Map.put(options, :idle_timeout, @idle_ms)
      )
  end

  defp backend(context, opts \\ []) do
    {id, opts} = Keyword.pop(opts, :operation, IncusBackend.exec_ok())
    {submit_delay, opts} = Keyword.pop(opts, :submit_delay, 0)

    fds = %{"0" => "s0", "1" => "s1", "2" => "s2", "control" => "sc"}

    script = fn
      %{method: "POST", path: @exec} ->
        {:sleep, submit_delay, {:async, operation(id, "Running", 103, %{"fds" => fds})}}

      %{method: "GET", path: "/1.0/operations/" <> _} ->
        {:sync, operation(id, "Success", 200, %{"return" => 0})}

      %{method: "GET", path: "/1.0/instances/slow"} ->
        {:sleep, 4_000, {:sync, %{"name" => "slow"}}}

      _ ->
        nil
    end

    IncusBackend.start!(context.incus, self(), [script: script] ++ opts)
  end

  defp operation(id, status, code, metadata) do
    %{
      "id" => id,
      "class" => "websocket",
      "description" => "Executing command",
      "created_at" => "2026-12-24T00:00:00Z",
      "updated_at" => "2026-12-24T00:00:00Z",
      "status" => status,
      "status_code" => code,
      "resources" => %{},
      "metadata" => metadata,
      "may_cancel" => false,
      "err" => "",
      "location" => "none"
    }
  end

  defp assert_submitted_once do
    assert_received {:incus, "POST", @exec, _, _}
    refute_received {:incus, "POST", @exec, _, _}
  end

  defp command(input), do: Map.merge(%{"instance" => "c1", "command" => ["work"]}, input)

  defp exec(context, input), do: call(context, "incus_instance_exec", command(input))

  # The tool's structured answer over a real connection.
  defp call(context, operation, input) do
    answer = context |> send_call(operation, input) |> read("")
    assert [head, body] = String.split(answer, "\r\n\r\n", parts: 2)
    assert head =~ ~r/\AHTTP\/1.1 200 /
    Jason.decode!(body)["result"]["structuredContent"]
  end

  defp send_call(context, operation, input) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => "call-1",
        "method" => "tools/call",
        "params" => %{
          "name" => "execute",
          "arguments" => %{
            "cassette" => "opsmaru_incus",
            "operation_id" => operation,
            "input" => input
          },
          "_meta" => %{
            "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities" => %{},
            "io.modelcontextprotocol/clientInfo" => %{
              "name" => "macus-test",
              "version" => "1.0.0"
            }
          }
        }
      })

    socket = connect(context.port)
    :ok = :ssl.send(socket, [head(context, byte_size(body)), body])
    socket
  end

  defp head(context, length) do
    "POST /mcp HTTP/1.1\r\nhost: 127.0.0.1\r\nconnection: close\r\n" <>
      "authorization: Bearer #{context.token}\r\n" <>
      "mcp-protocol-version: 2026-07-28\r\nmcp-method: tools/call\r\nmcp-name: execute\r\n" <>
      "content-type: application/json\r\naccept: application/json, text/event-stream\r\n" <>
      "content-length: #{length}\r\n\r\n"
  end

  defp connect(port) do
    {:ok, socket} =
      :ssl.connect(
        ~c"127.0.0.1",
        port,
        [versions: [:"tlsv1.3"], verify: :verify_none, active: false, mode: :binary],
        5_000
      )

    socket
  end

  defp read(socket, acc) do
    case :ssl.recv(socket, 0, 15_000) do
      {:ok, data} -> read(socket, acc <> data)
      {:error, _} -> acc
    end
  end

  defp timed(fun), do: :timer.tc(fun, :millisecond)

  defp put_env(key, value) do
    previous = Application.fetch_env(:macus, key)
    Application.put_env(:macus, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:macus, key, value)
        :error -> Application.delete_env(:macus, key)
      end
    end)
  end
end
