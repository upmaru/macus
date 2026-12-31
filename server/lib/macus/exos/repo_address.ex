defmodule Macus.ExOS.RepoAddress do
  @moduledoc """
  The repository or the folder for which an agent asks for a project, as in design
  decision 2 of `add-agent-repo-projects`.

  The address is a claim of the agent. Macus cannot see where an agent works.

  An agent can send a link from its Git configuration, and that can have a password in
  it. So no part of a refused input leaves this module: an error is one of five words,
  and no input raises, because a crash report would have the arguments.

  A repository always has its host here, so `upmaru/macus` and
  `github.com/Upmaru/macus.git` are one address. A folder belongs to its agent, because
  two folders of the same name can be different ones. Two addresses are the same if the
  structs are equal.
  """

  # A log, an error or a crash report prints records with `inspect`.
  @derive {Inspect, except: [:address]}
  @enforce_keys [:kind, :address]
  defstruct [:kind, :address, :agent]

  @type t ::
          %__MODULE__{kind: :repository, address: String.t(), agent: nil}
          | %__MODULE__{kind: :folder, address: String.t(), agent: String.t()}

  @typedoc """
  - `:one_input`: not exactly one of `repository` and `folder`, or no text
  - `:too_long`: more than 255 bytes, for a repository with its host
  - `:link`: it has `://`, `@` or a question mark
  - `:characters`: something else than ASCII letters, digits, `.`, `_`, `-` and, in a
    repository, `/`
  - `:parts`: not a host and two or more parts, or a part that names nothing
  """
  @type refusal :: :one_input | :too_long | :link | :characters | :parts

  @most_bytes 255
  @host "github.com"

  @doc "Reads the input of `agent`, which has either `repository` or `folder`."
  @spec read(term(), String.t()) :: {:ok, t()} | {:error, refusal()}
  def read(%{"repository" => text} = input, _agent) when map_size(input) == 1 do
    with {:ok, text} <- plain(text, ~r/\A[a-z0-9._\/-]+\z/),
         {:ok, parts} <- parts(String.split(text, "/")),
         address = Enum.join(parts, "/"),
         :ok <- short(address),
         do: {:ok, %__MODULE__{kind: :repository, address: address}}
  end

  def read(%{"folder" => text} = input, agent) when map_size(input) == 1 do
    with {:ok, text} <- plain(text, ~r/\A[a-z0-9._-]+\z/),
         {:ok, [name]} <- named([text]),
         do: {:ok, %__MODULE__{kind: :folder, address: name, agent: agent}}
  end

  def read(_input, _agent), do: {:error, :one_input}

  # In small letters. Only bytes are compared, so text that is no UTF-8 is refused too.
  defp plain(text, allowed) when is_binary(text) and text != "" do
    small = String.downcase(text, :ascii)

    cond do
      byte_size(text) > @most_bytes -> {:error, :too_long}
      :binary.match(text, ["://", "@", "?"]) != :nomatch -> {:error, :link}
      not Regex.match?(allowed, small) -> {:error, :characters}
      true -> {:ok, small}
    end
  end

  defp plain(_text, _allowed), do: {:error, :one_input}

  # The first part is a host if it has a dot.
  defp parts([first | rest] = parts) do
    {host, path} = if String.contains?(first, "."), do: {first, rest}, else: {@host, parts}

    with true <- length(path) >= 2 and "" not in String.split(host, "."),
         {:ok, path} <- named(path),
         do: {:ok, [host | path]},
         else: (_ -> {:error, :parts})
  end

  # Without `.git` at the end. All of them go, so that reading an address again gives
  # the same one.
  defp named(path) do
    path = List.update_at(path, -1, &String.replace(&1, ~r/(\.git)+\z/, ""))
    if Enum.any?(path, &(&1 in ["", ".", ".."])), do: {:error, :parts}, else: {:ok, path}
  end

  defp short(address),
    do: if(byte_size(address) > @most_bytes, do: {:error, :too_long}, else: :ok)
end
