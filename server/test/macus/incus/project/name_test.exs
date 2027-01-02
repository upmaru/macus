defmodule Macus.Incus.Project.NameTest do
  use ExUnit.Case, async: true

  alias Macus.Access.Source
  alias Macus.Incus

  defp repository(text) do
    {:ok, address} = Source.read(%{"repository" => text}, "claude")
    address
  end

  defp folder(text, agent) do
    {:ok, address} = Source.read(%{"folder" => text}, agent)
    address
  end

  # The names of these addresses, one after the other.
  defp names(addresses, present \\ []) do
    {names, _given} =
      Enum.map_reduce(addresses, %{}, fn address, given ->
        name = Incus.Project.Name.choose(address, given, present)
        {name, Map.put(given, name, address)}
      end)

    names
  end

  # Incus 7.0.1 checks a new project with both of these. The texts of the errors are
  # its own.
  defp incus(name), do: with(:ok <- project_name(name), do: api_name(name))

  # `projectValidateName` in cmd/incusd/api_project.go.
  defp project_name(name) do
    cond do
      String.contains?(name, "_") -> {:error, "Project names may not contain underscores"}
      String.contains?(name, ["'", "\""]) -> {:error, "Project names may not contain quotes"}
      name == "*" -> {:error, "Reserved project name"}
      name in [".", ".."] -> {:error, "Invalid project name"}
      true -> :ok
    end
  end

  # `IsAPIName` in shared/validate/validate.go, without slashes.
  defp api_name(name) do
    cond do
      byte_size(name) > 64 ->
        {:error, "Maximum name length is 64 characters"}

      name =~ ~r/[\s\x85\xA0]/ ->
        {:error, "Name cannot contain white space"}

      String.contains?(name, ["$", "?", "&", "+", "\"", "'", "`", "*", "/"]) ->
        {:error, "Name contains invalid character"}

      not (name =~ ~r/\A[a-zA-Z0-9]+(.*[a-zA-Z0-9]+)?\z/) ->
        {:error, "Names must start and end with an alphanumeric character"}

      true ->
        :ok
    end
  end

  describe "design decision 5" do
    test "two repositories of the same name" do
      assert names([repository("upmaru/macus"), repository("other/macus")]) ==
               ["macus", "other-macus"]
    end

    test "two that are shortened to the same" do
      assert names([repository("a/my.app"), repository("a/my_app"), repository("a/my-app")]) ==
               ["my-app", "a-my-app", "a-my-app-2"]
    end

    test "each reserved name" do
      for name <- ["default", "macus-docker", "macus-containers"] do
        assert names([repository("upmaru/" <> name)]) == ["upmaru-" <> name]
        assert names([folder(name, "claude")]) == ["claude-" <> name]
      end

      # Also if the second name is one of them.
      assert names([repository("macus/docker")], ["docker"]) == ["macus-docker-2"]
    end

    test "every project that Incus has" do
      address = repository("upmaru/macus")
      assert names([address], ["macus"]) == ["upmaru-macus"]
      assert names([address], ["Macus"]) == ["upmaru-macus"]
      assert names([address], ["upmaru-macus"]) == ["macus"]
      assert names([address], ["macus", "upmaru-macus"]) == ["upmaru-macus-2"]

      assert names([address], ["macus", "upmaru-macus", "upmaru-macus-2"]) ==
               ["upmaru-macus-3"]
    end

    test "a folder of the same name of two agents" do
      assert names([folder("notes", "claude"), folder("notes", "codex")]) ==
               ["notes", "codex-notes"]
    end

    test "a closed project whose address asks again" do
      address = repository("upmaru/macus")
      given = %{"macus" => address}

      # Its project is still in Incus, or somebody deleted it.
      assert Incus.Project.Name.choose(address, given, ["default", "macus"]) == "macus"
      assert Incus.Project.Name.choose(address, given, ["default"]) == "macus"
    end

    test "a repository that was renamed" do
      given = %{"macus" => repository("upmaru/macus")}
      renamed = repository("upmaru/macus-server")
      assert Incus.Project.Name.choose(renamed, given, ["macus"]) == "macus-server"

      # The owner gave the project the new address. The old one gets another name.
      given = %{"macus" => renamed}
      assert Incus.Project.Name.choose(renamed, given, ["macus"]) == "macus"
      assert Incus.Project.Name.choose(repository("upmaru/macus"), given, []) == "upmaru-macus"
    end

    test "a name is never given to another address, also if Incus has no such project" do
      given = %{"macus" => repository("upmaru/macus"), "notes" => nil}
      assert Incus.Project.Name.choose(repository("other/macus"), given, []) == "other-macus"
      assert Incus.Project.Name.choose(folder("notes", "claude"), given, []) == "claude-notes"
    end
  end

  test "only small letters, digits and single hyphens between them" do
    for {last, name} <- [
          {"My.App", "my-app"},
          {"a--b__c..d", "a-b-c-d"},
          {"-_.a.-_", "a"},
          {"123", "123"},
          {"_", "project"},
          {"---", "project"}
        ],
        do: assert(names([repository("upmaru/" <> last)]) == [name])

    assert names([repository("_/_"), repository("-/_"), repository("up/_")]) ==
             ["project", "project-2", "up-project"]
  end

  test "63 and 64 characters" do
    longest = String.duplicate("a", 63)
    assert names([repository("b/" <> longest)]) == [longest]
    assert names([repository("b/" <> longest <> "c")]) == [longest]

    # The cut is at a hyphen, and a name does not end with one.
    cut = String.duplicate("a", 62)
    assert names([repository("b/" <> cut <> "-c")]) == [cut]

    # With the part before it, and with a number.
    assert [^longest, second, third] =
             names([
               repository("b/" <> longest),
               repository("b/" <> longest <> "c"),
               repository("b/" <> longest <> "d")
             ])

    assert second == "b-" <> String.duplicate("a", 61)
    assert third == "b-" <> String.duplicate("a", 59) <> "-2"
    assert byte_size(third) == 63
  end

  test "a hundred addresses that are shortened to the same" do
    long = String.duplicate("a", 63)
    addresses = for number <- 1..100, do: repository("b/#{long}#{number}")
    names = names(addresses)

    assert length(Enum.uniq(names)) == 100
    assert Enum.all?(names, &(byte_size(&1) <= 63 and incus(&1) == :ok))
    assert List.last(names) == "b-" <> String.duplicate("a", 58) <> "-99"

    # Each address keeps its name.
    given = Map.new(Enum.zip(names, addresses))
    assert Enum.map(addresses, &Incus.Project.Name.choose(&1, given, [])) == names
  end

  # The test below says nothing if this copy of the rules takes everything.
  test "the rules of Incus refuse what they should" do
    for name <- ["macus", "Macus.2", "a", "a:b", String.duplicate("a", 64)],
        do: assert({name, incus(name)} == {name, :ok})

    for name <-
          ["", "a_b", "a b", "a\tb", "a/b", "-a", "a-", ".", "..", "*", "a'b", "a\"b", "a`b"] ++
            ["a$b", "a?b", "a&b", "a+b", "a*b", "a\n", String.duplicate("a", 65)],
        do: assert({^name, {:error, _}} = {name, incus(name)})
  end

  test "Incus takes every name of random addresses" do
    {names, _} =
      Enum.flat_map_reduce(1..5_000, %{}, fn _, given ->
        case Source.read(random(), "claude-#{:rand.uniform(3)}") do
          {:ok, address} ->
            name = Incus.Project.Name.choose(address, given, ["macus"])
            assert {name, incus(name)} == {name, :ok}
            assert name =~ ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/ and byte_size(name) <= 63
            assert Map.get(given, name, address) == address
            {[name], Map.put(given, name, address)}

          {:error, _} ->
            {[], given}
        end
      end)

    # Enough were read, and some of them had the same first name.
    assert length(names) > 1_000
    assert Enum.count(names, &(&1 =~ ~r/-\d+\z/)) > 10
  end

  defp random do
    case :rand.uniform(3) do
      1 -> %{"folder" => part()}
      2 -> %{"repository" => part() <> "/" <> part()}
      3 -> %{"repository" => "git.example.com/" <> Enum.map_join(1..3, "/", fn _ -> part() end)}
    end
  end

  # Mostly what is allowed. Few letters, so that names meet.
  defp part do
    letters = if :rand.uniform(20) == 1, do: ~c"a:@ \n/é$", else: ~c"aB1.-_"
    length = Enum.random([1, 2, 3, 8, 62, 63, 64, 70])
    for _ <- 1..length, into: "", do: <<Enum.random(letters)::utf8>>
  end
end
