defmodule Macus.ExOS.PreviewTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  require Logger

  alias Macus.{Configuration, Store}
  alias Macus.Control.Router
  alias Macus.ExOS.Client.Response
  alias Macus.ExOS.{Preview, ReaderKey, Seal}
  alias Macus.Store.ExOSIdentity
  alias Macus.TestSupport.{DexFixtures, StoreFixtures}

  @execution "019b4a5e-0000-7000-8000-000000000001"
  @content "019b4a5e-0000-7000-8000-000000000002"
  @other "019b4a5e-0000-7000-8000-000000000003"
  @plan String.duplicate("a", 64)
  @marker "sample-preview-only"
  @unreadable {:error, :content_unreadable}

  setup tags do
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    server = Path.join(root, "server")
    File.mkdir!(server)
    File.chmod!(server, 0o700)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    store = StoreFixtures.start!(state, uid)
    {:ok, key} = ReaderKey.create(state, uid)

    host =
      Store.run(state, fn ->
        host = ExOSIdentity.make_host!()
        unless tags[:uninstalled], do: ExOSIdentity.move_host!("install")
        :ok = ExOSIdentity.first_reader_key!(key.id)
        unless tags[:unreported], do: ExOSIdentity.reported_reader_key!(key.id)
        host.host_id
      end)

    conn = Plug.Test.conn(:get, "/control") |> Plug.Conn.put_private(:macus_store, store)

    item = %{
      "sequence" => 42,
      "status" => "pending",
      "approval_id" => @execution,
      "execution_id" => @execution,
      "step_id" => "1",
      "operation_id" => "incus_instance_create",
      "contract_version" => "1",
      "expires_at" => System.os_time(:millisecond) + 120_000,
      "plan_sha256" => @plan
    }

    %{conn: conn, store: store, host: host, key: key, item: item}
  end

  # ExOS.Capability.Approvals.shown/1, with the provider's create preview.
  defp shown(ctx) do
    %{
      "gateway" => "macus",
      "target" => "local",
      "principal" => "agent:sample",
      "operation_id" => "incus_instance_create",
      "contract_version" => "1",
      "effects" => "destructive",
      "approval_id" => @execution,
      "expires_at" => ctx.item["expires_at"],
      "preview" => %{
        "project" => "sample",
        "name" => "web",
        "type" => "container",
        "description" => "\e[31m" <> @marker,
        "start" => true,
        "ephemeral" => false,
        "image" => %{"remote" => "local", "fingerprint" => String.duplicate("b", 64)},
        "profiles" => ["default"],
        "networks" => ["agents0"],
        "config" => %{"limits.cpu" => "2"},
        "devices" => %{"root" => %{"type" => "disk", "path" => "/"}},
        "restricted" => %{"config" => [], "devices" => []},
        "omitted" => %{"config" => ["environment.PASSWORD"], "devices" => %{"root" => ["source"]}}
      }
    }
  end

  # ExOS.Journal.Content.context/2 and the response of ExOS.Journal.Reader.
  defp envelope(ctx, value) do
    bytes = if is_binary(value), do: value, else: Jason.encode!(value)
    {:ok, sealed} = Seal.seal(ctx.key.pair.public_key, "journal/#{ctx.host}/#{@content}", bytes)

    %{
      "sequence" => 42,
      "content" => %{"id" => @content, "key_id" => ctx.key.id, "length" => byte_size(bytes)},
      "content_sha256" => Base.encode16(:crypto.hash(:sha256, sealed), case: :lower),
      "sealed" => sealed
    }
  end

  defp reply(body, status \\ 200) do
    bytes = if is_binary(body), do: body, else: Jason.encode!(body)
    %Response{status: status, headers: [], body: bytes}
  end

  defp open(ctx, body), do: Preview.open(ctx.conn, ctx.item, reply(body))

  test "opens only what the owner needs for this execution and preserves omissions", ctx do
    shown = shown(ctx)
    assert {:ok, preview} = open(ctx, envelope(ctx, shown))
    assert preview.execution_id == @execution
    assert preview.step_id == "1"
    assert preview.expires_at == ctx.item["expires_at"]
    assert preview.plan_sha256 == @plan
    assert preview.principal == "agent:sample"
    assert preview.preview == shown["preview"]
    assert preview.comparison == nil
    refute inspect(preview) =~ @marker
  end

  test "an operator event carries the stage and the sealed comparison is beside the preview",
       ctx do
    comparison = %{
      "normal" => nil,
      "inside" => false,
      "asks_because" => ["no_normal", "hidden_value"],
      "differs" => [],
      "use" => %{"instances" => 0, "cpu" => 0, "memory_bytes" => 0, "disk_bytes" => 0},
      "suggested" => nil
    }

    shown = Map.put(shown(ctx), "comparison", comparison)
    item = Map.put(ctx.item, "stage", "awaiting_approval")
    assert {:ok, opened} = open(%{ctx | item: item}, envelope(ctx, shown))
    assert opened.comparison == comparison
    assert opened.preview == shown["preview"]

    max = 9_007_199_254_740_991
    boundary = put_in(shown, ["comparison", "use", "disk_bytes"], max)
    assert {:ok, _} = open(ctx, envelope(ctx, boundary))

    for amount <- [1.5, 2.0, max + 1, -max - 1] do
      invalid = put_in(shown, ["comparison", "use", "disk_bytes"], amount)
      assert @unreadable == open(ctx, envelope(ctx, invalid))
    end
  end

  test "the owner router keeps the control prefix and marks the connection", ctx do
    conn = Plug.Test.conn(:get, "/control/exos") |> Router.call(%{store: ctx.store})
    assert conn.status == 200
    assert conn.path_info == ["control", "exos"]
    assert {:ok, _} = Preview.open(conn, ctx.item, reply(envelope(ctx, shown(ctx))))
  end

  test "a public request or bearer never gets even a content error", ctx do
    response = reply(envelope(ctx, shown(ctx)))

    for conn <- [
          Plug.Test.conn(:get, "/mcp"),
          Plug.Test.conn(:get, "/live"),
          Plug.Test.conn(:get, "/control"),
          %{ctx.conn | path_info: ["mcp"]},
          %{ctx.conn | path_info: ["live"]},
          Plug.Conn.put_req_header(ctx.conn, "authorization", "Bearer example")
        ] do
      assert {:error, :not_permitted} = Preview.open(conn, ctx.item, response)
      assert {:error, :not_permitted} = Preview.open(conn, nil, nil)
    end
  end

  test "the pending item is complete, unambiguous and has not ended", ctx do
    body = envelope(ctx, shown(ctx))

    for field <- Map.keys(ctx.item) do
      assert @unreadable == open(%{ctx | item: Map.delete(ctx.item, field)}, body)
    end

    for {field, value} <- [
          {"status", "approved"},
          {"status", "denied"},
          {"stage", "not_submitted"},
          {"step_id", "other"},
          {"execution_id", @other},
          {"approval_id", @other},
          {"operation_id", "incus_instance_delete"},
          {"contract_version", "2"},
          {"plan_sha256", @marker},
          {"sequence", 43},
          {"sequence", 42.0},
          {"expires_at", ctx.item["expires_at"] + 1},
          {"extra", true}
        ] do
      assert @unreadable == open(%{ctx | item: Map.put(ctx.item, field, value)}, body)
    end

    expired = %{ctx | item: Map.put(ctx.item, "expires_at", System.os_time(:millisecond))}
    assert @unreadable == open(expired, envelope(expired, shown(expired)))
  end

  test "refuses a different entry, host, length, digest or key", ctx do
    body = envelope(ctx, shown(ctx))

    for wrong <- [
          put_in(body, ["content", "id"], @other),
          put_in(body, ["content", "key_id"], @plan),
          put_in(body, ["content", "length"], 1),
          Map.put(body, "content_sha256", @plan),
          Map.put(body, "sequence", 43),
          envelope(%{ctx | host: "another-host"}, shown(ctx))
        ] do
      assert @unreadable == open(ctx, wrong)
    end
  end

  test "the content and reply stay within the byte limits", ctx do
    shown = Jason.encode!(shown(ctx))
    content = shown <> :binary.copy(" ", 4_194_304 - byte_size(shown))
    body = envelope(ctx, content)
    assert {:ok, _} = open(ctx, body)
    assert @unreadable == open(ctx, put_in(body, ["content", "length"], 4_194_305))

    bytes = Jason.encode!(envelope(ctx, shown))
    reply = bytes <> :binary.copy(" ", 16 * 1_048_576 - byte_size(bytes))
    assert {:ok, _} = open(ctx, reply)
    assert @unreadable == open(ctx, reply <> " ")
  end

  test "checks all the sealed bindings and fails closed on a malformed preview", ctx do
    shown = shown(ctx)

    for {field, value} <- [
          {"gateway", "another"},
          {"target", "another"},
          {"principal", "macus:owner"},
          {"operation_id", "incus_instance_delete"},
          {"contract_version", "2"},
          {"expires_at", ctx.item["expires_at"] + 1},
          {"approval_id", @other},
          {"effects", "read"},
          {"input", %{}},
          {"comparison", []},
          {"comparison", %{}},
          {"preview", %{}}
        ] do
      assert @unreadable == open(ctx, envelope(ctx, Map.put(shown, field, value)))
    end

    for invalid <- [
          Map.delete(shown, "approval_id"),
          put_in(shown, ["preview", "omitted", "config"], ["limits.cpu"]),
          put_in(shown, ["preview", "omitted", "devices"], %{"missing" => ["source"]}),
          put_in(shown, ["preview", "omitted", "devices", "root"], "source"),
          String.replace(Jason.encode!(shown), ~s("name":"web"), ~s("name":"other","name":"web")),
          "{" <> @marker
        ] do
      assert @unreadable == open(ctx, envelope(ctx, invalid))
    end

    bytes = Jason.encode!(envelope(ctx, shown))

    assert @unreadable ==
             open(ctx, String.replace(bytes, ~s("sequence":42), ~s("sequence":43,"sequence":42)))
  end

  test "a retired key is selected by ID, and a missing file is never recreated", ctx do
    body = envelope(ctx, shown(ctx))
    %{state: state, uid: uid} = ctx.store
    {:ok, next} = ReaderKey.create(state, uid)
    :ok = Store.run(state, fn -> ExOSIdentity.reported_reader_key!(next.id) end)
    assert {:ok, _} = open(ctx, body)
    assert @unreadable == open(ctx, put_in(body, ["content", "key_id"], next.id))
    path = ReaderKey.path(state, ctx.key.id)
    File.rename!(path, path <> ".missing")
    assert {:error, :reader_key_missing} = open(ctx, body)
    refute File.exists?(path)
    assert {:ok, _} = open(ctx, envelope(%{ctx | key: next}, shown(ctx)))
  end

  @tag :uninstalled
  test "a chosen host cannot open a preview until installed", ctx do
    body = envelope(ctx, shown(ctx))
    assert @unreadable == open(ctx, body)
    Store.run(ctx.store.state, fn -> ExOSIdentity.move_host!("install") end)
    assert {:ok, _} = open(ctx, body)
  end

  @tag :unreported
  test "a new reader key must first be confirmed by exOS", ctx do
    body = envelope(ctx, shown(ctx))
    assert @unreadable == open(ctx, body)
    Store.run(ctx.store.state, fn -> ExOSIdentity.reported_reader_key!(ctx.key.id) end)
    assert {:ok, _} = open(ctx, body)
  end

  test "a new disk cannot use an earlier pending response", ctx do
    envelope = envelope(ctx, shown(ctx))
    assert {:ok, _} = open(ctx, envelope)
    Store.run(ctx.store.state, fn -> ExOSIdentity.move_host!("new_disk") end)
    assert @unreadable == open(ctx, envelope)
  end

  test "only a confirmed removal says content_removed", ctx do
    gone = %{"error" => %{"code" => "journal_content_removed", "retryable" => false}}
    assert {:error, :content_removed} = Preview.open(ctx.conn, ctx.item, reply(gone, 410))
    assert @unreadable == Preview.open(ctx.conn, ctx.item, reply(gone, 404))
    assert @unreadable == Preview.open(ctx.conn, ctx.item, reply(@marker, 410))
  end

  test "the store, errors and logs disclose no preview text", ctx do
    sealed = envelope(ctx, shown(ctx))
    invalid = envelope(ctx, Map.put(shown(ctx), "gateway", "another"))

    log =
      capture_log(fn ->
        assert {:ok, _} = open(ctx, sealed)
        assert @unreadable == open(ctx, invalid)
        Logger.warning("preview fixture opened")
      end)

    assert log =~ "preview fixture opened"
    refute log =~ @marker

    for file <- Path.wildcard(ctx.store.path <> "*") do
      refute File.read!(file) =~ @marker
    end
  end

  test "opening a preview hides the process dictionary from OTP crash reports", ctx do
    assert crash_shows_sentinel?(fn -> :ok end)
    sealed = envelope(ctx, shown(ctx))
    refute crash_shows_sentinel?(fn -> {:ok, _} = open(ctx, sealed) end)
  end

  # A plain spawn never reports its dictionary. Inspect proc_lib's report
  # before Logger can discard it. Only the fixture process is intercepted.
  defp crash_shows_sentinel?(prepare) do
    pid =
      :proc_lib.spawn(fn ->
        receive do
          :start -> prepare.()
        after
          5_000 -> exit(:normal)
        end

        Process.put(:preview_fixture, "harmless-sentinel")
        raise "forced preview fixture failure"
      end)

    ref = Process.monitor(pid)

    filter = fn
      %{
        meta: %{pid: ^pid},
        msg: {:report, %{label: {:proc_lib, :crash}, report: [info, _] = report}}
      },
      parent ->
        dictionary = Keyword.fetch!(info, :dictionary)
        visible = dictionary[:preview_fixture] == "harmless-sentinel"
        text = inspect(report, limit: :infinity, printable_limit: :infinity)
        send(parent, {ref, :dictionary, visible, text =~ @marker})
        :stop

      _, _ ->
        :ignore
    end

    :ok = :logger.add_primary_filter(:preview_fixture, {filter, self()})

    try do
      send(pid, :start)
      assert_receive {^ref, :dictionary, visible, false}, 5_000
      assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 5_000
      assert {%RuntimeError{message: "forced preview fixture failure"}, _} = reason
      refute inspect(reason, limit: :infinity) =~ @marker
      visible
    after
      :ok = :logger.remove_primary_filter(:preview_fixture)
    end
  end
end
