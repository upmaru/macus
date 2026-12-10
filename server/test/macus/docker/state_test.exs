defmodule Macus.Docker.StateTest do
  use ExUnit.Case, async: true

  alias Macus.Configuration
  alias Macus.Docker.State

  @record %{
    enabled: true,
    project: "macus-docker",
    instance: "engine",
    catalog_id: nil,
    fingerprint: nil
  }

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp_dir} do
    {:ok, state} = Configuration.new(tmp_dir)
    gateway_dir = Configuration.gateway_dir(state)
    File.mkdir!(gateway_dir)
    File.chmod!(gateway_dir, 0o700)
    %{uid: uid} = File.lstat!(gateway_dir)
    assert :ok = State.write(state, uid, @record)
    %{state: state, uid: uid, path: State.path(state)}
  end

  test "omitted, empty and populated placements retain their own wire forms", ctx do
    assert {:ok, @record} = State.load(ctx.state, ctx.uid)
    refute Map.has_key?(ctx.path |> File.read!() |> Jason.decode!(), "compose_placements")

    for {placements, json} <- [
          {%{}, %{}},
          {%{"shop" => :native, "shop-v2" => :nested, "shop_v2" => :nested},
           %{"shop" => "native", "shop-v2" => "nested", "shop_v2" => "nested"}}
        ] do
      record = Map.put(@record, :compose_placements, placements)
      assert :ok = State.write(ctx.state, ctx.uid, record)
      assert {:ok, ^record} = State.load(ctx.state, ctx.uid)

      assert %{"schema_version" => 1, "compose_placements" => ^json} =
               ctx.path |> File.read!() |> Jason.decode!()
    end
  end

  test "forwarding is an optional boolean independent of Compose placement", ctx do
    refute Map.has_key?(ctx.path |> File.read!() |> Jason.decode!(), "forward_ports")

    for enabled <- [true, false] do
      record =
        Map.merge(@record, %{forward_ports: enabled, compose_placements: %{"shop" => :native}})

      assert :ok = State.write(ctx.state, ctx.uid, record)
      assert {:ok, ^record} = State.load(ctx.state, ctx.uid)

      assert %{"forward_ports" => ^enabled, "compose_placements" => %{"shop" => "native"}} =
               ctx.path |> File.read!() |> Jason.decode!()
    end
  end

  test "invalid forwarding values and duplicate settings fail closed", ctx do
    original = File.read!(ctx.path)

    for value <- [nil, 1, "true"] do
      assert {:error, :unwritable} =
               State.write(ctx.state, ctx.uid, Map.put(@record, :forward_ports, value))

      assert File.read!(ctx.path) == original
    end

    prefix = original |> String.trim_trailing() |> String.trim_trailing("}")

    for fields <- [
          ~s("forward_ports":null),
          ~s("forward_ports":1),
          ~s("forward_ports":"true"),
          ~s("forward_ports":true,"forward_ports":false)
        ] do
      File.write!(ctx.path, prefix <> "," <> fields <> "}")
      assert {:error, :invalid} = State.load(ctx.state, ctx.uid), fields
    end
  end

  test "malformed placements and duplicates fail even when another entry is valid", ctx do
    original = ctx.path |> File.read!() |> String.trim_trailing() |> String.trim_trailing("}")

    for fields <- [
          ~s("compose_placements":null),
          ~s("compose_placements":[]),
          ~s("compose_placements":"native"),
          ~s("compose_placements":{"shop":"automatic"}),
          ~s("compose_placements":{"shop":1}),
          ~s("compose_placements":{"Shop":"native"}),
          ~s("compose_placements":{"-shop":"native"}),
          ~s("compose_placements":{"shop.2":"native"}),
          ~s("compose_placements":{"shop":"native","shop":"nested"}),
          ~s("compose_placements":null,"compose_placements":{}),
          ~s("compose_placements":{},"compose_placements":{})
        ] do
      File.write!(ctx.path, original <> "," <> fields <> "}")
      assert {:error, :invalid} = State.load(ctx.state, ctx.uid), fields
    end
  end

  test "automatic placement is explicit in state and rejects malformed or duplicate values",
       ctx do
    automatic = Map.put(@record, :compose_default_native, true)
    assert :ok = State.write(ctx.state, ctx.uid, automatic)
    assert {:ok, ^automatic} = State.load(ctx.state, ctx.uid)

    original = ctx.path |> File.read!() |> String.trim_trailing() |> String.trim_trailing("}")
    File.write!(ctx.path, original <> ~s(,"compose_default_native":false}))
    assert {:error, :invalid} = State.load(ctx.state, ctx.uid)

    malformed = Map.put(@record, :compose_default_native, "true")
    assert {:error, :unwritable} = State.write(ctx.state, ctx.uid, malformed)
  end

  test "writing malformed or oversized placement leaves a usable record in place", ctx do
    original = File.read!(ctx.path)

    for placements <- [
          nil,
          %{"shop" => "native"},
          %{"shop" => :unknown},
          %{shop: :native},
          %{"Shop" => :native},
          %{String.duplicate("a", 65_536) => :native}
        ] do
      assert {:error, :unwritable} =
               State.write(ctx.state, ctx.uid, Map.put(@record, :compose_placements, placements))

      assert File.read!(ctx.path) == original
    end
  end
end
