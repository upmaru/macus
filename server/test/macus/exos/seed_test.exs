defmodule Macus.ExOS.SeedTest do
  use ExUnit.Case, async: true

  alias Macus.Configuration
  alias Macus.ExOS.{Key, Seed}

  @moduletag :tmp_dir
  @bridge Path.expand("../../../../Integration/guest/bridge.py", __DIR__)

  setup %{tmp_dir: root} do
    keys =
      for name <- ["one", "two"] do
        dir = Path.join(root, name)
        File.mkdir_p!(Path.join(dir, "server"))
        for path <- [dir, Path.join(dir, "server")], do: File.chmod!(path, 0o700)
        {:ok, state} = Configuration.new(dir)
        {:ok, key} = Key.create(state, File.lstat!(dir).uid)
        key
      end

    # The form of a reader key, made for this test. Nobody has the private one.
    reader =
      <<0::size(1152)-unit(8)>> <> :crypto.strong_rand_bytes(32) <> <<9, 0::size(31)-unit(8)>>

    values = %{
      host_id: "host-1",
      domain: "macus.internal",
      target: "host-1",
      gateway: "macus",
      keys: Enum.take(keys, 1),
      reader: reader
    }

    %{values: values, keys: keys}
  end

  defp digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  test "holds the documented public values and nothing else", %{values: values} do
    assert {:ok, seed} = Seed.build(values)
    [key] = values.keys

    assert Jason.decode!(seed.bytes) == %{
             "version" => 1,
             "host_id" => "host-1",
             "domain" => "macus.internal",
             "targets" => ["host-1"],
             "gateways" => [%{"id" => "macus", "keys" => [Key.seed_entry(key)]}],
             "reader" => %{
               "alg" => "X-Wing",
               "public_key" => Base.url_encode64(values.reader, padding: false)
             }
           }

    assert seed.sha256 == digest(seed.bytes)
    assert seed.reader_key_id == digest(values.reader)
    # Whatever else the caller has is not sent.
    assert Seed.build(Map.put(values, :private_key, "SECRET")) == {:ok, seed}
    refute inspect(seed) =~ "macus.internal"
  end

  test "the same values give the same bytes, and every change others", context do
    %{values: values, keys: keys} = context
    assert {:ok, seed} = Seed.build(values)
    assert {:ok, ^seed} = values |> Enum.reverse() |> Map.new() |> Seed.build()
    # The fields stand in one written order, whatever a map's own order is.
    assert seed.bytes =~
             ~r/\A{"version":1,"host_id":.*,"domain":.*,"targets":.*,"gateways":\[{"id":"macus","keys":\[{"key_id":.*,"public_key":.*}\]}\],"reader":{"alg":.*,"public_key":.*}}\z/

    others =
      for change <- [
            %{host_id: "host-2"},
            %{domain: "other.internal"},
            %{target: "host-2"},
            %{gateway: "other"},
            %{keys: keys},
            %{reader: nil}
          ] do
        assert {:ok, other} = Seed.build(Map.merge(values, change))
        other.sha256
      end

    assert length(Enum.uniq([seed.sha256 | others])) == 7
  end

  test "lists the host beside another target", %{values: values} do
    {:ok, seed} = Seed.build(%{values | target: "local"})
    assert Jason.decode!(seed.bytes)["targets"] == ["host-1", "local"]
    # The baseline is for the host, and agents use the other one.
    {:ok, seed} = Seed.build(%{values | target: "host-1"})
    assert Jason.decode!(seed.bytes)["targets"] == ["host-1"]
  end

  test "a seed without a reader key says so", %{values: values} do
    assert {:ok, %{reader_key_id: nil} = seed} = Seed.build(%{values | reader: nil})
    refute Map.has_key?(Jason.decode!(seed.bytes), "reader")
    assert {:ok, ^seed} = Seed.build(Map.delete(values, :reader))
  end

  test "nothing the size of a private key is taken for the reader key", %{values: values} do
    for size <- [0, 32, 1184, 1215, 1217, 2432] do
      assert {:error, :invalid} = Seed.build(%{values | reader: :binary.copy(<<0>>, size)})
    end

    for change <- [%{keys: []}, %{keys: [%{"key_id" => "k"}]}, %{host_id: nil}, %{domain: 7}] do
      assert {:error, :invalid} = Seed.build(Map.merge(values, change))
    end

    assert {:error, :invalid} = Seed.build(nil)
  end

  test "the guest helper accepts it and reports the same two values", context do
    %{values: values, keys: keys, tmp_dir: root} = context
    path = Path.join(root, "seed.json")

    script = """
    import importlib.util, json, sys
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("bridge", sys.argv[1])
    bridge = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(bridge)
    print(json.dumps(bridge.describe_exos_seed(open(sys.argv[2], "rb").read())))
    """

    for values <- [
          values,
          %{values | keys: keys},
          %{values | reader: nil},
          # Another name for agents than the one of the host, as in a release.
          %{values | target: "local"}
        ] do
      {:ok, seed} = Seed.build(values)
      File.write!(path, seed.bytes)
      assert {answer, 0} = System.cmd("python3", ["-c", script, @bridge, path])
      answer = Jason.decode!(answer)
      assert answer["state"] == "installed"
      assert answer["sha256"] == seed.sha256
      assert answer["reader_key_id"] == seed.reader_key_id
    end
  end
end
