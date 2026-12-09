defmodule Macus.Ingress.RoutesTest do
  use ExUnit.Case, async: true

  alias Macus.Configuration
  alias Macus.Ingress.Routes

  @id String.duplicate("a", 64)
  @other String.duplicate("b", 64)
  @route %{host: "app.team.macus.internal", container_id: @id, port: 8080}

  test "checks exact local aliases, numeric guest ports, and duplicate fields" do
    assert {:ok, %{enabled: true, routes: [@route]}} = parse([@route])

    for invalid <- [
          Map.put(@route, :host, "macus.internal"),
          Map.put(@route, :host, "foreign.example"),
          Map.put(@route, :host, "*.macus.internal"),
          Map.put(@route, :host, "UPPER.macus.internal"),
          Map.put(@route, :port, Routes.port()),
          Map.put(@route, :port, "8080"),
          Map.put(@route, :container_id, "short"),
          Map.put(@route, :upstream, "http://example.com")
        ] do
      assert {:error, :invalid} = parse([invalid])
    end

    assert {:error, :invalid} = parse([@route, @route])
    assert {:error, :invalid} = Routes.parse(~s({"enabled":true,"enabled":false,"routes":[]}))
  end

  test "requires the exact owner and an unambiguous confirmed TCP claim" do
    claim = %{container_id: @id, port: 8080, instance_uuid: "first"}
    replaced = %{claim | container_id: @other, instance_uuid: "second"}

    assert {[@route], []} = Routes.confirm([@route], %{ports: %{8080 => [claim]}})

    assert [{"app.team.macus.internal", ^claim}] =
             Routes.claims([@route], %{ports: %{8080 => [claim]}})

    for entries <- [[], [replaced], [claim, replaced]] do
      assert {[], [@route]} = Routes.confirm([@route], %{ports: %{8080 => entries}})
    end

    assert [%{host: "app.team.macus.internal", port: 8080}] = Routes.guest([@route])
  end

  @tag :tmp_dir
  test "owner state round-trips and unsafe records are preserved", %{tmp_dir: tmp_dir} do
    File.chmod!(tmp_dir, 0o700)
    {:ok, config} = Configuration.new(tmp_dir)
    directory = Configuration.gateway_dir(config)
    File.mkdir!(directory)
    File.chmod!(directory, 0o700)
    uid = File.lstat!(directory).uid

    assert {:ok, nil} = Routes.load(config, uid)

    record = %{enabled: true, routes: [@route]}
    assert :ok = Routes.save(config, uid, record)
    assert {:ok, ^record} = Routes.load(config, uid)

    file = Path.join(directory, "ingress.json")
    original = File.read!(file)
    File.chmod!(file, 0o644)
    assert {:error, :invalid} = Routes.load(config, uid)
    assert {:error, :invalid} = Routes.save(config, uid, %{enabled: false, routes: []})
    assert File.read!(file) == original
  end

  defp parse(rows), do: Routes.parse(Jason.encode!(%{enabled: true, routes: rows}))
end
