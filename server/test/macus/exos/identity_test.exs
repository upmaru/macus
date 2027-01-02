defmodule Macus.ExOS.IdentityTest do
  @moduledoc """
  The host ID and the reader key with an appliance that remembers which host its
  data disk belongs to. The appliance is a fixture, and so is what it reports.
  """

  # Not async: the log is captured.
  use ExUnit.Case, async: false

  import Bitwise
  import ExUnit.CaptureLog

  alias Macus.{Configuration, Control, Repo, Store}
  alias Macus.ExOS.{Identity, Key, ReaderKey, Seal, Seed, SeedDelivery}
  alias Macus.Store.{Event, ExOSHost, ExOSReaderKey, Governed}
  alias Macus.TestSupport.{DexFixtures, HTTPFixture, StoreFixtures}

  @none %{"state" => "absent", "sha256" => nil, "reader_key_id" => nil, "host_id" => nil}
  @other "macus-" <> String.duplicate("0", 32)
  @unknown String.duplicate("a", 64)
  @context "journal/host/019b4a5e-0000-7000-8000-000000000001"

  setup do
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    new_state!(root, "state")
  end

  defp new_state!(root, name) do
    dir = Path.join(root, name)
    File.mkdir_p!(Path.join(dir, "server"))
    for path <- [dir, Path.join(dir, "server")], do: File.chmod!(path, 0o700)
    {:ok, state} = Configuration.new(dir)
    uid = File.lstat!(dir).uid
    store = StoreFixtures.start!(state, uid)
    %{root: root, state: state, uid: uid, store: store}
  end

  defp settle(ctx, installed), do: Identity.settle(ctx.state, ctx.uid, installed)
  defp status(ctx), do: Identity.status(ctx.state, ctx.uid)
  defp run(ctx, fun), do: Store.run(ctx.state, fun)
  defp replace(ctx, opts), do: Identity.replace(ctx.state, ctx.uid, opts)

  # What an appliance reports after it took the seed that Macus has now.
  defp installed(ctx) do
    {:ok, values} = Identity.seed(ctx.state, ctx.uid)
    {:ok, seed} = Seed.build(values)

    %{
      "state" => "installed",
      "sha256" => seed.sha256,
      "reader_key_id" => seed.reader_key_id,
      "host_id" => values.host_id
    }
  end

  # The first start, up to a confirmed delivery.
  defp first!(ctx) do
    :ok = settle(ctx, @none)
    report = installed(ctx)
    :ok = settle(ctx, report)
    report
  end

  defp files(ctx), do: elem(ReaderKey.list(ctx.state, ctx.uid), 1)
  defp file(ctx, id), do: ReaderKey.path(ctx.state, id)

  defp events(ctx, schema) do
    run(ctx, fn ->
      import Ecto.Query
      Repo.all(from e in Event.of(schema), order_by: e.id, select: e.name)
    end)
  end

  defp states(ctx) do
    run(ctx, fn -> ExOSReaderKey |> Repo.all() |> Map.new(&{&1.key_id, &1.current_state}) end)
  end

  test "both records have exactly the documented graph" do
    assert Governed.graph(ExOSHost.Transitions) |> Enum.sort() ==
             [{"chosen", "installed", "install"}, {"installed", "chosen", "new_disk"}]

    assert Governed.graph(ExOSReaderKey.Transitions) |> Enum.sort() == [
             {"current", "retired", "retire"},
             {"new", "current", "activate"},
             {"new", "retired", "discard"}
           ]
  end

  describe "the host ID" do
    test "is generated once, names nobody and reaches the seed with the fixed names", ctx do
      assert status(ctx) ==
               %{host_id: nil, reader_key: nil, next_reader_key: nil, problem: nil}

      assert :ok = settle(ctx, @none)
      %{host_id: id} = status(ctx)
      assert id =~ ~r/\Amacus-[0-9a-f]{32}\z/

      {:ok, values} = Identity.seed(ctx.state, ctx.uid)
      {:ok, seed} = Seed.build(values)
      document = Jason.decode!(seed.bytes)
      assert document["host_id"] == id
      assert document["targets"] == [id, "local"]
      assert document["domain"] == "macus.internal"
      assert [%{"id" => "macus", "keys" => [_]}] = document["gateways"]

      report = installed(ctx)
      for _ <- 1..3, do: assert(settle(ctx, report) == :ok)
      assert status(ctx).host_id == id
      assert installed(ctx) == report
      assert events(ctx, ExOSHost) == ["make", "install"]
    end

    test "another installation has another one", ctx do
      :ok = settle(ctx, @none)
      other = new_state!(ctx.root, "other")
      :ok = settle(other, @none)
      assert status(other).host_id != status(ctx).host_id
    end

    test "many starts at once make one ID, one signing key and one reader key", ctx do
      results =
        1..12
        |> Task.async_stream(fn _ -> settle(ctx, @none) end, max_concurrency: 12, timeout: 60_000)
        |> Enum.map(&elem(&1, 1))

      assert Enum.uniq(results) == [:ok]
      assert run(ctx, fn -> Repo.aggregate(ExOSHost, :count) end) == 1
      assert events(ctx, ExOSHost) == ["make"]
      assert map_size(states(ctx)) == 1
      assert events(ctx, ExOSReaderKey) == ["make"]
      assert Map.keys(states(ctx)) -- files(ctx) == []
    end

    test "a stop before its event is written leaves none, and the next start makes one", ctx do
      run(ctx, fn ->
        Repo.query!(
          "CREATE TRIGGER stop BEFORE INSERT ON events WHEN NEW.record = 'exos_hosts' " <>
            "BEGIN SELECT RAISE(ABORT, 'stop'); END"
        )
      end)

      assert catch_error(settle(ctx, @none))
      assert status(ctx).host_id == nil
      assert files(ctx) == []
      run(ctx, fn -> Repo.query!("DROP TRIGGER stop") end)
      assert settle(ctx, @none) == :ok
      assert events(ctx, ExOSHost) == ["make"]
    end

    test "the database refuses another ID, a second one and a deletion", ctx do
      first!(ctx)
      id = status(ctx).host_id

      for sql <- [
            "UPDATE exos_hosts SET host_id = '#{@other}'",
            "UPDATE exos_hosts SET key = 'x'",
            "DELETE FROM exos_hosts",
            "DELETE FROM events",
            "UPDATE exos_reader_keys SET key_id = '#{@unknown}'",
            "DELETE FROM exos_reader_keys",
            "INSERT INTO exos_hosts (key, host_id, current_state, inserted_at, updated_at) " <>
              "VALUES ('host', '#{@other}', 'chosen', '', '')"
          ] do
        assert {:error, _} = run(ctx, fn -> Repo.query(sql) end), sql
      end

      assert status(ctx).host_id == id
    end
  end

  describe "a data disk and a store that do not belong together" do
    test "a new store takes the ID of the disk, and says that the key is gone", ctx do
      %{"host_id" => id} = report = first!(ctx)
      new = new_state!(ctx.root, "new")

      # The root still has its seed, or an upgrade replaced it as well.
      assert settle(new, report) == {:error, {:reader_key, :missing}}
      assert %{host_id: ^id, problem: {:reader_key, :missing}} = status(new)
      assert events(new, ExOSHost) == ["adopt"]
      assert files(new) == []
      assert {:error, {:reader_key, :missing}} = Identity.seed(new.state, new.uid)

      rootless = new_state!(ctx.root, "rootless")
      assert settle(rootless, %{@none | "host_id" => id}) == {:error, {:reader_key, :missing}}
      assert status(rootless).host_id == id
      assert files(rootless) == []

      # The owner decides. The host stays the same one.
      for ctx <- [new, rootless] do
        assert replace(ctx, confirmed: true) == {:error, {:sealed_content, :missing}}
        assert {:ok, _key} = replace(ctx, confirmed: true, lose: true)
        assert installed(ctx)["host_id"] == id
        assert settle(ctx, installed(ctx)) == :ok
        assert %{host_id: ^id, problem: nil} = status(ctx)
      end
    end

    test "a new store beside the kept key files needs no decision", ctx do
      %{"host_id" => id, "reader_key_id" => key} = report = first!(ctx)
      new = new_state!(ctx.root, "new")
      File.cp_r!(Path.dirname(file(ctx, key)), Path.dirname(file(new, key)))
      File.chmod!(Path.dirname(file(new, key)), 0o700)

      assert settle(new, report) == :ok
      assert %{host_id: ^id, reader_key: ^key, problem: nil} = status(new)
      assert events(new, ExOSReaderKey) == ["report", "activate"]
    end

    test "the disk of another installation gets nothing, and nothing is changed", ctx do
      report = first!(ctx)
      before = status(ctx)

      for foreign <- [%{report | "host_id" => @other}, %{@none | "host_id" => @other}] do
        assert settle(ctx, foreign) == {:error, :other_host}
        assert status(ctx) == before
      end

      assert events(ctx, ExOSHost) == ["make", "install"]
    end

    test "nothing is made for an appliance that cannot name the host", ctx do
      strange = %{@none | "state" => "installed", "reader_key_id" => @unknown}

      for {installed, reason} <- [
            {Map.delete(@none, "host_id"), :host_unreported},
            {Map.delete(strange, "host_id"), :host_unreported},
            {strange, :host_unknown},
            {%{@none | "state" => "invalid"}, :host_unknown},
            {%{@none | "host_id" => "host-1"}, :host_unknown},
            {%{@none | "host_id" => 7}, :host_unknown}
          ] do
        assert settle(ctx, installed) == {:error, reason}
        assert status(ctx).host_id == nil
        assert files(ctx) == []
        assert Key.load(ctx.state, ctx.uid) == {:error, :missing}
        assert Identity.seed(ctx.state, ctx.uid) == {:error, :host_unknown}
      end
    end

    test "a new disk gets the same ID and the same keys", ctx do
      report = first!(ctx)
      assert settle(ctx, @none) == :ok
      assert installed(ctx) == report
      assert settle(ctx, report) == :ok
      assert events(ctx, ExOSHost) == ["make", "install", "new_disk", "install"]
      assert events(ctx, ExOSReaderKey) == ["make", "activate"]
    end
  end

  describe "the first keys" do
    test "are on disk and work before exOS can learn them", ctx do
      :ok = settle(ctx, @none)
      %{next_reader_key: id, reader_key: nil} = status(ctx)
      assert files(ctx) == [id]
      assert band(File.lstat!(file(ctx, id)).mode, 0o777) == 0o600
      assert {:ok, _} = Key.load(ctx.state, ctx.uid)
      # Not current before the appliance names it.
      assert states(ctx) == %{id => "new"}
      assert settle(ctx, installed(ctx)) == :ok
      assert states(ctx) == %{id => "current"}
    end

    test "a stop after the file and before the record leads to no second key", ctx do
      {:ok, key} = ReaderKey.create(ctx.state, ctx.uid)
      assert settle(ctx, @none) == :ok
      assert files(ctx) == [key.id]
      assert status(ctx).next_reader_key == key.id
    end

    test "a stop before delivery sends the same key", ctx do
      :ok = settle(ctx, @none)
      report = installed(ctx)
      assert settle(ctx, @none) == :ok
      assert installed(ctx) == report
    end

    test "a deleted file is reported, and no other key is made", ctx do
      %{"reader_key_id" => id} = report = first!(ctx)
      bytes = File.read!(file(ctx, id))
      File.rm!(file(ctx, id))

      # Also for a root that has no seed any more, or a new disk.
      for installed <- [report, %{@none | "host_id" => report["host_id"]}, @none] do
        assert settle(ctx, installed) == {:error, {:reader_key, :missing}}
        assert Identity.readable(ctx.state, ctx.uid) == {:error, {:reader_key, :missing}}
        assert files(ctx) == []
      end

      # The file comes back from a backup of the Mac.
      File.write!(file(ctx, id), bytes)
      File.chmod!(file(ctx, id), 0o600)
      assert Identity.readable(ctx.state, ctx.uid) == :ok
      assert settle(ctx, report) == :ok
      assert status(ctx).problem == nil
    end

    test "an unsafe file is refused and left alone, also by a replacement", ctx do
      %{"reader_key_id" => id} = report = first!(ctx)
      File.chmod!(file(ctx, id), 0o644)
      assert settle(ctx, report) == {:error, {:reader_key, :unsafe}}
      assert replace(ctx, confirmed: true, lose: true) == {:error, {:reader_key, :unsafe}}
      assert band(File.lstat!(file(ctx, id)).mode, 0o777) == 0o644
      assert files(ctx) == [id]
    end

    test "a key that only the appliance knows is missing until its file is back", ctx do
      first = first!(ctx)
      newer = %{first | "reader_key_id" => @unknown, "sha256" => @unknown}
      assert settle(ctx, newer) == {:error, {:reader_key, :missing}}
      # exOS seals to it, so a key that opens older content does not help.
      assert Identity.readable(ctx.state, ctx.uid) == {:error, {:reader_key, :missing}}
      assert states(ctx) == %{first["reader_key_id"] => "retired", @unknown => "current"}
      assert files(ctx) == [first["reader_key_id"]]

      # Nothing that is not a key ID is recorded.
      for odd <- ["x", 7, String.upcase(@unknown)] do
        settle(ctx, %{newer | "reader_key_id" => odd})
        assert map_size(states(ctx)) == 2
      end
    end

    test "a missing signing key is made only while no disk has this host", ctx do
      report = first!(ctx)
      File.rm!(Key.path(ctx.state))
      assert settle(ctx, report) == {:error, {:signing_key, :missing}}
      refute File.exists?(Key.path(ctx.state))
      assert settle(ctx, @none) == :ok
      assert {:ok, _} = Key.load(ctx.state, ctx.uid)
    end
  end

  describe "a replacement" do
    test "changes nothing before it is confirmed or without a key", ctx do
      assert replace(ctx, confirmed: true) == {:error, :no_reader_key}
      report = first!(ctx)
      assert replace(ctx, []) == {:error, :replacement_not_confirmed}
      assert replace(ctx, confirmed: "yes") == {:error, :replacement_not_confirmed}
      assert installed(ctx) == report
      assert files(ctx) == [report["reader_key_id"]]
    end

    test "keeps every earlier key, and each opens its own content", ctx do
      first = first!(ctx)["reader_key_id"]
      {:ok, second} = replace(ctx, confirmed: true)
      :ok = settle(ctx, installed(ctx))
      {:ok, third} = replace(ctx, confirmed: true)
      :ok = settle(ctx, installed(ctx))

      assert states(ctx) ==
               %{first => "retired", second => "retired", third => "current"}

      assert %{reader_key: ^third, next_reader_key: nil, problem: nil} = status(ctx)

      for id <- [first, second, third] do
        {:ok, key} = ReaderKey.load(ctx.state, ctx.uid, id)
        {:ok, envelope} = Seal.seal(key.pair.public_key, @context, id)
        assert Seal.open(key.pair, @context, envelope) == {:ok, id}
      end
    end

    test "that was stopped goes on with the same key, wherever it stopped", ctx do
      report = first!(ctx)
      {:ok, next} = replace(ctx, confirmed: true)
      # Before delivery: the appliance still has the old one, and so has Macus.
      assert settle(ctx, report) == :ok
      assert %{reader_key: old, next_reader_key: ^next} = status(ctx)
      assert old == report["reader_key_id"]
      assert installed(ctx)["reader_key_id"] == next
      # The command again.
      assert replace(ctx, confirmed: true) == {:ok, next}
      # After the appliance took it and before Macus recorded that.
      assert settle(ctx, installed(ctx)) == :ok
      assert %{reader_key: ^next, next_reader_key: nil} = status(ctx)
      assert length(files(ctx)) == 2
    end

    test "of several commands at once makes one next key", ctx do
      first!(ctx)

      results =
        1..8
        |> Task.async_stream(fn _ -> replace(ctx, confirmed: true) end, timeout: 60_000)
        |> Enum.map(&elem(&1, 1))

      assert [{:ok, next}] = Enum.uniq(results)
      assert Enum.count(Map.values(states(ctx)), &(&1 == "new")) == 1
      assert status(ctx).next_reader_key == next
    end

    test "of a lost key needs its own option, and agents wait for exOS to have it", ctx do
      report = first!(ctx)
      lost = report["reader_key_id"]
      File.write!(file(ctx, lost), "{}")

      for opts <- [[], [confirmed: true], [confirmed: true, lose: "yes"]] do
        assert replace(ctx, opts) == {:error, {:sealed_content, :invalid}}
      end

      assert replace(ctx, lose: true) == {:error, :replacement_not_confirmed}
      assert files(ctx) == [lost]

      {:ok, next} = replace(ctx, confirmed: true, lose: true)
      assert settle(ctx, report) == :ok
      assert Identity.readable(ctx.state, ctx.uid) == {:error, {:reader_key, :invalid}}
      assert settle(ctx, installed(ctx)) == :ok
      assert Identity.readable(ctx.state, ctx.uid) == :ok
      assert states(ctx) == %{lost => "retired", next => "current"}
      assert File.read!(file(ctx, lost)) == "{}"
    end

    test "whose own key is lost before it arrived starts anew", ctx do
      first!(ctx)
      {:ok, next} = replace(ctx, confirmed: true)
      File.rm!(file(ctx, next))
      # exOS may have it already.
      assert replace(ctx, confirmed: true) == {:error, {:sealed_content, :missing}}
      assert {:ok, other} = replace(ctx, confirmed: true, lose: true)
      assert states(ctx)[next] == "retired"
      assert status(ctx).next_reader_key == other
    end
  end

  # An appliance that keeps a root and a data disk.
  defp appliance!(ctx) do
    appliance = start_supervised!({Agent, fn -> %{report: @none, sent: []} end})

    handler = fn
      %{method: "GET", target: "/runtime/health"} ->
        %{status: 200, body: %{exos_seed: Agent.get(appliance, & &1.report)}}

      %{method: "PUT", target: "/exos/seed", body: body} ->
        document = Jason.decode!(body)
        reader = Base.url_decode64!(document["reader"]["public_key"], padding: false)

        report = %{
          "state" => "installed",
          "sha256" => ReaderKey.id(body),
          "reader_key_id" => ReaderKey.id(reader),
          "host_id" => document["host_id"]
        }

        Agent.update(appliance, &%{&1 | report: report, sent: [body | &1.sent]})
        %{status: 200, body: Map.delete(report, "host_id")}
    end

    path = Configuration.runtime_socket(ctx.state)
    start_supervised!({HTTPFixture, transport: :gen_tcp, path: path, handler: handler})
    appliance
  end

  defp deliver!(ctx) do
    # As a release sets them. Only the state is given here.
    Application.put_env(:macus, SeedDelivery,
      seed: {Identity, :seed, [ctx.state, ctx.uid]},
      settle: {Identity, :settle, [ctx.state, ctx.uid]},
      interval_ms: 3_600_000
    )

    on_exit(fn -> Application.delete_env(:macus, SeedDelivery) end)
    gateway = struct(Macus.Gateway, state: ctx.state, uid: ctx.uid)
    [spec] = SeedDelivery.child_specs(gateway)
    start_supervised!(spec)
  end

  defp eventually(check, left \\ 500) do
    cond do
      check.() -> :ok
      left == 0 -> flunk("did not happen")
      true -> Process.sleep(10) && eventually(check, left - 1)
    end
  end

  defp control(ctx, method, target, body) do
    {:ok, socket} =
      :gen_tcp.connect({:local, Control.path(ctx.state)}, 0, [:binary, active: false])

    payload = Jason.encode!(body)

    :ok =
      :gen_tcp.send(
        socket,
        "#{method} #{target} HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n" <>
          "content-type: application/json\r\ncontent-length: #{byte_size(payload)}\r\n\r\n#{payload}"
      )

    answer = read(socket, "")
    [head, body] = String.split(answer, "\r\n\r\n", parts: 2)
    <<"HTTP/1.1 ", status::binary-size(3), _::binary>> = head
    {String.to_integer(status), body}
  end

  defp read(socket, read) do
    case :gen_tcp.recv(socket, 0, 30_000) do
      {:ok, more} -> read(socket, read <> more)
      {:error, :closed} -> read
    end
  end

  test "is made, delivered, replaced and reported without a byte of a key", ctx do
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: :warning) end)
    [spec] = Control.child_specs(ctx.store)
    start_supervised!(spec)
    appliance = appliance!(ctx)

    {answers, log} =
      with_log([level: :debug], fn ->
        pid = deliver!(ctx)
        eventually(fn -> status(ctx).reader_key != nil end)
        %{reader_key: first} = status(ctx)
        shown = control(ctx, "GET", "/control/exos", %{})
        refused = control(ctx, "POST", "/control/exos/reader-key", %{})
        replaced = control(ctx, "POST", "/control/exos/reader-key", %{"confirm" => true})
        # Without waiting for the interval, which is an hour.
        eventually(fn -> status(ctx).reader_key not in [first, nil] end)
        %{reader_key: second} = status(ctx)

        File.write!(file(ctx, second), "{}")
        lost = control(ctx, "POST", "/control/exos/reader-key", %{"confirm" => true})
        broken = control(ctx, "GET", "/control/exos", %{})
        SeedDelivery.kick(ctx.state)
        eventually(fn -> SeedDelivery.problem(ctx.state) == {:reader_key, :invalid} end)
        # A forced crash prints the state of the process.
        ref = Process.monitor(pid)
        Process.exit(pid, :crash)
        assert_receive {:DOWN, ^ref, _, _, _}

        assert {200, body} = shown
        assert Jason.decode!(body)["reader_key"] == first
        assert Jason.decode!(body)["problem"] == nil
        assert {400, _} = refused
        assert {200, body} = replaced
        assert Jason.decode!(body) == %{"next_reader_key" => second}
        assert {409, body} = lost

        assert %{"code" => "conflict", "message" => text} =
                 Jason.decode!(body)["error"]

        assert text =~ "can never be opened again"
        assert {200, body} = broken
        assert %{"code" => "reader_key_invalid"} = Jason.decode!(body)["problem"]
        [shown, refused, replaced, lost, broken]
      end)

    # One seed for each key, and none for the lost one.
    sent = Agent.get(appliance, & &1.sent)
    assert length(sent) == 2

    [first | _] = Map.keys(states(ctx)) -- [status(ctx).reader_key]
    {:ok, %{pair: pair}} = ReaderKey.load(ctx.state, ctx.uid, first)
    {:ok, pem} = File.read(Key.path(ctx.state))
    database = File.read!(Store.path(ctx.state))
    database = database <> File.read!(Store.path(ctx.state) <> "-wal")
    everywhere = [log, inspect(answers), database, inspect(status(ctx)) | sent]

    for secret <- [pair.mlkem768, pair.x25519], place <- everywhere do
      part = binary_part(secret, 0, 24)
      refute place =~ part
      refute place =~ Base.url_encode64(part, padding: false)
      refute place =~ Base.encode16(part, case: :lower)
      refute place =~ inspect(part, limit: :infinity)
    end

    [line | _] = pem |> String.split("\n") |> Enum.drop(1)
    for place <- everywhere, do: refute(place =~ line)
  end
end
