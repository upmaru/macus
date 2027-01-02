defmodule Macus.Store.SetupRunsTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Store.{Actor, Event, Governed, SetupRun, SetupRuns}
  alias Macus.TestSupport.StoreFixtures

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp_dir} do
    {:ok, state} = Configuration.new(tmp_dir)
    gateway_dir = Configuration.gateway_dir(state)
    File.mkdir!(gateway_dir)
    File.chmod!(gateway_dir, 0o700)
    %{uid: uid} = File.lstat!(gateway_dir)
    StoreFixtures.start!(state, uid)
    File.mkdir_p!(Path.dirname(SetupRuns.path(state)))
    %{state: state, uid: uid}
  end

  defp record!(state, lines) do
    path = SetupRuns.path(state)
    File.write!(path, Enum.map_join(lines, &(Jason.encode!(&1) <> "\n")))
    File.chmod!(path, 0o600)
  end

  defp line(run, at, step, status), do: %{run: run, at: at, step: step, status: status}

  defp runs(state) do
    Store.run(state, fn ->
      Repo.all(from r in SetupRun, order_by: r.id, preload: [])
    end)
  end

  defp events(state) do
    Store.run(state, fn ->
      Repo.all(from e in Event.of(SetupRun), order_by: e.id, preload: :actor)
    end)
  end

  test "the setup run graph is empty and every transition is refused", ctx do
    assert Governed.graph(SetupRun.Transitions) == []

    record!(ctx.state, [line("a", "2026-12-01T10:00:00Z", "image", "ready")])
    assert {:ok, 1} = Store.run(ctx.state, fn -> SetupRuns.import(ctx.state, ctx.uid) end)

    Store.run(ctx.state, fn ->
      [run] = Repo.all(SetupRun)

      for name <- ["finish", "fail", "retry", "interrupt"] do
        assert Governed.transition(run, Actor.system(), name) == {:error, :invalid_transition}
      end
    end)

    assert length(events(ctx.state)) == 1
  end

  test "a recorded progress file imports finished runs once, as the system", ctx do
    record!(ctx.state, [
      line("first", "2026-12-01T10:00:00Z", "image", "running"),
      line("first", "2026-12-01T10:05:00Z", "incus", "failed"),
      line("second", "2026-12-02T10:00:00Z", "image", "running"),
      "not json",
      %{run: "second", at: "yesterday", status: "ready"},
      # A time that is not a string is a malformed line, never an exception.
      %{run: "second", at: nil, status: "ready"},
      %{run: "second", at: 1_765_000_000, status: "ready"},
      %{run: "second", at: ["2026-12-02T10:30:00Z"], status: "ready"},
      line("third", "2026-12-03T10:00:00Z", "image", "running"),
      line("third", "2026-12-03T10:20:00Z", "ready", "ready"),
      line("fourth", "2026-12-04T10:00:00Z", "image", "running")
    ])

    # Lines that are not objects are skipped.
    File.write!(SetupRuns.path(ctx.state), "{\"broken\n", [:append])

    assert {:ok, 3} = Store.run(ctx.state, fn -> SetupRuns.import(ctx.state, ctx.uid) end)

    assert Enum.map(runs(ctx.state), &{&1.run_id, &1.current_state, &1.last_step}) == [
             {"first", "failed", "incus"},
             {"second", "interrupted", "image"},
             {"third", "ready", "ready"}
           ]

    assert [%{finished_at: ~U[2026-12-01 10:05:00Z]}, %{finished_at: nil}, _] = runs(ctx.state)

    assert Enum.map(events(ctx.state), &{&1.name, &1.actor.key}) ==
             List.duplicate({"import", "system:macus"}, 3)

    # The newest run finishes later; a second start imports only it.
    File.write!(
      SetupRuns.path(ctx.state),
      Jason.encode!(line("fourth", "2026-12-04T10:30:00Z", "ready", "ready")) <> "\n",
      [:append]
    )

    assert {:ok, 1} = Store.run(ctx.state, fn -> SetupRuns.import(ctx.state, ctx.uid) end)
    assert {:ok, 0} = Store.run(ctx.state, fn -> SetupRuns.import(ctx.state, ctx.uid) end)
    assert length(events(ctx.state)) == 4
  end

  test "a missing, writable or foreign progress file imports nothing", ctx do
    assert {:ok, 0} = Store.run(ctx.state, fn -> SetupRuns.import(ctx.state, ctx.uid) end)

    record!(ctx.state, [line("a", "2026-12-01T10:00:00Z", "image", "ready")])
    File.chmod!(SetupRuns.path(ctx.state), 0o666)
    assert {:ok, 0} = Store.run(ctx.state, fn -> SetupRuns.import(ctx.state, ctx.uid) end)

    File.chmod!(SetupRuns.path(ctx.state), 0o600)
    assert {:ok, 0} = Store.run(ctx.state, fn -> SetupRuns.import(ctx.state, ctx.uid + 1) end)
    assert runs(ctx.state) == []
  end
end
