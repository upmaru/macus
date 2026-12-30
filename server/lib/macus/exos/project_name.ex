defmodule Macus.ExOS.ProjectName do
  @moduledoc """
  The name in Incus of the project for a repository or a folder, as in design decision
  5 of `add-agent-repo-projects`.

  1. The last part of the address: `macus` for `upmaru/macus`.
  2. If that is taken, with the part before it: `upmaru-macus`. For a folder that is the
     agent.
  3. If that is taken too, with a number: `upmaru-macus-2`.

  A name has only `a` to `z`, digits and single `-` between them, and at most 63
  characters. Incus takes more, but such a name also works as a part of a host name.

  **A name is never given to another address,** also not after its project was closed.
  The journal has only the name, and an old entry must not seem to belong to another
  repository. So the caller has to know every earlier name.
  """

  alias Macus.ExOS.RepoAddress

  @longest 63

  # Of Incus itself, and of the two ways in which Macus runs Docker.
  @reserved ["default", "macus-docker", "macus-containers"]

  @doc """
  The name for `address`.

  `given` has every name that Macus ever knew, with its address, also those of closed
  projects. A project that the owner made has none, so that is `nil`. An address that is
  in it keeps its name. `present` has the names of all projects that Incus has now,
  whoever made them.
  """
  @spec choose(RepoAddress.t(), %{String.t() => RepoAddress.t() | nil}, [String.t()]) ::
          String.t()
  def choose(%RepoAddress{} = address, given, present) do
    case Enum.find(given, fn {_name, known} -> known == address end) do
      {name, _address} -> name
      nil -> free(address, taken(given, present))
    end
  end

  # Incus tells capital letters apart. People and host names do not.
  defp taken(given, present),
    do: MapSet.new(@reserved ++ Map.keys(given) ++ present, &String.downcase/1)

  defp free(address, taken) do
    {before, last} = parts(address)
    short = clean(last, @longest)
    long = clean(before <> "-" <> short, @longest)

    [short, long]
    |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &numbered(long, &1)))
    |> Enum.find(&(&1 not in taken))
  end

  defp parts(%{kind: :folder, agent: agent, address: name}), do: {agent, name}

  # An address has a host and at least two parts, so this is never the host.
  defp parts(%{kind: :repository, address: address}) do
    [last, before | _] = address |> String.split("/") |> Enum.reverse()
    {before, last}
  end

  defp numbered(name, number) do
    ending = "-#{number}"
    clean(name, @longest - byte_size(ending)) <> ending
  end

  defp clean(text, longest) do
    text
    |> String.downcase(:ascii)
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> binary_slice(0, longest)
    |> String.trim("-")
    |> case do
      "" -> "project"
      name -> name
    end
  end
end
