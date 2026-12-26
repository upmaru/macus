defmodule Macus.Runtime.EventsTest do
  # The runtime client's read of the private events stream, against a
  # fixture runtime.sock.
  use ExUnit.Case, async: true

  alias Macus.Runtime.{Client, Error}
  alias Macus.TestSupport.{DexFixtures, RuntimeEventsFixture, AuthFixtures}

  setup do
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    {state_dir, uid} = AuthFixtures.state!(root)
    {:ok, state} = Macus.Configuration.new(state_dir)
    {:ok, client} = Client.new(state, uid)
    %{client: client, sock: Macus.Configuration.runtime_socket(state)}
  end

  defp fixture(context, opts \\ []),
    do: start_supervised!({RuntimeEventsFixture, [path: context.sock] ++ opts})

  # Feeds socket messages to the stream until `count` statuses or an error.
  defp read(stream, count, acc \\ []) do
    receive do
      message ->
        case Client.event_message(stream, message) do
          :unknown ->
            read(stream, count, acc)

          {:ok, stream, statuses} ->
            acc = acc ++ statuses
            if length(acc) >= count, do: {stream, acc}, else: read(stream, count, acc)

          {:error, code} ->
            {:error, code, acc}
        end
    after
      2_000 -> {:timeout, acc}
    end
  end

  test "statuses arrive line by line, keep-alives are dropped and unknown keys removed",
       context do
    fixture = fixture(context)
    {:ok, stream} = Client.open_events(context.client)
    wait(fn -> RuntimeEventsFixture.streams(fixture) == 1 end)
    assert RuntimeEventsFixture.requests(fixture) == ["GET /runtime/events HTTP/1.1"]

    RuntimeEventsFixture.status(fixture, %{"state" => "starting", "phase" => "booting"})
    RuntimeEventsFixture.keep_alive(fixture)
    # A line split across chunks, with a field the server does not forward.
    line = Jason.encode!(RuntimeEventsFixture.line(%{"state" => "ready", "extra" => "x"}))
    {first, second} = String.split_at(line, 10)
    RuntimeEventsFixture.raw(fixture, first)
    RuntimeEventsFixture.raw(fixture, second <> "\n")

    {stream, [starting, ready]} = read(stream, 2)
    assert starting["state"] == "starting"
    assert starting["phase"] == "booting"
    assert ready["state"] == "ready"
    refute Map.has_key?(ready, "extra")
    assert ready["incus_access"] == "closed"
    Client.close_events(stream)
  end

  test "a malformed or oversized line, the end of the stream and a refusal fail it", context do
    fixture = fixture(context)

    for bytes <- [
          "not json\n",
          Jason.encode!(%{"state" => "ready"}) <> "\n",
          Jason.encode!(RuntimeEventsFixture.line(%{"incus_access" => "maybe"})) <> "\n",
          Jason.encode!(RuntimeEventsFixture.line(%{"state" => "elsewhere"})) <> "\n",
          :binary.copy("x", 65_537)
        ] do
      {:ok, stream} = Client.open_events(context.client)
      wait(fn -> RuntimeEventsFixture.streams(fixture) == 1 end)
      RuntimeEventsFixture.raw(fixture, bytes)
      assert {:error, code, []} = read(stream, 1)
      assert code in [:invalid_response, :response_too_large]
      RuntimeEventsFixture.drop(fixture)
    end

    {:ok, stream} = Client.open_events(context.client)
    wait(fn -> RuntimeEventsFixture.streams(fixture) == 1 end)
    RuntimeEventsFixture.drop(fixture)
    assert {:error, _, []} = read(stream, 1)
  end

  # Hands the client a response header one byte per socket message, ignoring what the fixture
  # sends, and counts reductions: neither the kernel's grouping of bytes nor load matters.
  test "the work of reading a slow response header grows with its size", context do
    fixture(context)

    work = fn size ->
      {:ok, stream} = Client.open_events(context.client)
      socket = Mint.HTTP.get_socket(stream.conn)
      head = "HTTP/1.1 200 OK\r\nx-long: " <> :binary.copy("x", size)
      {:reductions, before} = Process.info(self(), :reductions)

      stream =
        for <<byte::binary-size(1) <- head>>, reduce: stream do
          stream ->
            {:ok, stream, []} = Client.event_message(stream, {:tcp, socket, byte})
            stream
        end

      {:reductions, later} = Process.info(self(), :reductions)
      Client.close_events(stream)
      later - before
    end

    {small, large} = {work.(2_000), work.(16_000)}
    assert large < small * 12
  end

  test "a reader that leaves before it is answered does not end the runtime for the next one",
       context do
    fixture = fixture(context)
    # Suspended, the fixture answers neither reader until both have left.
    :ok = :sys.suspend(fixture)
    {:ok, stream} = Client.open_events(context.client)
    Client.close_events(stream)
    {:ok, silent} = :gen_tcp.connect({:local, context.sock}, 0, [:binary, active: false])
    :gen_tcp.close(silent)
    :ok = :sys.resume(fixture)

    {:ok, stream} = Client.open_events(context.client)
    wait(fn -> RuntimeEventsFixture.streams(fixture) == 1 end)
    RuntimeEventsFixture.status(fixture, %{})
    assert {stream, [%{"state" => "stopped"}]} = read(stream, 1)
    Client.close_events(stream)
  end

  test "a refused reader and a missing socket are unavailable", context do
    assert {:error, %Error{code: :unavailable, outcome: :not_dispatched}} =
             Client.open_events(context.client)

    fixture(context, refuse: true)
    {:ok, stream} = Client.open_events(context.client)
    assert {:error, :unavailable, []} = read(stream, 1)
  end

  defp wait(check, attempts \\ 200) do
    cond do
      check.() ->
        :ok

      attempts == 0 ->
        flunk("condition not met")

      true ->
        Process.sleep(10)
        wait(check, attempts - 1)
    end
  end
end
