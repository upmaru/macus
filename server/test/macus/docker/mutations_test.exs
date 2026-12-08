defmodule Macus.Docker.MutationsTest do
  use ExUnit.Case, async: false

  alias Macus.Docker.Mutations

  test "serializes versioned, percent-encoded create and rename routes" do
    assert Mutations.route?("POST", "/v1.57/containers/cr%65ate")
    assert Mutations.route?("POST", "/v1.57/containers/nginx/rename")
    refute Mutations.route?("GET", "/v1.57/containers/json")
    assert Mutations.route?("POST", "/v1.57/networks/create")
    assert Mutations.route?("POST", "/v1.57/volumes/create")

    observer = self()

    first =
      Task.async(fn ->
        Mutations.run(1_000, fn _ ->
          send(observer, {:entered, self()})
          receive do: (:release -> :first)
        end)
      end)

    assert_receive {:entered, pid}
    assert pid == first.pid

    second =
      Task.async(fn ->
        Mutations.run(1_000, fn _ ->
          send(observer, {:entered, self()})
          :second
        end)
      end)

    refute_receive {:entered, _}, 50

    assert Mutations.run(25, fn _ -> flunk("the name mutation is already in progress") end) ==
             :busy

    send(first.pid, :release)
    assert Task.await(first) == {:ok, :first}
    assert_receive {:entered, pid}, 500
    assert pid == second.pid
    assert Task.await(second) == {:ok, :second}
  end

  test "a request cancelled by its caller releases the mutation lock" do
    observer = self()

    {owner, monitor} =
      spawn_monitor(fn ->
        Mutations.run(1_000, fn _ ->
          send(observer, :entered)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :entered
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}
    assert Mutations.run(500, fn _ -> :acquired end) == {:ok, :acquired}
  end
end
