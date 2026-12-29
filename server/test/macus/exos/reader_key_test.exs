defmodule Macus.ExOS.ReaderKeyTest do
  use ExUnit.Case, async: true

  import Bitwise
  import ExUnit.CaptureLog

  alias Macus.Configuration
  alias Macus.ExOS.{ReaderKey, Seal, XWing}

  @context "journal/host/019b4a5e-0000-7000-8000-000000000001"

  setup do
    root = Path.join(System.tmp_dir!(), "macus-reader-key-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    directory = Path.join(server, "exos-reader")
    %{state: state, server: server, directory: directory, uid: File.lstat!(root).uid}
  end

  test "creates an owner-private key that opens what is sealed to it", ctx do
    assert ReaderKey.list(ctx.state, ctx.uid) == {:ok, []}
    assert {:ok, key} = ReaderKey.create(ctx.state, ctx.uid)
    assert key.id == ReaderKey.id(key.pair.public_key)
    assert key.id =~ ~r/\A[0-9a-f]{64}\z/

    assert mode(ctx.directory) == 0o700
    assert mode(ReaderKey.path(ctx.state, key.id)) == 0o600
    assert File.ls!(ctx.directory) == [key.id <> ".key"]
    assert File.ls!(ctx.server) == ["exos-reader"]

    assert {:ok, loaded} = ReaderKey.load(ctx.state, ctx.uid, key.id)
    assert loaded == key
    {:ok, envelope} = Seal.seal(key.pair.public_key, @context, "content")
    assert Seal.open(loaded.pair, @context, envelope) == {:ok, "content"}
  end

  test "the file has exactly the documented fields", ctx do
    {:ok, key} = ReaderKey.create(ctx.state, ctx.uid)
    document = ctx.state |> ReaderKey.path(key.id) |> File.read!() |> Jason.decode!()

    sizes =
      for name <- ["mlkem768", "public_key", "x25519"],
          do: {name, document[name] |> Base.url_decode64!(padding: false) |> byte_size()}

    assert sizes == [{"mlkem768", 2400}, {"public_key", 1216}, {"x25519", 32}]

    assert Map.drop(document, ["mlkem768", "public_key", "x25519"]) ==
             %{"alg" => "X-Wing", "version" => 1}
  end

  test "keeps every key beside the others", ctx do
    keys = for _ <- 1..3, do: elem(ReaderKey.create(ctx.state, ctx.uid), 1)
    File.write!(Path.join(ctx.directory, ".left.tmp"), "")
    File.write!(Path.join(ctx.directory, "notes.key"), "")
    assert ReaderKey.list(ctx.state, ctx.uid) == {:ok, keys |> Enum.map(& &1.id) |> Enum.sort()}
    for key <- keys, do: assert({:ok, ^key} = ReaderKey.load(ctx.state, ctx.uid, key.id))
  end

  test "a missing key is reported and not made again", ctx do
    id = String.duplicate("0", 64)
    assert ReaderKey.load(ctx.state, ctx.uid, id) == {:error, :missing}
    refute File.exists?(ctx.directory)

    {:ok, key} = ReaderKey.create(ctx.state, ctx.uid)
    File.rm!(ReaderKey.path(ctx.state, key.id))
    assert ReaderKey.load(ctx.state, ctx.uid, key.id) == {:error, :missing}
    assert File.ls!(ctx.directory) == []
  end

  test "refuses an ID that is not one, before it makes a path of it", ctx do
    {:ok, key} = ReaderKey.create(ctx.state, ctx.uid)

    for id <- ["../exos-reader/" <> key.id, String.upcase(key.id), key.id <> "\n", "", nil] do
      assert ReaderKey.load(ctx.state, ctx.uid, id) == {:error, :invalid}
    end
  end

  test "refuses a file or directory that others can reach, and a link", ctx do
    {:ok, key} = ReaderKey.create(ctx.state, ctx.uid)
    path = ReaderKey.path(ctx.state, key.id)
    load = fn -> ReaderKey.load(ctx.state, ctx.uid, key.id) end

    for mode <- [0o640, 0o604, 0o400, 0o700] do
      File.chmod!(path, mode)
      assert load.() == {:error, :unsafe}
      assert mode(path) == mode
    end

    File.chmod!(path, 0o600)
    assert ReaderKey.load(ctx.state, ctx.uid + 1, key.id) == {:error, :unsafe}

    File.chmod!(ctx.directory, 0o750)
    assert load.() == {:error, :unsafe}
    assert ReaderKey.create(ctx.state, ctx.uid) == {:error, :unsafe}
    assert ReaderKey.list(ctx.state, ctx.uid) == {:error, :unsafe}
    File.chmod!(ctx.directory, 0o700)
    assert load.() == {:ok, key}

    moved = Path.join(ctx.server, "moved")
    File.rename!(path, moved)
    File.ln_s!(moved, path)
    assert load.() == {:error, :unsafe}

    File.rm!(path)
    File.mkdir!(path)
    assert load.() == {:error, :unsafe}
    File.rmdir!(path)

    File.rename!(moved, path)
    File.rename!(ctx.directory, moved)
    File.ln_s!(moved, ctx.directory)
    assert load.() == {:error, :unsafe}
    assert ReaderKey.create(ctx.state, ctx.uid) == {:error, :unsafe}
    assert ReaderKey.list(ctx.state, ctx.uid) == {:error, :unsafe}
  end

  test "refuses a damaged file and leaves it as it is", ctx do
    {:ok, key} = ReaderKey.create(ctx.state, ctx.uid)
    {:ok, other} = ReaderKey.create(ctx.state, ctx.uid)
    path = ReaderKey.path(ctx.state, key.id)
    bytes = File.read!(path)
    document = Jason.decode!(bytes)
    theirs = ctx.state |> ReaderKey.path(other.id) |> File.read!() |> Jason.decode!()

    # `bytes` with one value replaced, everything else as it was.
    change = fn name, value ->
      String.replace(bytes, Jason.encode!(document[name]), Jason.encode!(value))
    end

    short = fn name -> binary_part(document[name], 0, byte_size(document[name]) - 4) end

    damaged = [
      "",
      "not a key",
      "[]",
      binary_part(bytes, 0, byte_size(bytes) - 1),
      bytes <> "\n",
      # Too long.
      bytes <> String.duplicate(" ", 8192),
      # Another field, one twice, one missing and another order.
      String.replace(bytes, "{", ~s({"a":1,)),
      String.replace(bytes, "{", ~s({"alg":"X-Wing",)),
      String.replace(bytes, ~s("alg":"X-Wing",), ""),
      document |> Enum.reverse() |> Jason.OrderedObject.new() |> Jason.encode!(),
      change.("alg", "ML-KEM-768"),
      String.replace(bytes, ~s("version":1), ~s("version":2)),
      # Lengths and spelling.
      change.("public_key", short.("public_key")),
      change.("mlkem768", short.("mlkem768")),
      change.("x25519", short.("x25519")),
      change.("x25519", document["x25519"] <> "="),
      change.("x25519", 1),
      # Parts of another key.
      change.("mlkem768", theirs["mlkem768"]),
      change.("x25519", theirs["x25519"]),
      change.("public_key", theirs["public_key"]),
      # A whole key under another name.
      Jason.encode!(Jason.OrderedObject.new(Enum.sort(theirs)))
    ]

    assert Enum.uniq(damaged) == damaged

    log =
      capture_log(fn ->
        for changed <- damaged do
          assert changed != bytes
          File.write!(path, changed)
          assert ReaderKey.load(ctx.state, ctx.uid, key.id) == {:error, :invalid}
          assert File.read!(path) == changed
        end
      end)

    refute shows?(log, key.pair)

    File.write!(path, bytes)
    assert ReaderKey.load(ctx.state, ctx.uid, key.id) == {:ok, key}
  end

  test "refuses a key whose private part was changed in one byte", ctx do
    {:ok, key} = ReaderKey.create(ctx.state, ctx.uid)
    path = ReaderKey.path(ctx.state, key.id)
    bytes = File.read!(path)

    # The secret vector, the public key within and its hash. The last 32 bytes only make the
    # answer to a wrong encapsulation, so a change there changes nothing that can be opened.
    for at <- [0, 1151, 1152, 2335, 2336, 2367] do
      <<before::binary-size(at), byte, rest::binary>> = key.pair.mlkem768
      changed = Base.url_encode64(<<before::binary, bxor(byte, 1), rest::binary>>, padding: false)
      original = Base.url_encode64(key.pair.mlkem768, padding: false)
      File.write!(path, String.replace(bytes, original, changed))
      assert ReaderKey.load(ctx.state, ctx.uid, key.id) == {:error, :invalid}
    end
  end

  test "does not read a file that is too long to be a key", ctx do
    {:ok, key} = ReaderKey.create(ctx.state, ctx.uid)
    path = ReaderKey.path(ctx.state, key.id)
    assert reads_file?(fn -> assert ReaderKey.load(ctx.state, ctx.uid, key.id) == {:ok, key} end)

    File.write!(path, String.duplicate(" ", 8193))

    refute reads_file?(fn ->
             assert ReaderKey.load(ctx.state, ctx.uid, key.id) == {:error, :invalid}
           end)
  end

  test "makes no key without a private gateway directory", ctx do
    File.chmod!(ctx.server, 0o755)
    assert ReaderKey.create(ctx.state, ctx.uid) == {:error, :unsafe}
    assert File.ls!(ctx.server) == []

    File.rmdir!(ctx.server)
    assert ReaderKey.create(ctx.state, ctx.uid) == {:error, :missing}
    refute File.exists?(ctx.server)
  end

  test "several callers at once each get a whole key", ctx do
    created =
      1..6
      |> Task.async_stream(fn _ -> ReaderKey.create(ctx.state, ctx.uid) end)
      |> Enum.map(fn {:ok, {:ok, key}} -> key.id end)

    assert ReaderKey.list(ctx.state, ctx.uid) == {:ok, Enum.sort(created)}
    assert length(File.ls!(ctx.directory)) == 6
    assert File.ls!(ctx.server) == ["exos-reader"]
  end

  test "the directory never has its name before it is private", ctx do
    test = self()

    spawn_link(fn ->
      send(test, :watching)
      send(test, {:seen, watch(ctx.directory)})
    end)

    assert_receive :watching
    assert {:ok, _} = ReaderKey.create(ctx.state, ctx.uid)
    assert_receive {:seen, 0o700}, 1_000
  end

  test "an inspected key shows its ID only", ctx do
    {:ok, key} = ReaderKey.create(ctx.state, ctx.uid)
    assert inspect(key) == ~s(#Macus.ExOS.ReaderKey<id: "#{key.id}", ...>)
    refute shows?(inspect(Map.from_struct(key), limit: :infinity), key.pair)
  end

  # Whether `fun` reads a file whole, seen by tracing only the process that runs it.
  defp reads_file?(fun) do
    session = :trace.session_create(:reader_key_test, self(), [])
    task = Task.async(fn -> receive do: (:go -> fun.()) end)
    pid = task.pid
    :trace.process(session, pid, true, [:call])
    assert :trace.function(session, {:file, :read_file, :_}, true, []) > 0
    send(pid, :go)
    Task.await(task)
    delivered = :trace.delivered(session, pid)
    assert_receive {:trace_delivered, ^pid, ^delivered}
    :trace.session_destroy(session)

    receive do
      {:trace, ^pid, :call, {:file, :read_file, _}} -> true
    after
      0 -> false
    end
  end

  # The mode with which the directory first appears.
  defp watch(directory) do
    case File.lstat(directory) do
      {:ok, %File.Stat{mode: mode}} -> band(mode, 0o777)
      _ -> watch(directory)
    end
  end

  defp mode(path), do: band(File.lstat!(path).mode, 0o777)

  # Looks for the start of each private part in the spellings that code could print.
  defp shows?(text, %XWing{mlkem768: mlkem, x25519: x25519}) do
    for <<part::binary-size(12), _::binary>> <- [mlkem, x25519],
        spelling <- [
          Base.url_encode64(part, padding: false),
          Base.encode16(part, case: :lower),
          part |> :binary.bin_to_list() |> Enum.join(", ")
        ],
        reduce: false do
      found -> found or String.contains?(text, spelling)
    end
  end
end
