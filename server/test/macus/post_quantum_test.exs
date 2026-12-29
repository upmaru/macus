defmodule Macus.PostQuantumTest do
  # Global build, gateway and state configuration.
  use ExUnit.Case, async: false

  alias Macus.{Build, Gateway, PostQuantum}

  @revision String.duplicate("ab12", 10)

  # The runtime's own answer without one algorithm.
  defp without(name) do
    fn kind -> List.delete(:crypto.supports(kind), name) end
  end

  test "this runtime has both algorithms, from OpenSSL 3.5 or later" do
    assert PostQuantum.check() == :ok
    assert [_, major, minor] = Regex.run(~r/\AOpenSSL (\d+)\.(\d+)\./, PostQuantum.openssl())
    assert {String.to_integer(major), String.to_integer(minor)} >= {3, 5}
    assert String.to_integer(System.otp_release()) >= 28
  end

  test "each missing algorithm is named, also when the runtime does not know its kind" do
    for name <- [:mlkem768, :mldsa65] do
      assert {:error, {:crypto_not_post_quantum, [^name]} = reason} =
               PostQuantum.check(without(name))

      assert PostQuantum.describe(reason) =~ "crypto_not_post_quantum"
      assert PostQuantum.describe(reason) =~ "lacks #{name}."
    end

    unknown_kems = fn
      :kems -> raise FunctionClauseError
      kind -> :crypto.supports(kind)
    end

    assert PostQuantum.check(unknown_kems) == {:error, {:crypto_not_post_quantum, [:mlkem768]}}

    assert PostQuantum.check(fn _ -> [] end) ==
             {:error, {:crypto_not_post_quantum, [:mlkem768, :mldsa65]}}
  end

  describe "server start" do
    setup do
      root = Path.join(System.tmp_dir!(), "macus-pq-#{System.unique_integer([:positive])}")
      state = Path.join(root, "state")
      File.mkdir_p!(state)
      for dir <- [root, state], do: File.chmod!(dir, 0o700)

      previous =
        for key <- [Build, Gateway, :state_dir], do: {key, Application.fetch_env(:macus, key)}

      on_exit(fn ->
        for {key, value} <- previous do
          case value do
            {:ok, value} -> Application.put_env(:macus, key, value)
            :error -> Application.delete_env(:macus, key)
          end
        end

        File.rm_rf!(root)
      end)

      Application.put_env(:macus, Build, revision: @revision)
      Application.put_env(:macus, :state_dir, state)

      Application.put_env(:macus, Gateway,
        serve: true,
        expected_revision: @revision,
        owner_uid: File.lstat!(state).uid
      )

      %{state: state}
    end

    # Every path below the state with its bytes, mode and times.
    defp tree(state) do
      for path <- [state | Path.wildcard(Path.join(state, "**"), match_dot: true)] do
        stat = File.lstat!(path)
        {path, stat.inode, stat.mode, stat.mtime, stat.ctime, File.read(path)}
      end
    end

    test "refuses before it changes a new or an existing state", context do
      for prepare <- [
            fn -> :ok end,
            fn ->
              # What a start leaves behind, with a store an older version wrote.
              server = Path.join(context.state, "server")
              File.mkdir_p!(server)
              File.chmod!(server, 0o700)
              File.write!(Path.join(server, "macus.db"), "an older store")
              File.chmod!(Path.join(server, "macus.db"), 0o600)
            end
          ],
          name <- [:mlkem768, :mldsa65] do
        prepare.()
        before = tree(context.state)

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert Macus.Application.start(:normal, supports: without(name)) ==
                     {:error, {:crypto_not_post_quantum, [name]}}
          end)

        assert log =~ "crypto_not_post_quantum"
        assert log =~ "lacks #{name}."
        assert tree(context.state) == before
      end
    end

    test "with both algorithms the same start goes on to prepare the state", context do
      # The test's own server holds the supervisor's name, so this start ends there.
      assert {:error, {:already_started, _}} = Macus.Application.start(:normal, [])
      assert File.regular?(Path.join(context.state, "server/gateway.key"))
      assert File.regular?(Path.join(context.state, "server/macus.db"))
    end
  end
end
