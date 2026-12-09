defmodule Macus.Docker.EngineCatalog do
  @moduledoc """
  The Docker engine image this package pins.

  The nested engine (Docker's image store, builds, pulls and pushes) runs in
  an Incus system container created from one prebuilt image, built by
  upmaru/macus-appliance (`docs/engine-image.md` there) and pinned here by
  its Incus fingerprint. The entry is `priv/docker/engine.json`, read when
  this module is compiled, so the release carries it and nothing is read or
  downloaded at runtime to decide which image is trusted.

  There is no fallback. While the entry is absent, malformed or unmeasured,
  `current/0` returns `{:error, {:unavailable, reason}}` and Docker setup
  reports `unavailable`; no other image is substituted.

  An entry is measured when it names an `upmaru/macus-appliance` release
  asset whose tag is the engine ID, and records the asset's SHA-256 (which
  is its Incus fingerprint, the archive being a unified image), its size,
  the Docker version, the exec bridge helper's digest and install path, the
  lock digest, the source commit, the workflow run and the attestation.
  Placeholder digests (one repeated character) are unmeasured.
  """

  @path Path.expand("../../../priv/docker/engine.json", __DIR__)
  @external_resource @path

  @shipped (case File.read(@path) do
              {:ok, bytes} -> {:ok, bytes}
              {:error, :enoent} -> :absent
            end)

  @release "https://github.com/upmaru/macus-appliance"
  @keys ~w(schema_version id architecture incus_fingerprint archive_name archive_url
           archive_bytes debian_suite docker_version helper lock_sha256 build)
  @helper_keys ~w(repository commit sha256 install_path)
  @build_keys ~w(commit workflow_run_url attestation_url)

  @enforce_keys [
    :id,
    :fingerprint,
    :archive_name,
    :archive_url,
    :archive_bytes,
    :docker_version,
    :helper_path,
    :helper_sha256,
    :lock_sha256,
    :build
  ]
  defstruct @enforce_keys ++ [loopback_tcp: false]

  @type t :: %__MODULE__{
          id: String.t(),
          fingerprint: String.t(),
          archive_name: String.t(),
          archive_url: String.t(),
          archive_bytes: pos_integer(),
          docker_version: String.t(),
          helper_path: String.t(),
          helper_sha256: String.t(),
          loopback_tcp: boolean(),
          lock_sha256: String.t(),
          build: %{commit: String.t(), workflow_run_url: String.t(), attestation_url: String.t()}
        }

  @type reason :: :absent | :malformed | :unmeasured
  @type result :: {:ok, t()} | {:error, {:unavailable, reason()}}

  @doc "The engine image this package pins, or why there is none."
  @spec current() :: result()
  def current, do: parse(@shipped)

  @doc """
  Reads one entry: `:absent`, or `{:ok, bytes}` of `priv/docker/engine.json`.
  """
  @spec parse(:absent | {:ok, binary()}) :: result()
  def parse(:absent), do: unavailable(:absent)

  def parse({:ok, bytes}) when is_binary(bytes) do
    with {:ok, entry} <- decode(bytes),
         :ok <- shape(entry) do
      measured(entry)
    else
      {:error, reason} -> unavailable(reason)
    end
  end

  @doc """
  The `source` for `Opsmaru.Containers.Nested.Spec`: the pinned fingerprint
  and nothing that could resolve to another image (no alias, no server).
  """
  @spec spec_source(t()) :: map()
  def spec_source(%__MODULE__{fingerprint: fingerprint}),
    do: %{"type" => "image", "fingerprint" => fingerprint}

  defp unavailable(reason), do: {:error, {:unavailable, reason}}

  defp decode(bytes) do
    case :json.decode(bytes) do
      %{} = entry -> {:ok, entry}
      _ -> {:error, :malformed}
    end
  rescue
    _ -> {:error, :malformed}
  end

  # Structure first: exact keys and types. A wrong shape is malformed; a
  # well-formed entry without real measurements is unmeasured.
  defp shape(entry) do
    with true <- exact?(entry, @keys),
         helper = entry["helper"],
         true <- is_map(helper) and exact?(Map.delete(helper, "loopback_tcp"), @helper_keys),
         true <- is_boolean(Map.get(helper, "loopback_tcp", false)),
         true <- exact?(entry["build"], @build_keys),
         1 <- entry["schema_version"],
         true <- is_integer(entry["archive_bytes"]),
         true <-
           Enum.all?(@keys -- ~w(schema_version archive_bytes helper build), &string?(entry[&1])),
         true <- Enum.all?(Map.take(helper, @helper_keys) |> Map.values(), &string?/1),
         true <- Enum.all?(Map.values(entry["build"]), &string?/1) do
      :ok
    else
      _ -> {:error, :malformed}
    end
  end

  defp measured(entry) do
    %{"id" => id, "helper" => helper, "build" => build} = entry
    archive = "#{id}.incus.tar.xz"

    checks = [
      Regex.match?(~r/\Adocker-engine-\d+\.\d+\.\d+-[1-9]\d*\z/, id),
      id == "docker-engine-#{entry["docker_version"]}-" <> serial(id),
      entry["architecture"] == "aarch64",
      entry["debian_suite"] == "trixie",
      entry["archive_name"] == archive,
      entry["archive_url"] == "#{@release}/releases/download/#{id}/#{archive}",
      entry["archive_bytes"] > 0 and entry["archive_bytes"] < 2 * 1024 ** 3,
      digest?(entry["incus_fingerprint"], 64),
      digest?(entry["lock_sha256"], 64),
      digest?(helper["sha256"], 64),
      helper["repository"] == "upmaru/opsmaru-containers",
      digest?(helper["commit"], 40),
      String.starts_with?(helper["install_path"], "/usr/local/") and
        Path.expand(helper["install_path"]) == helper["install_path"],
      digest?(build["commit"], 40),
      Regex.match?(
        ~r/\A#{Regex.escape(@release)}\/actions\/runs\/\d+\z/,
        build["workflow_run_url"]
      ),
      Regex.match?(~r/\A#{Regex.escape(@release)}\/attestations\/\d+\z/, build["attestation_url"])
    ]

    if Enum.all?(checks) do
      {:ok,
       %__MODULE__{
         id: id,
         fingerprint: entry["incus_fingerprint"],
         archive_name: archive,
         archive_url: entry["archive_url"],
         archive_bytes: entry["archive_bytes"],
         docker_version: entry["docker_version"],
         helper_path: helper["install_path"],
         helper_sha256: helper["sha256"],
         loopback_tcp: Map.get(helper, "loopback_tcp", false),
         lock_sha256: entry["lock_sha256"],
         build: %{
           commit: build["commit"],
           workflow_run_url: build["workflow_run_url"],
           attestation_url: build["attestation_url"]
         }
       }}
    else
      unavailable(:unmeasured)
    end
  end

  defp serial(id), do: id |> String.split("-") |> List.last()

  defp exact?(%{} = map, keys), do: Enum.sort(Map.keys(map)) == Enum.sort(keys)
  defp exact?(_, _), do: false

  defp string?(value), do: is_binary(value) and value != ""

  # Lowercase hex of the given length that is not one repeated character.
  defp digest?(value, length) do
    is_binary(value) and byte_size(value) == length and
      Regex.match?(~r/\A[0-9a-f]+\z/, value) and
      value |> String.graphemes() |> Enum.uniq() |> length() > 1
  end
end
