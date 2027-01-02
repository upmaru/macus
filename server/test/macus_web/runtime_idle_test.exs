defmodule MacusWeb.RuntimeIdleTest do
  # Requests that Swift answers later than the listener's idle timeout, over
  # the gateway's own TLS listener. The listener, bearer configuration and
  # running-gateway record are global.
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  alias Macus.TestSupport.{AuthFixtures, DexFixtures, HTTPFixture}

  @revision String.duplicate("ab12", 10)
  @id "20261124T120000Z-0a1b2c3d"
  @idle_ms 1_000
  @answer_ms 1_700

  @config Jason.encode!(%{
            "schema_version" => 1,
            "cpu_count" => 4,
            "memory_mib" => 4096,
            "data_disk_gib" => 32,
            "appliance_manifest_path" => "/absolute/appliance/manifest.json",
            "nested_virtualization" => true,
            "shares" => [],
            "readiness_timeout_seconds" => 600,
            "shutdown_timeout_seconds" => 60
          })

  @long [
    {"POST", "/runtime/create", @config},
    {"PUT", "/runtime/config", @config},
    {"POST", "/runtime/start", ""},
    {"POST", "/runtime/start", ~s({"remaining_seconds":600})},
    {"POST", "/runtime/restart", ""},
    {"POST", "/runtime/stop", ""},
    {"DELETE", "/runtime", ~s({"confirm":"delete-runtime"})},
    {"POST", "/runtime/upgrade/plan", ""},
    {"POST", "/runtime/upgrade", ~s({"staging_id":"#{@id}"})},
    {"POST", "/runtime/upgrade/rollback", ""},
    {"POST", "/runtime/backups/prune", ~s({"backup_id":"#{@id}","confirm":"prune-backup"})}
  ]

  defmodule SlowEngine do
    use GenServer
    def start_link(ms), do: GenServer.start_link(__MODULE__, ms, name: Macus.Docker.Engine)
    @impl true
    def init(ms), do: {:ok, ms}
    @impl true
    def handle_call({:forward_ports, false, _, _}, _from, ms) do
      Process.sleep(ms)
      {:reply, {:ok, %{}}, ms}
    end
  end

  setup context do
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    {state_dir, uid} = AuthFixtures.state!(root)
    AuthFixtures.configure!(state_dir, uid)
    {:ok, state} = Macus.Configuration.new(state_dir)

    {token, record} =
      AuthFixtures.token!(["runtime.read", "runtime.write", "runtime.delete"],
        principal: "macus-local-cli"
      )

    AuthFixtures.store!(state_dir, [record])

    build = Application.fetch_env(:macus, Macus.Build)
    Application.put_env(:macus, Macus.Build, revision: @revision)

    on_exit(fn ->
      case build do
        {:ok, value} -> Application.put_env(:macus, Macus.Build, value)
        :error -> Application.delete_env(:macus, Macus.Build)
      end

      Macus.Gateway.clear_current()
    end)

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

    # Only the idle timeout differs from the gateway's own listener.
    options = :ranch.get_protocol_options(Macus.Gateway.Listener)
    refute Map.has_key?(options, :idle_timeout)

    :ok =
      :ranch.set_protocol_options(
        Macus.Gateway.Listener,
        Map.put(options, :idle_timeout, @idle_ms)
      )

    test = self()

    start_supervised!(
      {HTTPFixture,
       transport: :gen_tcp,
       path: Macus.Configuration.runtime_socket(state),
       handler: fn request ->
         send(test, {:swift, request.method, request.target})
         Process.sleep(@answer_ms)
         %{status: 200, body: %{"api_version" => 1, "answered" => true}}
       end}
    )

    %{port: port, token: token}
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

  defp request(context, method, path, body, length \\ nil) do
    socket = connect(context.port)
    send_request(socket, context, method, path, body, length, "close")
    read(socket, "")
  end

  defp send_request(socket, context, method, path, body, length, connection) do
    :ok =
      :ssl.send(socket, [
        "#{method} #{path} HTTP/1.1\r\nhost: 127.0.0.1\r\nconnection: #{connection}\r\n",
        "authorization: Bearer #{context.token}\r\n",
        "content-length: #{length || byte_size(body)}\r\n\r\n",
        body
      ])
  end

  # One response on a connection that stays open.
  defp read_response(socket, acc \\ "") do
    with [head, body] <- String.split(acc, "\r\n\r\n", parts: 2),
         [_, length] <- Regex.run(~r/content-length: (\d+)/i, head),
         true <- byte_size(body) >= String.to_integer(length) do
      acc
    else
      _ ->
        {:ok, data} = :ssl.recv(socket, 0, 5_000)
        read_response(socket, acc <> data)
    end
  end

  defp read(socket, acc) do
    case :ssl.recv(socket, 0, 5_000) do
      {:ok, data} -> read(socket, acc <> data)
      {:error, _} -> acc
    end
  end

  for transport <- ["ssl", "teals"] do
    @tag transport: transport
    test "a dispatched request outlives the idle timeout and is sent once (#{transport})",
         context do
      answers =
        @long
        |> Task.async_stream(
          fn {method, path, body} -> {method, path, request(context, method, path, body)} end,
          max_concurrency: 4,
          timeout: 15_000
        )
        |> Enum.map(fn {:ok, answer} -> answer end)

      for {method, path, answer} <- answers do
        assert answer =~ ~r/\AHTTP\/1.1 200 .*"answered":true/s, "#{method} #{path}: #{answer}"
      end

      for {method, path, _body} <- @long, do: assert_received({:swift, ^method, ^path})
      refute_received {:swift, _, _}
    end

    @tag transport: transport
    test "ensuring the Docker engine outlives the idle timeout (#{transport})", context do
      start_supervised!({SlowEngine, @answer_ms})
      answer = request(context, "POST", "/docker/engine", ~s({"forward_ports":false}))
      assert answer =~ ~r/\AHTTP\/1.1 200 /, answer
    end

    @tag transport: transport
    test "the next request on the connection has the listener's limit again (#{transport})",
         context do
      socket = connect(context.port)
      upgrade = ~s({"staging_id":"#{@id}"})
      send_request(socket, context, "POST", "/runtime/upgrade", upgrade, nil, "keep-alive")
      assert read_response(socket) =~ ~r/\AHTTP\/1.1 200 .*"answered":true/s
      assert_received {:swift, "POST", "/runtime/upgrade"}

      send_request(socket, context, "POST", "/runtime/start", "{", 64, "keep-alive")
      started = System.monotonic_time(:millisecond)
      assert {:error, :closed} = :ssl.recv(socket, 0, 5_000)
      assert System.monotonic_time(:millisecond) - started < 4_000
      refute_received {:swift, _, _}
    end

    @tag transport: transport
    test "a caller that stalls its body is still closed at the idle timeout (#{transport})",
         context do
      {elapsed, answer} =
        :timer.tc(fn -> request(context, "POST", "/runtime/start", "{", 64) end, :millisecond)

      assert answer == ""
      assert elapsed < 4_000
      refute_received {:swift, _, _}
    end
  end
end
