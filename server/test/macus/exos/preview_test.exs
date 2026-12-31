defmodule Macus.ExOS.PreviewTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  require Logger

  alias Macus.{Configuration, Store}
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

  setup do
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
        ExOSIdentity.move_host!("install")
        :ok = ExOSIdentity.reported_reader_key!(key.id)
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

  test "neither the store, errors nor a process crash disclose preview text", ctx do
    sealed = envelope(ctx, shown(ctx))
    invalid = envelope(ctx, Map.put(shown(ctx), "gateway", "another"))

    log =
      capture_log(fn ->
        assert @unreadable == open(ctx, invalid)

        {pid, ref} =
          spawn_monitor(fn ->
            {:ok, result} = open(ctx, sealed)
            true = Process.flag(:sensitive, true)
            Logger.warning("preview fixture opened")
            Process.put(:preview_fixture, result.preview)
            raise "forced preview fixture failure"
          end)

        assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 5_000
        assert {%RuntimeError{message: "forced preview fixture failure"}, _} = reason
        refute inspect(reason, limit: :infinity) =~ @marker
        Logger.flush()
      end)

    assert log =~ "preview fixture opened"
    refute log =~ @marker

    for file <- Path.wildcard(ctx.store.path <> "*") do
      refute File.read!(file) =~ @marker
    end
  end
end
