defmodule Macus.ExOS.KeyTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias Macus.Configuration
  alias Macus.ExOS.{Key, Signer}
  alias Macus.TestSupport.ExOSVerifier
  alias Teals.MLDSA65

  setup do
    root = Path.join(System.tmp_dir!(), "macus-exos-key-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    %{state: state, server: server, uid: File.lstat!(root).uid}
  end

  test "creates one owner-private key and loads the same key again", ctx do
    assert {:error, :missing} = Key.load(ctx.state, ctx.uid)
    assert {:ok, created} = Key.create(ctx.state, ctx.uid)
    assert %File.Stat{type: :regular, mode: mode} = File.lstat!(Key.path(ctx.state))
    assert band(mode, 0o777) == 0o600
    assert File.ls!(ctx.server) == ["exos-signing.key"]

    assert {:ok, loaded} = Key.load(ctx.state, ctx.uid)
    assert {loaded.id, loaded.public_key} == {created.id, created.public_key}
    assert {:ok, signature} = MLDSA65.sign(loaded.signer, "message")
    assert :ok = MLDSA65.verify(created.public_key, "message", signature)
  end

  test "never replaces a key, also when two callers create at once", ctx do
    results =
      1..8
      |> Task.async_stream(fn _ -> Key.create(ctx.state, ctx.uid) end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert [{:ok, created}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert Enum.count(results, &(&1 == {:error, :exists})) == 7
    assert {:ok, %{id: id}} = Key.load(ctx.state, ctx.uid)
    assert id == created.id
    assert File.ls!(ctx.server) == ["exos-signing.key"]
  end

  test "refuses a key that others can reach, a link, and a missing or open directory", ctx do
    {:ok, _} = Key.create(ctx.state, ctx.uid)
    path = Key.path(ctx.state)

    File.chmod!(path, 0o640)
    assert {:error, :unsafe} = Key.load(ctx.state, ctx.uid)
    File.chmod!(path, 0o600)
    assert {:error, :unsafe} = Key.load(ctx.state, ctx.uid + 1)

    File.chmod!(ctx.server, 0o755)
    assert {:error, :unsafe} = Key.load(ctx.state, ctx.uid)
    assert {:error, :unsafe} = Key.create(ctx.state, ctx.uid)
    File.chmod!(ctx.server, 0o700)

    moved = path <> ".moved"
    File.rename!(path, moved)
    File.ln_s!(moved, path)
    assert {:error, :unsafe} = Key.load(ctx.state, ctx.uid)
    assert {:error, :exists} = Key.create(ctx.state, ctx.uid)

    File.rm_rf!(ctx.server)
    assert {:error, :missing} = Key.load(ctx.state, ctx.uid)
    assert {:error, :missing} = Key.create(ctx.state, ctx.uid)
  end

  test "refuses a damaged file, another algorithm and an oversized file", ctx do
    path = Key.path(ctx.state)
    ed25519 = :public_key.generate_key({:namedCurve, :ed25519})

    for bytes <- [
          "",
          "not a key",
          "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n",
          :public_key.pem_encode([:public_key.pem_entry_encode(:PrivateKeyInfo, ed25519)]),
          String.duplicate("a", 4097)
        ] do
      File.write!(path, bytes)
      File.chmod!(path, 0o600)
      assert {:error, :invalid} = Key.load(ctx.state, ctx.uid)
      assert File.read!(path) == bytes
    end
  end

  test "shows no private key bytes and gives the seed only public values", ctx do
    {:ok, key} = Key.create(ctx.state, ctx.uid)
    [{:PrivateKeyInfo, der, _}] = :public_key.pem_decode(File.read!(Key.path(ctx.state)))
    private = binary_part(der, byte_size(der) - 32, 32)

    assert inspect(key) == ~s(#Macus.ExOS.Key<id: "#{key.id}", ...>)
    entry = Key.seed_entry(key)
    assert Map.keys(entry) == ["key_id", "public_key"]
    assert byte_size(entry["public_key"]) == 2603
    assert Base.url_decode64!(entry["public_key"], padding: false) == key.public_key

    shown = inspect(Map.from_struct(key), limit: :infinity, printable_limit: :infinity)

    for encoded <- [
          inspect(private, limit: :infinity) |> String.trim_leading("<<") |> String.trim(">>"),
          Base.encode64(private, padding: false),
          Base.url_encode64(private, padding: false),
          Base.encode16(private, case: :lower)
        ] do
      refute shown =~ encoded
      refute inspect(entry, printable_limit: :infinity) =~ encoded
    end
  end

  test "during a rotation the seed accepts both keys until the old one ends", ctx do
    {:ok, old} = Key.create(ctx.state, ctx.uid)
    File.rename!(Key.path(ctx.state), Key.path(ctx.state) <> ".old")
    {:ok, new} = Key.create(ctx.state, ctx.uid)
    refute old.id == new.id
    ends = 1_800_000_000_000

    seed = %{
      "gateways" => [
        %{
          "id" => "macus",
          "keys" => [Map.put(Key.seed_entry(old), "not_after", ends), Key.seed_entry(new)]
        }
      ]
    }

    for {key, issued_at, expected} <- [
          {old, ends, :ok},
          {new, ends, :ok},
          {old, ends + 1, {:error, "unknown_key"}},
          {new, ends + 1, :ok}
        ] do
      claims = %{
        "audience" => "test-vz",
        "deadline" => issued_at + 1000,
        "gateway" => "macus",
        "host" => "macus.internal",
        "id" => "rotation-assertion",
        "issued_at" => issued_at,
        "key_id" => key.id,
        "method" => "GET",
        "path" => "/catalog",
        "principal" => "owner",
        "scopes" => [],
        "target" => "test-vz"
      }

      {:ok, header, nil} = Signer.sign(key.signer, claims, [], "")

      case expected do
        :ok -> assert {:ok, _} = ExOSVerifier.authenticate(seed, header)
        error -> assert ExOSVerifier.authenticate(seed, header) == error
      end
    end
  end
end
