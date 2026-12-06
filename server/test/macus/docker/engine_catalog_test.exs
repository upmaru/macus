defmodule Macus.Docker.EngineCatalogTest do
  use ExUnit.Case, async: true

  alias Macus.Docker.EngineCatalog

  @release "https://github.com/upmaru/macus-appliance"
  @shipped Path.expand("../../../priv/docker/engine.json", __DIR__)

  defp entry(overrides \\ %{}) do
    Map.merge(
      %{
        "schema_version" => 1,
        "id" => "docker-engine-29.10.0-1",
        "architecture" => "aarch64",
        "incus_fingerprint" => "8f3c2a" <> String.duplicate("1b", 29),
        "archive_name" => "docker-engine-29.10.0-1.incus.tar.xz",
        "archive_url" =>
          "#{@release}/releases/download/docker-engine-29.10.0-1/docker-engine-29.10.0-1.incus.tar.xz",
        "archive_bytes" => 187_654_321,
        "debian_suite" => "trixie",
        "docker_version" => "29.10.0",
        "helper" => %{
          "repository" => "upmaru/opsmaru-containers",
          "commit" => "5dc45090297dc700664477acf5d04fa7217df55e",
          "sha256" => "b689ab9763aeff61206d020469a724b37596e1b221780b2c99a3c29f42610253",
          "install_path" => "/usr/local/libexec/opsmaru/exec-socket-bridge"
        },
        "lock_sha256" => "4e1d" <> String.duplicate("a7", 30),
        "build" => %{
          "commit" => "85c99d5" <> String.duplicate("0a", 16) <> "1",
          "workflow_run_url" => "#{@release}/actions/runs/43000000001",
          "attestation_url" => "#{@release}/attestations/70000001"
        }
      },
      overrides
    )
  end

  defp parse(map), do: EngineCatalog.parse({:ok, IO.iodata_to_binary(:json.encode(map))})

  test "a measured entry pins one fingerprint and nothing else" do
    assert {:ok, %EngineCatalog{} = image} = parse(entry())
    assert image.id == "docker-engine-29.10.0-1"
    assert image.docker_version == "29.10.0"
    assert image.helper_path == "/usr/local/libexec/opsmaru/exec-socket-bridge"

    assert EngineCatalog.spec_source(image) == %{
             "type" => "image",
             "fingerprint" => entry()["incus_fingerprint"]
           }
  end

  test "an absent entry is unavailable" do
    assert EngineCatalog.parse(:absent) == {:error, {:unavailable, :absent}}
  end

  test "a malformed entry is unavailable" do
    for bytes <- ["", "not json", "[]", "{\"schema_version\": 1}", "null"] do
      assert EngineCatalog.parse({:ok, bytes}) == {:error, {:unavailable, :malformed}}, bytes
    end

    malformed = [
      Map.delete(entry(), "lock_sha256"),
      # An alias or a server could resolve to some other image.
      Map.put(entry(), "alias", "images:debian/13"),
      Map.put(entry(), "server", "https://images.linuxcontainers.org"),
      entry(%{"schema_version" => 2}),
      entry(%{"archive_bytes" => "187654321"}),
      entry(%{"incus_fingerprint" => :null}),
      entry(%{"docker_version" => ""}),
      entry(%{"helper" => Map.delete(entry()["helper"], "sha256")}),
      entry(%{"build" => Map.put(entry()["build"], "extra", "x")})
    ]

    for map <- malformed do
      assert parse(map) == {:error, {:unavailable, :malformed}}, inspect(map)
    end
  end

  test "an unmeasured entry is unavailable" do
    other = "https://github.com/someone/fork"

    unmeasured = [
      entry(%{"incus_fingerprint" => String.duplicate("0", 64)}),
      entry(%{"incus_fingerprint" => String.duplicate("A1", 32)}),
      entry(%{"lock_sha256" => String.duplicate("f", 64)}),
      entry(%{"helper" => %{entry()["helper"] | "sha256" => String.duplicate("0", 64)}}),
      entry(%{"helper" => %{entry()["helper"] | "repository" => "someone/fork"}}),
      entry(%{"helper" => %{entry()["helper"] | "install_path" => "/usr/local/../bin/bridge"}}),
      entry(%{"docker_version" => "29.10.1"}),
      entry(%{"id" => "docker-engine-29.10.0-0"}),
      entry(%{"architecture" => "x86_64"}),
      entry(%{"debian_suite" => "bookworm"}),
      entry(%{"archive_name" => "engine.tar.xz"}),
      entry(%{
        "archive_url" =>
          "#{other}/releases/download/docker-engine-29.10.0-1/docker-engine-29.10.0-1.incus.tar.xz"
      }),
      entry(%{"archive_bytes" => 0}),
      entry(%{"archive_bytes" => 2 * 1024 ** 3}),
      entry(%{"build" => %{entry()["build"] | "workflow_run_url" => "#{other}/actions/runs/1"}}),
      entry(%{
        "build" => %{entry()["build"] | "attestation_url" => "#{@release}/attestations/x"}
      }),
      entry(%{"build" => %{entry()["build"] | "commit" => "85c99d5"}})
    ]

    for map <- unmeasured do
      assert parse(map) == {:error, {:unavailable, :unmeasured}}, inspect(map)
    end
  end

  test "the shipped entry pins the published engine image" do
    assert {:ok, %EngineCatalog{} = image} = EngineCatalog.current()
    assert EngineCatalog.parse(File.read(@shipped)) == {:ok, image}

    assert image.id == "docker-engine-29.10.0-2"
    assert image.archive_bytes == 130_908_492

    assert EngineCatalog.spec_source(image) == %{
             "type" => "image",
             "fingerprint" => "2c6644521b5184dfe1452c876f6e2aebafd816a4a4acf70700d63f1830ce82ad"
           }
  end
end
