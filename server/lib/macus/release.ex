defmodule Macus.Release do
  @moduledoc """
  Release build steps.

  `write_manifest/1` runs after `:assemble`. It first verifies the assembled
  release (`verify/2`) and then writes `macus-build.json`
  (`Macus.Build.manifest/1`, mode 0444) at the release root, beside `bin/`,
  `lib/`, `releases/` and the bundled `erts-*`. `macus start` reads it before
  it starts this release and refuses a release whose revision or version
  differs from the Swift executable's, or whose recorded `opsmaru_incus` is
  not the one under `lib/`.

  The release must be complete and self-contained for macOS ARM64, or
  nothing is recorded and the build fails:

    * the build runs on `aarch64-apple-darwin`, and exactly one bundled
      `erts-*` holds an ARM64 `bin/beam.smp`, so no host Erlang is used;
    * the bundled `:crypto` is the one this build runs with, which has the
      algorithms of `Macus.PostQuantum`. Its OpenSSL is linked into its NIF
      and its version is recorded;
    * a valid source revision (`MACUS_SOURCE_REVISION`) was recorded;
    * `lib/` holds exactly the locked `opsmaru_incus` and `tama_dex`;
    * the opsmaru_incus cassette for the locked version is the only file in
      `macus`'s `priv/cassettes/`, and its SHA-256 equals the pin recorded
      at build time (`MACUS_CASSETTE_SHA256`);
    * the locked `exqlite`'s `priv/sqlite3_nif.so`, the NIF `tama_dex`
      loads, is an ARM64 Mach-O. Its precompiled build is verified by
      exqlite's own checksums, which the locked package checksum covers;
    * `lib/` holds the locked `teals`, and its `priv/native/` holds exactly
      one file, the gateway's TLS NIF for this target
      (`libteals_nif-v<version>-nif-<nif version>-aarch64-apple-darwin.so`),
      an ARM64 Mach-O. `rustler_precompiled` fetched it at compile time
      from the teals GitHub release and checked it against the checksums
      in the Hex package, which the locked package checksum covers;
    * the Linux ARM64 native init shim is built from the locked
      `opsmaru_containers` sources and matches the library's SHA-256;
    * `releases/<vsn>/env.sh` turns Erlang distribution off
      (`rel/env.sh.eex`).
  """

  alias Macus.NativeInit

  @go_version "go1.25.14"
  @go_env [
    {"CGO_ENABLED", "0"},
    {"GOOS", "linux"},
    {"GOARCH", "arm64"},
    {"GOARM64", "v8.0"},
    {"GO111MODULE", "on"},
    {"GOEXPERIMENT", ""},
    {"GOTOOLCHAIN", "local"},
    {"GOROOT", nil},
    {"GOENV", "off"},
    {"GOWORK", "off"},
    {"GOFLAGS", ""},
    {"GOPROXY", "off"}
  ]
  @manifest "macus-build.json"
  @distribution "export RELEASE_DISTRIBUTION=none"
  @target "aarch64-apple-darwin"

  @doc "The manifest's file name at the release root."
  def manifest_name, do: @manifest

  @doc "The line `env.sh` must carry to keep distribution off."
  def distribution_line, do: @distribution

  @doc """
  Release step, after `:assemble` and before `write_manifest/1`: bundles
  the cassette at `MACUS_CASSETTE_PATH`, when that is set, as the only file
  in `macus`'s `priv/cassettes/`, replacing whatever the assembly copied
  from `server/priv/cassettes`. The file must be a regular file named for
  the locked version (`Macus.Build.cassette_file/0`), so a cassette for
  another `opsmaru_incus` version fails the build. Unset, the assembled
  cassette stays and `write_manifest/1` checks it. `:source` overrides the
  environment (for tests).
  """
  @spec bundle_cassette(Mix.Release.t() | map(), keyword()) :: Mix.Release.t() | map()
  def bundle_cassette(%{path: path} = release, opts \\ []) do
    case Keyword.get_lazy(opts, :source, fn -> System.get_env("MACUS_CASSETTE_PATH") end) do
      source when source in [nil, ""] ->
        release

      source ->
        file = Macus.Build.cassette_file()

        unless Path.basename(source) == file and
                 match?({:ok, %File.Stat{type: :regular}}, File.lstat(source)),
               do:
                 Mix.raise("MACUS_CASSETTE_PATH must name a regular file #{file}, not #{source}")

        {:ok, [app]} = matching(Path.join(path, "lib"), "macus-")
        dir = Path.join([path, "lib", app, "priv", "cassettes"])
        File.rm_rf!(dir)
        File.mkdir_p!(dir)
        File.cp!(source, Path.join(dir, file))
        release
    end
  end

  @doc "Builds the native guest shim from the locked Hex package in the assembled release."
  @spec bundle_native_init(Mix.Release.t()) :: Mix.Release.t()
  def bundle_native_init(%{path: path} = release) do
    %{version: version} = Macus.Build.locked(:opsmaru_containers)
    source = Path.join([path, "lib", "opsmaru_containers-#{version}", "priv", "native_init"])

    with :ok <- library(path, :opsmaru_containers),
         {:ok, file} <- native_init_path(path),
         :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- build_native_init(source, file),
         {:ok, _record} <- native_init(path, NativeInit.sha256()) do
      release
    else
      {:error, reason} -> Mix.raise("Could not bundle the native init shim: #{reason}")
    end
  end

  defp build_native_init(source, file) do
    args = ["build", "-trimpath", "-buildvcs=false", "-ldflags=-s -w -buildid=", "-o", file, "."]

    with {:ok, go} <- pinned_go(),
         :ok <- go_version(go) do
      case System.cmd(go, args, cd: source, env: @go_env, stderr_to_stdout: true) do
        {_, 0} -> :ok
        {output, status} -> {:error, "Go exited #{status}: #{String.trim(output)}"}
      end
    end
  end

  defp pinned_go do
    executable =
      if mise = System.find_executable("mise") do
        case System.cmd(mise, ["where", "go"], stderr_to_stdout: true) do
          {directory, 0} -> Path.join([String.trim(directory), "bin", "go"])
          _ -> nil
        end
      else
        System.find_executable("go")
      end

    if executable && File.regular?(executable),
      do: {:ok, executable},
      else: {:error, "Go #{@go_version} is required. Run 'mise install go'."}
  end

  defp go_version(go) do
    case System.cmd(go, ["version"], env: @go_env, stderr_to_stdout: true) do
      {"go version #{@go_version} " <> _, 0} -> :ok
      _ -> {:error, "Go must be version #{@go_version}"}
    end
  end

  @doc "Release step: verifies the release, then writes the build manifest (0444)."
  @spec write_manifest(Mix.Release.t() | map(), keyword()) :: Mix.Release.t() | map()
  def write_manifest(%{path: path} = release, opts \\ []) do
    case verify(path, opts) do
      {:ok, bundle} ->
        file = Path.join(path, @manifest)
        File.rm(file)
        document = Jason.encode_to_iodata!(Macus.Build.manifest(bundle), pretty: true)
        File.write!(file, [document, ?\n])
        File.chmod!(file, 0o444)
        release

      {:error, message} ->
        Mix.raise("The Macus release is incomplete: " <> message)
    end
  end

  @doc """
  Verifies the assembled release at `path`. Returns what the manifest
  records, or `{:error, message}`. `:architecture` overrides the build
  host's `system_architecture`, `:native_init_sha256` the listed digest and
  `:supports` this build's `:crypto.supports/1`, for synthetic test fixtures.
  """
  @spec verify(String.t(), keyword()) ::
          {:ok,
           %{
             cassette_sha256: String.t(),
             nif_sha256: String.t(),
             teals_nif: %{file: String.t(), sha256: String.t()},
             native_init: %{file: String.t(), sha256: String.t(), target: String.t()},
             erts: String.t(),
             openssl: String.t(),
             target: String.t()
           }}
          | {:error, String.t()}
  def verify(path, opts \\ []) do
    architecture =
      Keyword.get_lazy(opts, :architecture, fn ->
        to_string(:erlang.system_info(:system_architecture))
      end)

    native_init_sha256 = Keyword.get_lazy(opts, :native_init_sha256, &NativeInit.sha256/0)

    with :ok <- target(architecture),
         :ok <- revision(),
         {:ok, erts} <- erts(path),
         {:ok, openssl} <- openssl(path, Keyword.get(opts, :supports, &:crypto.supports/1)),
         :ok <- library(path, :opsmaru_incus),
         :ok <- library(path, :tama_dex),
         {:ok, cassette} <- cassette(path),
         {:ok, nif} <- nif(path),
         :ok <- library(path, :teals),
         {:ok, teals_nif} <- teals_nif(path),
         :ok <- library(path, :opsmaru_containers),
         {:ok, native_init} <- native_init(path, native_init_sha256),
         :ok <- distribution(path) do
      {:ok,
       %{
         cassette_sha256: cassette,
         nif_sha256: nif,
         teals_nif: teals_nif,
         native_init: native_init,
         erts: erts,
         openssl: openssl,
         target: @target
       }}
    end
  end

  defp target(architecture) do
    if String.starts_with?(architecture, @target),
      do: :ok,
      else: {:error, "it must be built on #{@target}, not #{architecture}"}
  end

  defp revision do
    if Macus.Build.revision?(Macus.Build.identity().revision),
      do: :ok,
      else: {:error, "it needs MACUS_SOURCE_REVISION (40 or 64 lowercase hex) at build time"}
  end

  defp erts(path) do
    with {:ok, [dir]} <- matching(path, "erts-"),
         :ok <- arm64(Path.join([path, dir, "bin", "beam.smp"]), "the bundled ERTS") do
      {:ok, String.replace_prefix(dir, "erts-", "")}
    else
      {:ok, _} -> {:error, "it must bundle exactly one ERTS"}
      error -> error
    end
  end

  # This build's `:crypto` answers for the bundled one when both load the
  # same NIF, with OpenSSL linked into it.
  defp openssl(path, supports) do
    nif = Path.join(["priv", "lib", "crypto.so"])

    with {:ok, [app]} <- matching(Path.join(path, "lib"), "crypto-"),
         file = Path.join([path, "lib", app, nif]),
         {:ok, %File.Stat{type: :regular}} <- File.lstat(file),
         :ok <- arm64(file, "the crypto NIF"),
         true <- sha256(file) == sha256(Application.app_dir(:crypto, nif)),
         :ok <- Macus.PostQuantum.check(supports) do
      {:ok, Macus.PostQuantum.openssl()}
    else
      {:error, {:crypto_not_post_quantum, _} = reason} ->
        {:error, Macus.PostQuantum.describe(reason)}

      {:error, message} when is_binary(message) ->
        {:error, message}

      _ ->
        {:error,
         "it must bundle exactly one crypto library, the one of the Erlang that builds it"}
    end
  end

  defp library(path, name) do
    %{version: version} = Macus.Build.locked(name)
    expected = "#{name}-#{version}"

    case matching(Path.join(path, "lib"), "#{name}-") do
      {:ok, [^expected]} -> :ok
      _ -> {:error, "lib/ must hold exactly #{name} #{version}, the locked version"}
    end
  end

  defp cassette(path) do
    file = Macus.Build.cassette_file()

    with {:ok, pin} <- pin(),
         {:ok, [app]} <- matching(Path.join(path, "lib"), "macus-"),
         dir = Path.join([path, "lib", app, "priv", "cassettes"]),
         {:ok, [^file]} <- File.ls(dir),
         {:ok, %File.Stat{type: :regular}} <- File.lstat(Path.join(dir, file)),
         ^pin <- sha256(Path.join(dir, file)) do
      {:ok, pin}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      _ -> {:error, "priv/cassettes must hold only #{file}, matching MACUS_CASSETTE_SHA256"}
    end
  end

  defp pin do
    case Macus.Build.cassette_pin() do
      nil -> {:error, "it needs MACUS_CASSETTE_SHA256 (64 lowercase hex) at build time"}
      pin -> {:ok, pin}
    end
  end

  defp nif(path) do
    %{version: version} = Macus.Build.locked(:exqlite)
    file = Path.join([path, "lib", "exqlite-#{version}", "priv", "sqlite3_nif.so"])

    with {:ok, %File.Stat{type: :regular}} <- File.lstat(file),
         :ok <- arm64(file, "exqlite's NIF") do
      {:ok, sha256(file)}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      _ -> {:error, "it must bundle exqlite #{version}'s priv/sqlite3_nif.so"}
    end
  end

  # The gateway's TLS NIF: the only file in teals' priv/native, named for
  # the locked version and this target.
  defp teals_nif(path) do
    %{version: version} = Macus.Build.locked(:teals)
    dir = Path.join([path, "lib", "teals-#{version}", "priv", "native"])
    pattern = ~r/\Alibteals_nif-v#{Regex.escape(version)}-nif-\d+\.\d+-#{@target}\.so\z/

    with {:ok, [name]} <- File.ls(dir),
         true <- Regex.match?(pattern, name),
         file = Path.join(dir, name),
         {:ok, %File.Stat{type: :regular}} <- File.lstat(file),
         :ok <- arm64(file, "teals' NIF") do
      {:ok, %{file: name, sha256: sha256(file)}}
    else
      {:error, message} when is_binary(message) ->
        {:error, message}

      _ ->
        {:error,
         "teals #{version}'s priv/native must hold only its #{@target} NIF (libteals_nif-v#{version}-nif-*-#{@target}.so)"}
    end
  end

  defp native_init_path(path) do
    case matching(Path.join(path, "lib"), "macus-") do
      {:ok, [app]} -> {:ok, Path.join([path, "lib", app, "priv", NativeInit.relative_path()])}
      _ -> {:error, "lib/ must hold exactly one Macus server application"}
    end
  end

  defp native_init(path, expected) do
    with {:ok, file} <- native_init_path(path),
         name = Path.basename(file),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(Path.dirname(file)),
         {:ok, [^name]} <- File.ls(Path.dirname(file)),
         {:ok, %File.Stat{type: :regular, mode: mode}} <- File.lstat(file),
         true <- Bitwise.band(mode, 0o111) != 0 do
      verify_init_file(file, expected)
    else
      _ ->
        {:error,
         "it must bundle only the executable native init shim #{NativeInit.relative_path()}"}
    end
  end

  defp verify_init_file(file, expected) do
    case File.open(file, [:read, :binary], &IO.binread(&1, 20)) do
      {:ok, <<0x7F, "ELF", 2, 1, 1, _::binary-9, 2::little-16, 183::little-16>>} ->
        if sha256(file) == expected do
          {:ok,
           %{file: NativeInit.relative_path(), sha256: expected, target: NativeInit.target()}}
        else
          {:error, "the native init shim SHA-256 is not listed by the locked opsmaru_containers"}
        end

      _ ->
        {:error, "the native init shim must be a Linux ARM64 ELF executable"}
    end
  end

  defp distribution(path) do
    with {:ok, [version]} <- File.ls(Path.join(path, "releases")) |> only_dirs(path),
         {:ok, text} <- File.read(Path.join([path, "releases", version, "env.sh"])),
         true <- text |> String.split("\n") |> Enum.any?(&(String.trim(&1) == @distribution)) do
      :ok
    else
      _ -> {:error, "releases/<vsn>/env.sh must turn distribution off (#{@distribution})"}
    end
  end

  # The names in `dir` starting with `prefix`.
  defp matching(dir, prefix) do
    case File.ls(dir) do
      {:ok, names} -> {:ok, names |> Enum.filter(&String.starts_with?(&1, prefix)) |> Enum.sort()}
      _ -> {:ok, []}
    end
  end

  defp only_dirs({:ok, names}, path),
    do: {:ok, Enum.filter(names, &File.dir?(Path.join([path, "releases", &1])))}

  defp only_dirs(error, _path), do: error

  # A thin ARM64 Mach-O, or a universal binary with an ARM64 slice.
  defp arm64(file, label) do
    case File.open(file, [:read, :binary], &IO.binread(&1, 4096)) do
      {:ok, <<0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x01, _::binary>>} ->
        :ok

      {:ok, <<0xCA, 0xFE, 0xBA, 0xBE, count::32-big, rest::binary>>} when count in 1..16 ->
        if fat_arm64?(rest, count), do: :ok, else: {:error, "#{label} has no ARM64 slice"}

      {:ok, _} ->
        {:error, "#{label} is not an ARM64 Mach-O"}

      _ ->
        {:error, "it must bundle #{label}"}
    end
  end

  defp fat_arm64?(_rest, 0), do: false
  defp fat_arm64?(<<0x0100000C::32-big, _::binary-16, _rest::binary>>, _count), do: true
  defp fat_arm64?(<<_::binary-20, rest::binary>>, count), do: fat_arm64?(rest, count - 1)
  defp fat_arm64?(_rest, _count), do: false

  defp sha256(file) do
    file
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end
end
