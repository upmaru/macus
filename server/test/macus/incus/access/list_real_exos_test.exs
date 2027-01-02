defmodule Macus.Incus.Access.ListRealExOSTest do
  @moduledoc false
  # exOS's own check of lists that Macus signed, with a seed that Macus built.
  # It runs in a BEAM of its own, from the compiled checkout that
  # Integration/scripts/check-exos-access-list.sh names.
  use ExUnit.Case, async: true

  alias Macus.{Configuration, Incus}
  alias Macus.ExOS.{Key, Seed}

  @source System.get_env("EXOS_ACCESS_SOURCE", "")
  if @source == "", do: @moduletag(skip: "needs a checkout of upmaru/exos")

  @now 1_800_000_000_000
  @first "9f2c61d04b7e8a35c1d2e3f405162738"
  @second "00112233445566778899aabbccddeeff"

  # Each list in turn, with the start of the VM at that time. What exOS keeps of
  # an accepted one counts for the next, as in the program.
  @check """
  alias ExOS.IncusAccess.{AccessList, Authority}
  [seed, now | lists] = System.argv()
  {:ok, authority} = Authority.load(seed, "macus")

  Enum.reduce(lists, nil, fn argument, seen ->
    [start, file] = String.split(argument, ":", parts: 2)

    case AccessList.accept(File.read!(file), authority, start, seen, String.to_integer(now)) do
      {:ok, list} ->
        projects = Enum.join(list.projects, ",")
        IO.puts("accepted \#{list.revision} \#{list.generation} \#{projects} \#{length(list.revoked)}")
        AccessList.seen(list)

      {:error, reason} ->
        IO.puts("refused \#{reason}")
        seen
    end
  end)
  """

  @tag :tmp_dir
  test "exOS accepts the lists of Macus, and only for their start and host", ctx do
    dir = Path.join(ctx.tmp_dir, "state")
    File.mkdir_p!(Path.join(dir, "server"))
    for path <- [dir, Path.join(dir, "server")], do: File.chmod!(path, 0o700)
    {:ok, state} = Configuration.new(dir)
    {:ok, key} = Key.create(state, File.lstat!(dir).uid)
    {:ok, other} = Teals.MLDSA65.generate_key() |> then(fn {:ok, key, _der} -> {:ok, key} end)

    names = %{host_id: "exos-vz-1", domain: "macus.internal", target: "exos-vz-1"}
    {:ok, seed} = Seed.build(Map.merge(names, %{gateway: "macus", keys: [key], reader: nil}))
    seed_file = Path.join(ctx.tmp_dir, "seed.json")
    File.write!(seed_file, seed.bytes)

    list = %{
      issuer: "macus",
      target: "exos-vz-1",
      issued_at: @now,
      start: @first,
      revision: 7,
      generation: 1,
      projects: ["builds", "agents"],
      revoked: []
    }

    replaced = %{
      list
      | start: @second,
        revision: 8,
        generation: 2,
        projects: [],
        revoked: [String.duplicate("ab", 32)]
    }

    steps = [
      {@first, key.signer, list, "accepted 7 1 agents,builds 0"},
      # The same number again, signed for the next start of the VM.
      {@second, key.signer, %{list | start: @second}, "accepted 7 1 agents,builds 0"},
      {@second, key.signer, list, "refused wrong_start"},
      {@second, key.signer, %{list | start: @second, projects: ["agents"]},
       "refused revision_conflict"},
      {@second, key.signer, replaced, "accepted 8 2  1"},
      {@second, key.signer, %{list | start: @second}, "refused old_generation"},
      {@second, key.signer, %{replaced | revision: 7}, "refused old_revision"},
      {@second, key.signer, %{replaced | target: "another"}, "refused wrong_target"},
      {@second, other, replaced, "refused signature_invalid"}
    ]

    lists =
      for {{start, signer, claims, _expected}, n} <- Enum.with_index(steps) do
        {:ok, text} = Incus.Access.List.sign(signer, claims)
        file = Path.join(ctx.tmp_dir, "list-#{n}")
        File.write!(file, text)
        "#{start}:#{file}"
      end

    paths =
      Path.wildcard("#{@source}/providers/exos-incus-access/_build/test/lib/*/ebin")
      |> Enum.flat_map(&["-pa", &1])

    assert paths != []

    {output, 0} =
      System.cmd("elixir", paths ++ ["-e", @check, "--", seed_file, "#{@now}" | lists],
        stderr_to_stdout: true
      )

    expected = for {_, _, _, expected} <- steps, do: expected
    assert String.split(output, "\n", trim: true) == expected
  end
end
