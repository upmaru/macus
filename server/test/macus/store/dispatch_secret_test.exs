defmodule Macus.Store.DispatchSecretTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias Macus.Configuration
  alias Macus.Store.DispatchSecret

  setup do
    root = Path.join(System.tmp_dir!(), "macus-dispatch-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    %{state: state, server: server, uid: File.lstat!(root).uid}
  end

  test "is created once, private to the owner, also by callers at the same time", ctx do
    secrets =
      1..8
      |> Task.async_stream(fn _ -> DispatchSecret.fetch(ctx.state, ctx.uid) end)
      |> Enum.map(fn {:ok, {:ok, secret}} -> secret end)

    assert [secret] = Enum.uniq(secrets)
    assert {:ok, ^secret} = DispatchSecret.fetch(ctx.state, ctx.uid)
    assert File.ls!(ctx.server) == ["dispatch-digest.key"]
    assert %{type: :regular, mode: mode, size: 32} = File.lstat!(DispatchSecret.path(ctx.state))
    assert band(mode, 0o777) == 0o600
    refute inspect(secret) =~ inspect(secret.bytes)
  end

  test "makes the same digest for the same body, and another with another secret", ctx do
    {:ok, first} = DispatchSecret.fetch(ctx.state, ctx.uid)
    File.rm!(DispatchSecret.path(ctx.state))
    {:ok, second} = DispatchSecret.fetch(ctx.state, ctx.uid)
    assert first.id != second.id
    assert DispatchSecret.digest(first, "a") == DispatchSecret.digest(first, "a")
    assert DispatchSecret.digest(first, "a") != DispatchSecret.digest(first, "b")
    assert DispatchSecret.digest(first, "a") != DispatchSecret.digest(second, "a")
  end

  # A stored digest must still fit after an update of Macus.
  test "has a fixed ID and digest for a given secret", ctx do
    path = DispatchSecret.path(ctx.state)
    File.write!(path, String.duplicate("k", 32))
    File.chmod!(path, 0o600)
    {:ok, secret} = DispatchSecret.fetch(ctx.state, ctx.uid)
    assert secret.id == "eea7016e2ed8ebe4c6cbff146f9d23e5cf094c52aee052aad304b6fa0040abbf"

    assert DispatchSecret.digest(secret, "body") ==
             "281134ea74332cd0223c25573a04e137ade77dfc0e426a9a36a3042494064bf9"
  end

  test "refuses a file that others can reach, a link and an open directory, and keeps it", ctx do
    {:ok, secret} = DispatchSecret.fetch(ctx.state, ctx.uid)
    path = DispatchSecret.path(ctx.state)

    File.chmod!(path, 0o640)
    assert {:error, :unsafe} = DispatchSecret.fetch(ctx.state, ctx.uid)
    File.chmod!(path, 0o600)
    assert {:error, :unsafe} = DispatchSecret.fetch(ctx.state, ctx.uid + 1)

    File.chmod!(ctx.server, 0o755)
    assert {:error, :unsafe} = DispatchSecret.fetch(ctx.state, ctx.uid)
    File.chmod!(ctx.server, 0o700)

    moved = path <> ".moved"
    File.rename!(path, moved)
    File.ln_s!(moved, path)
    assert {:error, :unsafe} = DispatchSecret.fetch(ctx.state, ctx.uid)
    File.rename!(moved, path)
    assert {:ok, ^secret} = DispatchSecret.fetch(ctx.state, ctx.uid)

    for bytes <- ["", "short", String.duplicate("k", 33)] do
      File.write!(path, bytes)
      assert {:error, :invalid} = DispatchSecret.fetch(ctx.state, ctx.uid)
      assert File.read!(path) == bytes
    end

    File.rm_rf!(ctx.server)
    assert {:error, :missing} = DispatchSecret.fetch(ctx.state, ctx.uid)
  end
end
