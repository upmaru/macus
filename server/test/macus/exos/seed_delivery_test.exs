defmodule Macus.ExOS.SeedDeliveryTest do
  # Not async: the log is captured.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Macus.Configuration
  alias Macus.ExOS.{Key, Seed, SeedDelivery}
  alias Macus.Runtime.Client
  alias Macus.TestSupport.HTTPFixture

  @interval 20

  setup do
    root = Path.join("/private/tmp", "mc-seed-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "server"))
    for path <- [root, Path.join(root, "server")], do: File.chmod!(path, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    uid = File.stat!(root).uid
    {:ok, config} = Configuration.new(root)
    {:ok, client} = Client.new(config, uid)
    {:ok, key} = Key.create(config, uid)

    values = %{
      host_id: "host-1",
      domain: "macus.internal",
      target: "host-1",
      gateway: "macus",
      keys: [key],
      reader: :crypto.strong_rand_bytes(1216)
    }

    # The appliance: what it has installed, how it answers, and what it was sent.
    appliance = start_supervised!({Agent, fn -> %{seed: %{}, answer: :install, sent: []} end})
    mac = start_supervised!({Agent, fn -> {:ok, values} end}, id: :mac)

    fixture =
      start_supervised!(
        {HTTPFixture,
         transport: :gen_tcp,
         path: Configuration.runtime_socket(config),
         handler: &answer(appliance, &1)}
      )

    %{
      client: client,
      values: values,
      appliance: appliance,
      mac: mac,
      fixture: fixture,
      config: config,
      uid: uid
    }
  end

  defp answer(appliance, %{method: "GET", target: "/runtime/health"}) do
    case Agent.get(appliance, & &1.seed) do
      :not_ready -> %{status: 503, body: %{error: %{code: "unavailable"}}}
      :old_helper -> %{status: 200, body: %{incus_version: "7.0.1"}}
      seed when seed == %{} -> %{status: 200, body: %{exos_seed: %{state: "absent"}}}
      seed -> %{status: 200, body: %{exos_seed: seed}}
    end
  end

  defp answer(appliance, %{method: "PUT", target: "/exos/seed", body: body}) do
    Agent.get_and_update(appliance, fn state ->
      state = %{state | sent: [body | state.sent]}
      reader = Jason.decode!(body)["reader"]["public_key"]
      raw = reader && Base.url_decode64!(reader, padding: false)
      installed = %{state: "installed", sha256: digest(body), reader_key_id: raw && digest(raw)}

      case state.answer do
        :install -> {%{status: 200, body: installed}, %{state | seed: installed}}
        # Installed, but the answer is lost.
        :lost -> {%{raw: ""}, %{state | seed: installed}}
        status -> {%{status: status, body: %{error: %{code: "x", message: "SECRET"}}}, state}
      end
    end)
  end

  defp digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp start!(context, seed \\ nil) do
    seed = seed || {Agent, :get, [context.mac, Function, :identity, []]}

    start_supervised!(
      {SeedDelivery, client: context.client, seed: seed, interval_ms: @interval},
      id: :delivery
    )
  end

  defp sent(context), do: Agent.get(context.appliance, &Enum.reverse(&1.sent))
  defp appliance!(context, change), do: Agent.update(context.appliance, &Map.merge(&1, change))

  defp health_reads(context),
    do: Enum.count(HTTPFixture.requests(context.fixture), &(&1.method == "GET"))

  defp eventually(check, left \\ 200) do
    cond do
      check.() -> :ok
      left == 0 -> flunk("did not happen")
      true -> Process.sleep(10) && eventually(check, left - 1)
    end
  end

  # Health was read again this many times, so a needless delivery would have shown.
  defp settle(context, reads \\ 4) do
    before = health_reads(context)
    eventually(fn -> health_reads(context) >= before + reads end)
  end

  test "sends the seed once and again only for a change or a new root", context do
    {:ok, seed} = Seed.build(context.values)

    start!(context)
    eventually(fn -> sent(context) != [] end)
    settle(context)
    assert sent(context) == [seed.bytes]

    # A new root has none, and an equal seed reaches it.
    appliance!(context, %{seed: %{}})
    eventually(fn -> length(sent(context)) == 2 end)
    settle(context)
    assert sent(context) == [seed.bytes, seed.bytes]

    # The reader key is replaced on this Mac.
    changed = %{context.values | reader: :crypto.strong_rand_bytes(1216)}
    Agent.update(context.mac, fn _ -> {:ok, changed} end)
    {:ok, changed} = Seed.build(changed)
    eventually(fn -> length(sent(context)) == 3 end)
    settle(context)
    assert List.last(sent(context)) == changed.bytes
    assert length(sent(context)) == 3
  end

  test "sends it when only one of the reported values differs", context do
    {:ok, seed} = Seed.build(context.values)
    equal = %{state: "installed", sha256: seed.sha256, reader_key_id: seed.reader_key_id}

    for {name, value} <- [
          sha256: nil,
          sha256: digest("other"),
          reader_key_id: nil,
          reader_key_id: digest("other"),
          state: "pending"
        ] do
      appliance!(context, %{seed: Map.put(equal, name, value), sent: []})
      start!(context)
      eventually(fn -> sent(context) == [seed.bytes] end)
      stop_supervised!(:delivery)
    end
  end

  test "sends nothing to an appliance that has it", context do
    {:ok, seed} = Seed.build(context.values)

    appliance!(context, %{
      seed: %{state: "installed", sha256: seed.sha256, reader_key_id: seed.reader_key_id}
    })

    start!(context)
    settle(context)
    assert sent(context) == []
  end

  test "sends nothing before the runtime is ready or to a helper without the port", context do
    for state <- [:not_ready, :old_helper] do
      appliance!(context, %{seed: state})
      start!(context)
      settle(context)
      assert sent(context) == []
      stop_supervised!(:delivery)
    end

    appliance!(context, %{seed: %{}})
    start!(context)
    eventually(fn -> length(sent(context)) == 1 end)
  end

  test "reads health before it sends again after a lost answer", context do
    appliance!(context, %{answer: :lost})

    log =
      capture_log(fn ->
        start!(context)
        eventually(fn -> sent(context) != [] end)
        settle(context)
      end)

    assert length(sent(context)) == 1
    assert log =~ "no success reported"
  end

  test "waits longer after each failure and logs it once without the seed", context do
    for {status, text} <- [{400, "the appliance refused it"}, {503, "no success reported"}] do
      appliance!(context, %{answer: status, sent: []})

      log =
        capture_log(fn ->
          start!(context)
          eventually(fn -> length(sent(context)) >= 3 end)
          stop_supervised!(:delivery)
        end)

      assert [_, _] = String.split(log, text)
      refute log =~ "SECRET"
      refute log =~ "macus.internal"
    end

    assert Enum.map(0..5, &SeedDelivery.delay(30_000, &1)) ==
             [30_000, 60_000, 120_000, 240_000, 300_000, 300_000]
  end

  test "a missing or failing source of the seed sends nothing and stops nothing", context do
    for source <- [
          {Function, :identity, [{:error, :missing}]},
          {Function, :identity, [{:ok, %{host_id: "SECRET"}}]},
          {:erlang, :error, ["SECRET"]},
          {:erlang, :exit, ["SECRET"]},
          {:erlang, :throw, ["SECRET"]}
        ] do
      log =
        capture_log(fn ->
          pid = start!(context, source)
          settle(context, 2)
          assert Process.alive?(pid)
          stop_supervised!(:delivery)
        end)

      assert log =~ "exOS seed not delivered"
      refute log =~ "SECRET"
    end

    assert sent(context) == []
  end

  test "starts only for a serving gateway with a configured seed", context do
    gateway = struct(Macus.Gateway, state: context.config, uid: context.uid)
    assert SeedDelivery.child_specs(nil) == []
    assert SeedDelivery.child_specs(gateway) == []

    Application.put_env(:macus, SeedDelivery, seed: {Function, :identity, [:error]})
    on_exit(fn -> Application.delete_env(:macus, SeedDelivery) end)
    assert SeedDelivery.child_specs(nil) == []
    assert [{SeedDelivery, opts}] = SeedDelivery.child_specs(gateway)
    assert opts[:client] == context.client
  end
end
