defmodule Macus.Docker.StateTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Docker.State
  alias Macus.Store.{DockerEngine, Event, Governed}
  alias Macus.TestSupport.StoreFixtures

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
    StoreFixtures.start!(state, uid)
    assert State.load(state, uid) == {:ok, nil}
    assert :ok = State.write(state, uid, @record)
    %{state: state, uid: uid}
  end

  defp engine(ctx), do: Store.run(ctx.state, &State.engine/0)

  defp events(ctx) do
    Store.run(ctx.state, fn ->
      Repo.all(from e in Event.of(DockerEngine), order_by: e.id, preload: :actor)
    end)
  end

  test "the docker engine graph is exactly its six transitions" do
    assert Governed.graph(DockerEngine.Transitions) == [
             {"absent", "creating", "create"},
             {"creating", "failed", "fail"},
             {"creating", "ready", "finish"},
             {"failed", "creating", "retry"},
             {"ready", "stopped", "stop"},
             {"stopped", "ready", "start"}
           ]

    assert [%{governs: :current_state, lock: :lock_version}] = DockerEngine.governors()
  end

  test "a first write brings the engine from absent to ready as the system", ctx do
    assert %DockerEngine{current_state: "ready", lock_version: 2} = engine(ctx)

    assert Enum.map(events(ctx), &{&1.name, &1.actor.key, &1.metadata.changes["current_state"]}) ==
             [
               {"create", "system:macus", %{"from" => "absent", "to" => "creating"}},
               {"finish", "system:macus", %{"from" => "creating", "to" => "ready"}}
             ]

    # Later writes change fields only.
    assert :ok = State.write(ctx.state, ctx.uid, %{@record | fingerprint: "abc"})
    assert length(events(ctx)) == 2
    assert {:ok, %{fingerprint: "abc"}} = State.load(ctx.state, ctx.uid)
  end

  test "a failed or stopped engine returns to ready on the next successful write", ctx do
    Store.run(ctx.state, fn ->
      system = Macus.Store.Actor.system()
      {:ok, stopped} = Governed.transition(State.engine(), system, "stop")
      assert stopped.current_state == "stopped"
    end)

    assert :ok = State.write(ctx.state, ctx.uid, @record)
    assert engine(ctx).current_state == "ready"
    assert events(ctx) |> List.last() |> Map.get(:name) == "start"
  end

  test "omitted, empty and populated placements round-trip", ctx do
    assert {:ok, @record} = State.load(ctx.state, ctx.uid)

    for placements <- [%{}, %{"shop" => :native, "shop-v2" => :nested, "shop_v2" => :nested}] do
      record = Map.put(@record, :compose_placements, placements)
      assert :ok = State.write(ctx.state, ctx.uid, record)
      assert {:ok, ^record} = State.load(ctx.state, ctx.uid)
    end
  end

  test "forwarding is an optional boolean independent of Compose placement", ctx do
    for enabled <- [true, false] do
      record =
        Map.merge(@record, %{forward_ports: enabled, compose_placements: %{"shop" => :native}})

      assert :ok = State.write(ctx.state, ctx.uid, record)
      assert {:ok, ^record} = State.load(ctx.state, ctx.uid)
    end
  end

  test "invalid values change nothing", ctx do
    original = engine(ctx)

    for {key, value} <- [
          forward_ports: nil,
          forward_ports: 1,
          forward_ports: "true",
          compose_default_native: "true",
          compose_placements: nil,
          compose_placements: %{"shop" => "native"},
          compose_placements: %{"shop" => :unknown},
          compose_placements: %{shop: :native},
          compose_placements: %{"Shop" => :native},
          compose_placements: %{String.duplicate("a", 65_536) => :native}
        ] do
      assert {:error, :unwritable} = State.write(ctx.state, ctx.uid, Map.put(@record, key, value))
      assert engine(ctx) == original
    end
  end

  test "former docker.json documents parse as before, malformed ones refuse" do
    base = ~s({"schema_version":1,"enabled":true,"project":"macus-docker","instance":"engine")

    assert {:ok, @record} = State.parse(base <> ~s(,"catalog_id":null,"fingerprint":null}))

    assert {:ok, %{compose_default_native: true, forward_ports: false} = record} =
             State.parse(
               base <>
                 ~s(,"compose_default_native":true,"forward_ports":false,"compose_placements":{"shop":"native"}})
             )

    assert record.compose_placements == %{"shop" => :native}

    for fields <- [
          ~s("forward_ports":null),
          ~s("forward_ports":1),
          ~s("forward_ports":true,"forward_ports":false),
          ~s("compose_placements":null),
          ~s("compose_placements":{"shop":"automatic"}),
          ~s("compose_placements":{"Shop":"native"}),
          ~s("compose_placements":{"shop":"native","shop":"nested"}),
          ~s("compose_default_native":"true")
        ] do
      assert State.parse(base <> "," <> fields <> "}") == :error, fields
    end

    assert State.parse("{not json") == :error
    assert State.parse(~s({"schema_version":2,"enabled":true})) == :error
  end

  test "without a running store the state is an error", ctx do
    stop_supervised!({Macus.Repo, Configuration.gateway_dir(ctx.state)})
    assert State.load(ctx.state, ctx.uid) == {:error, :unsafe}
    assert State.write(ctx.state, ctx.uid, @record) == {:error, :unwritable}
  end
end
