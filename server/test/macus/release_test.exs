defmodule Macus.ReleaseTest do
  # Tasks 8.3 and 9.1: the release records the identity `macus start` pairs
  # with, and only a complete, self-contained macOS ARM64 release is recorded.
  use ExUnit.Case, async: false

  @revision String.duplicate("ab", 20)
  @arch "aarch64-apple-darwin24.6.0"
  # A thin ARM64 Mach-O header (MH_MAGIC_64, CPU_TYPE_ARM64).
  @arm64 <<0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x01>> <> :binary.copy(<<0>>, 24)
  @x86_64 <<0xCF, 0xFA, 0xED, 0xFE, 0x07, 0x00, 0x00, 0x01>> <> :binary.copy(<<0>>, 24)
  @cassette "fixture cassette bytes"
  @native_init <<0x7F, "ELF", 2, 1, 1, 0::72, 2::little-16, 183::little-16, "fixture shim">>

  setup do
    previous = Application.get_env(:macus, Macus.Build)
    dir = Path.join(System.tmp_dir!(), "mc-rel-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:macus, Macus.Build, previous),
        else: Application.delete_env(:macus, Macus.Build)

      File.rm_rf!(dir)
    end)

    pin = sha256(@cassette)
    Application.put_env(:macus, Macus.Build, revision: @revision, cassette_sha256: pin)
    release(dir)
    %{dir: dir, pin: pin}
  end

  # A release tree with what Macus.Release checks.
  defp release(dir) do
    lib = Path.join(dir, "lib")
    write(Path.join([dir, "erts-16.4.0.9", "bin", "beam.smp"]), @arm64)

    for name <- [:opsmaru_incus, :opsmaru_containers, :tama_dex, :teals] do
      write(Path.join([lib, "#{name}-#{Macus.Build.locked(name).version}", "ebin", "x"]), "")
    end

    write(teals_nif_path(dir), @arm64)
    write(crypto_nif_path(dir), File.read!(Application.app_dir(:crypto, "priv/lib/crypto.so")))
    write(native_init_path(dir), @native_init)
    File.chmod!(native_init_path(dir), 0o755)

    write(
      Path.join([lib, "macus-0.1.0", "priv", "cassettes", Macus.Build.cassette_file()]),
      @cassette
    )

    write(nif_path(dir), @arm64)

    write(
      Path.join([dir, "releases", "0.1.0", "env.sh"]),
      "#!/bin/sh\n" <> Macus.Release.distribution_line() <> "\n"
    )

    write(Path.join([dir, "releases", "start_erl.data"]), "16.4.0.9 0.1.0\n")
  end

  defp nif_path(dir),
    do:
      Path.join([
        dir,
        "lib",
        "exqlite-#{Macus.Build.locked(:exqlite).version}",
        "priv",
        "sqlite3_nif.so"
      ])

  defp teals_nif_name do
    version = Macus.Build.locked(:teals).version
    "libteals_nif-v#{version}-nif-2.17-aarch64-apple-darwin.so"
  end

  defp teals_native(dir),
    do: Path.join([dir, "lib", "teals-#{Macus.Build.locked(:teals).version}", "priv", "native"])

  defp teals_nif_path(dir), do: Path.join(teals_native(dir), teals_nif_name())

  defp crypto_nif_path(dir) do
    version = to_string(Application.spec(:crypto, :vsn))
    Path.join([dir, "lib", "crypto-#{version}", "priv", "lib", "crypto.so"])
  end

  defp native_init_path(dir),
    do: Path.join([dir, "lib", "macus-0.1.0", "priv", Macus.NativeInit.relative_path()])

  defp cassette_path(dir),
    do: Path.join([dir, "lib", "macus-0.1.0", "priv", "cassettes", Macus.Build.cassette_file()])

  defp write(path, data) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, data)
  end

  defp sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  defp verify_opts, do: [architecture: @arch, native_init_sha256: sha256(@native_init)]
  defp verify(dir), do: Macus.Release.verify(dir, verify_opts())

  test "a complete release is verified and the manifest records it", ctx do
    assert {:ok, bundle} = verify(ctx.dir)

    assert bundle == %{
             cassette_sha256: ctx.pin,
             nif_sha256: sha256(@arm64),
             teals_nif: %{file: teals_nif_name(), sha256: sha256(@arm64)},
             native_init: %{
               file: "native_init/init-linux-arm64",
               target: "linux/arm64",
               sha256: sha256(@native_init)
             },
             erts: "16.4.0.9",
             openssl: Macus.PostQuantum.openssl(),
             target: "aarch64-apple-darwin"
           }

    assert bundle.openssl =~ ~r/\AOpenSSL 3\.\d+\.\d+/

    identity = Macus.Build.identity()
    tama_dex = Macus.Build.locked(:tama_dex)
    exqlite = Macus.Build.locked(:exqlite)
    teals = Macus.Build.locked(:teals)
    containers = Macus.Build.locked(:opsmaru_containers)

    assert Macus.Build.manifest(bundle) == %{
             "schema_version" => 1,
             "version" => identity.version,
             "revision" => @revision,
             "opsmaru_incus" => %{
               "version" => identity.opsmaru_incus.version,
               "checksum" => identity.opsmaru_incus.checksum,
               "cassette" => %{"file" => Macus.Build.cassette_file(), "sha256" => ctx.pin}
             },
             "opsmaru_containers" => %{
               "version" => containers.version,
               "checksum" => containers.checksum,
               "init_shim" => %{
                 "file" => "native_init/init-linux-arm64",
                 "target" => "linux/arm64",
                 "sha256" => sha256(@native_init)
               }
             },
             "tama_dex" => %{"version" => tama_dex.version, "checksum" => tama_dex.checksum},
             "exqlite" => %{
               "version" => exqlite.version,
               "checksum" => exqlite.checksum,
               "nif_sha256" => sha256(@arm64)
             },
             "teals" => %{
               "version" => teals.version,
               "checksum" => teals.checksum,
               "nif" => %{"file" => teals_nif_name(), "sha256" => sha256(@arm64)}
             },
             "erts" => %{"version" => "16.4.0.9", "target" => "aarch64-apple-darwin"},
             "openssl" => bundle.openssl,
             "distribution" => "none"
           }

    # Recorded versions are the loaded, locked dependencies.
    for name <- [:opsmaru_incus, :opsmaru_containers, :tama_dex, :exqlite, :teals] do
      assert Macus.Build.locked(name).version == to_string(Application.spec(name, :vsn))
    end
  end

  test "the step writes the manifest read-only at the release root, replacing an earlier one",
       ctx do
    File.write!(Path.join(ctx.dir, "macus-build.json"), "stale")
    File.chmod!(Path.join(ctx.dir, "macus-build.json"), 0o444)

    release = %{path: ctx.dir}

    assert Macus.Release.write_manifest(release, verify_opts()) == release

    file = Path.join(ctx.dir, "macus-build.json")
    {:ok, bundle} = verify(ctx.dir)
    assert Jason.decode!(File.read!(file)) == Macus.Build.manifest(bundle)
    assert File.stat!(file).mode |> Bitwise.band(0o777) == 0o444
  end

  test "the release refuses a missing, extra, linked or non-executable init shim", ctx do
    path = native_init_path(ctx.dir)
    File.chmod!(path, 0o644)
    assert {:error, message} = verify(ctx.dir)
    assert message =~ "executable native init shim"

    File.rm!(path)
    assert {:error, message} = verify(ctx.dir)
    assert message =~ "executable native init shim"

    elsewhere = Path.join(ctx.dir, "shim")
    write(elsewhere, @native_init)
    File.chmod!(elsewhere, 0o755)
    File.ln_s!(elsewhere, path)
    assert {:error, message} = verify(ctx.dir)
    assert message =~ "executable native init shim"

    File.rm!(path)
    File.cp!(elsewhere, path)
    File.chmod!(path, 0o755)
    write(Path.join(Path.dirname(path), "extra"), "")
    assert {:error, message} = verify(ctx.dir)
    assert message =~ "executable native init shim"
  end

  test "the init shim requires Linux ARM64 and the digest listed by the library", ctx do
    path = native_init_path(ctx.dir)
    File.write!(path, @arm64)
    assert {:error, message} = verify(ctx.dir)
    assert message =~ "Linux ARM64 ELF executable"

    File.write!(path, @native_init <> "changed")
    assert {:error, message} = verify(ctx.dir)
    assert message =~ "SHA-256 is not listed"

    File.write!(path, @native_init)
    assert {:error, message} = Macus.Release.verify(ctx.dir, architecture: @arch)
    assert message =~ "SHA-256 is not listed"
  end

  test "a build without a valid source revision assembles no manifest", ctx do
    for revision <- [nil, "HEAD", String.upcase(@revision)] do
      Application.put_env(:macus, Macus.Build, revision: revision, cassette_sha256: ctx.pin)
      assert {:error, message} = verify(ctx.dir)
      assert message =~ "MACUS_SOURCE_REVISION"

      assert_raise Mix.Error, ~r/MACUS_SOURCE_REVISION/, fn ->
        Macus.Release.write_manifest(%{path: ctx.dir}, verify_opts())
      end

      refute File.exists?(Path.join(ctx.dir, "macus-build.json"))
    end
  end

  test "only a macOS ARM64 build host and ERTS are accepted", ctx do
    assert {:error, message} = Macus.Release.verify(ctx.dir, architecture: "x86_64-apple-darwin")
    assert message =~ "aarch64-apple-darwin"

    assert {:error, _} = Macus.Release.verify(ctx.dir, architecture: "aarch64-unknown-linux-gnu")

    beam = Path.join([ctx.dir, "erts-16.4.0.9", "bin", "beam.smp"])
    File.write!(beam, @x86_64)
    assert {:error, message} = verify(ctx.dir)
    assert message =~ "ERTS is not an ARM64"

    # A universal binary with an ARM64 slice is accepted.
    File.write!(
      beam,
      <<0xCA, 0xFE, 0xBA, 0xBE, 2::32-big, 0x01000007::32-big, 0::128, 0x0100000C::32-big,
        0::128>>
    )

    assert {:ok, _} = verify(ctx.dir)

    write(Path.join([ctx.dir, "erts-16.4.0.8", "bin", "beam.smp"]), @arm64)
    assert {:error, "it must bundle exactly one ERTS"} = verify(ctx.dir)
    File.rm_rf!(Path.join(ctx.dir, "erts-16.4.0.8"))
    File.rm_rf!(Path.join(ctx.dir, "erts-16.4.0.9"))
    assert {:error, "it must bundle exactly one ERTS"} = verify(ctx.dir)
  end

  test "the bundled crypto must be this build's, with both algorithms", ctx do
    for {kind, name} <- [kems: :mlkem768, public_keys: :mldsa65] do
      supports = fn asked ->
        if asked == kind, do: :crypto.supports(kind) -- [name], else: :crypto.supports(asked)
      end

      assert {:error, message} =
               Macus.Release.verify(ctx.dir, [supports: supports] ++ verify_opts())

      assert message =~ "crypto_not_post_quantum"
      assert message =~ "lacks #{name}."
    end

    nif = crypto_nif_path(ctx.dir)
    bytes = File.read!(nif)
    File.write!(nif, bytes <> "changed")
    assert {:error, message} = verify(ctx.dir)
    assert message =~ "exactly one crypto library"

    File.rm!(nif)
    assert {:error, _} = verify(ctx.dir)
    write(nif, bytes)
    assert {:ok, _} = verify(ctx.dir)

    write(Path.join([ctx.dir, "lib", "crypto-0.0.1", "ebin", "x"]), "")
    assert {:error, _} = verify(ctx.dir)
  end

  test "the locked libraries must be bundled, alone", ctx do
    for name <- [:opsmaru_incus, :tama_dex] do
      locked = Path.join([ctx.dir, "lib", "#{name}-#{Macus.Build.locked(name).version}"])
      other = Path.join([ctx.dir, "lib", "#{name}-0.0.1"])

      File.rename!(locked, other)
      assert {:error, message} = verify(ctx.dir)
      assert message =~ "#{name} #{Macus.Build.locked(name).version}"

      File.mkdir_p!(locked)
      assert {:error, _} = verify(ctx.dir)
      File.rm_rf!(other)
      assert {:ok, _} = verify(ctx.dir)
    end
  end

  test "the cassette must be bundled alone and match the recorded pin", ctx do
    Application.put_env(:macus, Macus.Build, revision: @revision)
    assert {:error, message} = verify(ctx.dir)
    assert message =~ "MACUS_CASSETTE_SHA256"

    Application.put_env(:macus, Macus.Build, revision: @revision, cassette_sha256: "ABC")
    assert {:error, _} = verify(ctx.dir)

    Application.put_env(:macus, Macus.Build,
      revision: @revision,
      cassette_sha256: String.duplicate("0", 64)
    )

    assert {:error, message} = verify(ctx.dir)
    assert message =~ "matching MACUS_CASSETTE_SHA256"

    Application.put_env(:macus, Macus.Build, revision: @revision, cassette_sha256: ctx.pin)
    extra = Path.join(Path.dirname(cassette_path(ctx.dir)), "opsmaru_incus-0.0.1.tama-cassette")
    File.write!(extra, @cassette)
    assert {:error, _} = verify(ctx.dir)
    File.rm!(extra)

    File.rm!(cassette_path(ctx.dir))
    File.ln_s!(extra, cassette_path(ctx.dir))
    File.write!(extra, @cassette)
    assert {:error, _} = verify(ctx.dir)
  end

  test "exqlite's NIF must be bundled for ARM64", ctx do
    File.write!(nif_path(ctx.dir), @x86_64)
    assert {:error, message} = verify(ctx.dir)
    assert message =~ "NIF is not an ARM64"

    File.rm!(nif_path(ctx.dir))
    assert {:error, message} = verify(ctx.dir)
    assert message =~ "sqlite3_nif.so"
  end

  test "teals' NIF must be the only ARM64 NIF for the locked version", ctx do
    File.write!(teals_nif_path(ctx.dir), @x86_64)
    assert {:error, message} = verify(ctx.dir)
    assert message =~ "teals' NIF is not an ARM64"

    File.rm!(teals_nif_path(ctx.dir))
    assert {:error, message} = verify(ctx.dir)
    assert message =~ "libteals_nif"

    # Another target's or another version's build, or an extra file.
    for name <- [
          "libteals_nif-v#{Macus.Build.locked(:teals).version}-nif-2.17-x86_64-unknown-linux-gnu.so",
          "libteals_nif-v0.0.1-nif-2.17-aarch64-apple-darwin.so"
        ] do
      write(Path.join(teals_native(ctx.dir), name), @arm64)
      assert {:error, message} = verify(ctx.dir)
      assert message =~ "libteals_nif"
      File.rm!(Path.join(teals_native(ctx.dir), name))
    end

    write(teals_nif_path(ctx.dir), @arm64)
    write(Path.join(teals_native(ctx.dir), "extra.so"), @arm64)
    assert {:error, _} = verify(ctx.dir)
    File.rm!(Path.join(teals_native(ctx.dir), "extra.so"))

    # A link to a NIF elsewhere is not the bundled NIF.
    elsewhere = Path.join(ctx.dir, "elsewhere.so")
    File.write!(elsewhere, @arm64)
    File.rm!(teals_nif_path(ctx.dir))
    File.ln_s!(elsewhere, teals_nif_path(ctx.dir))
    assert {:error, _} = verify(ctx.dir)

    File.rm!(teals_nif_path(ctx.dir))
    write(teals_nif_path(ctx.dir), @arm64)

    File.rm_rf!(
      Path.join([ctx.dir, "lib", "teals-#{Macus.Build.locked(:teals).version}", "ebin"])
    )

    assert {:ok, _} = verify(ctx.dir)

    File.rename!(
      Path.join(ctx.dir, "lib/teals-#{Macus.Build.locked(:teals).version}"),
      Path.join(ctx.dir, "lib/teals-0.0.1")
    )

    assert {:error, message} = verify(ctx.dir)
    assert message =~ "teals"
  end

  test "env.sh must turn distribution off", ctx do
    env = Path.join([ctx.dir, "releases", "0.1.0", "env.sh"])

    for text <- [
          "#!/bin/sh\n",
          "# #{Macus.Release.distribution_line()}\n",
          "export RELEASE_DISTRIBUTION=sname\n"
        ] do
      File.write!(env, text)
      assert {:error, message} = verify(ctx.dir)
      assert message =~ "distribution off"
    end
  end

  test "the release template keeps distribution off" do
    template = File.read!(Path.expand("../../rel/env.sh.eex", __DIR__))
    assert template |> String.split("\n") |> Enum.member?(Macus.Release.distribution_line())
  end

  test "the selected cassette replaces the assembled one", ctx do
    dir = Path.dirname(cassette_path(ctx.dir))
    File.write!(Path.join(dir, "opsmaru_incus-0.0.1.tama-cassette"), "stale")
    source = Path.join([ctx.dir, "input", Macus.Build.cassette_file()])
    write(source, "selected cassette")
    release = %{path: ctx.dir}

    assert Macus.Release.bundle_cassette(release, source: source) == release
    assert File.ls!(dir) == [Macus.Build.cassette_file()]
    assert File.read!(cassette_path(ctx.dir)) == "selected cassette"
    # The pin still decides: this cassette is not the pinned one.
    assert {:error, message} = verify(ctx.dir)
    assert message =~ "matching MACUS_CASSETTE_SHA256"

    # Unset, the assembled cassette stays.
    for unset <- [nil, ""] do
      assert Macus.Release.bundle_cassette(release, source: unset) == release
      assert File.read!(cassette_path(ctx.dir)) == "selected cassette"
    end
  end

  test "a cassette for another version or a non-file is refused before bundling", ctx do
    other = Path.join([ctx.dir, "input", "opsmaru_incus-0.0.1.tama-cassette"])
    write(other, @cassette)
    link = Path.join([ctx.dir, "link", Macus.Build.cassette_file()])
    File.mkdir_p!(Path.dirname(link))
    File.ln_s!(other, link)
    directory = Path.join([ctx.dir, "directory", Macus.Build.cassette_file()])
    File.mkdir_p!(directory)

    for source <- [other, link, directory, Path.join(ctx.dir, Macus.Build.cassette_file())] do
      assert_raise Mix.Error, ~r/MACUS_CASSETTE_PATH must name a regular file/, fn ->
        Macus.Release.bundle_cassette(%{path: ctx.dir}, source: source)
      end

      assert File.read!(cassette_path(ctx.dir)) == @cassette
    end
  end

  test "mix.exs bundles ERTS and runs the steps after assembly" do
    config = Mix.Project.config()[:releases][:macus]
    assert config[:include_erts] == true

    assert config[:steps] == [
             :assemble,
             &Macus.Release.bundle_cassette/1,
             &Macus.Release.bundle_native_init/1,
             &Macus.Release.write_manifest/1
           ]
  end
end
