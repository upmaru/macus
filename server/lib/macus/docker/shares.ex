defmodule Macus.Docker.Shares do
  @moduledoc """
  Bind mounts through explicit Macus shares (design decision 6 of
  `add-docker-engine`).

  A share is the runtime configuration's `{"name", "path", "read_only"}`:
  a macOS directory the guest mounts at `/mnt/tama-shares/<name>`. A
  Docker bind source is accepted only when it is an absolute, normalized
  macOS path inside a share, and it maps to the same relative path under
  the share's guest mount:

      /Users/me/src/app  (share "src" at /Users/me/src)
        -> /mnt/tama-shares/src/app

  The guest path is the only path both engines see: the nested engine has
  each share attached at its guest mount (`devices/1`), and a native
  container's Incus disk device takes it as its source.

  The server runs on the Mac that owns the shares, so symbolic links are
  resolved on the host: the source must resolve inside the same share's
  resolved path. For a source that does not exist yet, that is the path
  it would have once created, every link on the way followed, so a
  dangling link is checked by its target, not by its own name. Relative, non-normalized and NUL-carrying sources are
  refused, as is anything outside every share. Nothing here creates,
  widens or changes a share.
  """

  @guest_root "/mnt/tama-shares"
  @max_links 40

  @type share :: %{name: String.t(), path: String.t(), read_only: boolean()}

  @doc "The guest mount of a share."
  @spec guest_path(share() | String.t()) :: String.t()
  def guest_path(%{name: name}), do: guest_path(name)
  def guest_path(name) when is_binary(name), do: Path.join(@guest_root, name)

  @doc """
  Parses the runtime configuration's `shares` list. Entries that are not
  well-formed shares are dropped, so a malformed entry never widens access.
  """
  @spec parse(term()) :: [share()]
  def parse(shares) when is_list(shares) do
    for %{"name" => name, "path" => path} = share <- shares,
        is_binary(name) and Regex.match?(~r/\A[A-Za-z0-9_-]{1,36}\z/, name),
        normalized?(path) do
      %{name: name, path: path, read_only: Map.get(share, "read_only", true) != false}
    end
  end

  def parse(_shares), do: []

  @doc """
  Maps a bind source through the shares: `{:ok, guest_path}` or `:deny`.
  `resolve` (default: the host filesystem) follows symbolic links.
  """
  @spec map_source(
          [share()],
          term(),
          (String.t() -> {:ok, String.t()} | {:missing, String.t()} | :error)
        ) ::
          {:ok, String.t()} | :deny
  def map_source(shares, source, resolve \\ &resolve/1)

  def map_source(shares, source, resolve) when is_list(shares) and is_binary(source) do
    with true <- normalized?(source),
         %{} = share <- Enum.find(shares, &inside?(source, &1.path)),
         {:ok, root} <- resolve.(share.path),
         {:ok, real} <- resolve_existing(source, resolve),
         true <- inside?(real, root) do
      # The resolved path: a link inside the share may name its target by
      # its macOS path, which the guest cannot follow.
      {:ok, guest_path(share) <> relative(real, root)}
    else
      _ -> :deny
    end
  end

  def map_source(_shares, _source, _resolve), do: :deny

  @doc """
  The engine instance's disk devices: each share at its guest mount,
  read-only when the share is.
  """
  @spec devices([share()]) :: %{String.t() => %{String.t() => String.t()}}
  def devices(shares) do
    Map.new(shares, fn share ->
      guest = guest_path(share)

      {"macus-share-" <> share.name,
       %{
         "type" => "disk",
         "source" => guest,
         "path" => guest,
         "readonly" => to_string(share.read_only)
       }}
    end)
  end

  @doc "Whether a path is absolute and already normalized."
  @spec normalized?(term()) :: boolean()
  def normalized?(path) when is_binary(path) and byte_size(path) in 1..4_096 do
    String.starts_with?(path, "/") and not String.contains?(path, <<0>>) and
      (path == "/" or not String.ends_with?(path, "/")) and
      not String.contains?(path, "//") and
      Enum.all?(String.split(path, "/", trim: true), &(&1 not in [".", ".."]))
  end

  def normalized?(_path), do: false

  defp inside?(path, root), do: path == root or String.starts_with?(path, trailing(root))

  defp trailing("/"), do: "/"
  defp trailing(root), do: root <> "/"

  defp relative(path, root) when path == root, do: ""
  defp relative(path, "/"), do: path

  defp relative(path, root),
    do: binary_part(path, byte_size(root), byte_size(path) - byte_size(root))

  # The source resolved, or where it would be once created. A dangling
  # link resolves to its target: rebuilding the missing path from its
  # existing ancestor would keep the link's own name and drop where it
  # points.
  defp resolve_existing(path, resolve) do
    case resolve.(path) do
      {:ok, real} -> {:ok, real}
      {:missing, real} -> {:ok, real}
      _ -> :error
    end
  end

  @doc """
  Resolves every symbolic link in an absolute path on the host:
  `{:ok, real}`; `{:missing, real}` when the path does not exist, `real`
  being where it would be, with every link up to the first missing
  component followed; or `:error`. A missing path whose remaining
  components (from a link's target) still hold `.` or `..` is `:error`,
  since where it leads depends on directories that do not exist yet.
  """
  @spec resolve(String.t()) :: {:ok, String.t()} | {:missing, String.t()} | :error
  def resolve(path) do
    path
    |> String.split("/", trim: true)
    |> walk("/", @max_links)
  end

  defp walk([], real, _links), do: {:ok, real}
  defp walk(_parts, _real, links) when links < 0, do: :error
  defp walk(["." | rest], real, links), do: walk(rest, real, links)
  defp walk([".." | rest], real, links), do: walk(rest, Path.dirname(real), links)

  defp walk([part | rest], real, links) do
    next = Path.join(real, part)

    case :file.read_link_info(next) do
      {:ok, info} when elem(info, 2) == :symlink ->
        case :file.read_link_all(next) do
          {:ok, target} ->
            target = IO.chardata_to_string(target)
            base = if String.starts_with?(target, "/"), do: "/", else: real
            walk(String.split(target, "/", trim: true) ++ rest, base, links - 1)

          _ ->
            :error
        end

      {:ok, _info} ->
        walk(rest, next, links)

      {:error, reason} when reason in [:enoent, :enotdir] ->
        if Enum.any?(rest, &(&1 in [".", ".."])),
          do: :error,
          else: {:missing, Path.join([next | rest])}

      _ ->
        :error
    end
  end
end
