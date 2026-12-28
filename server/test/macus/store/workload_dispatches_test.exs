defmodule Macus.Store.WorkloadDispatchesTest do
  use ExUnit.Case, async: true

  alias Macus.{Repo, Store}
  alias Macus.Store.{WorkloadDispatch, WorkloadDispatches}
  alias Macus.TestSupport.StoreFixtures

  setup do
    root = Path.join(System.tmp_dir!(), "macus-dispatches-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {dir, uid} = Macus.TestSupport.AuthFixtures.state!(root)
    {:ok, state} = Macus.Configuration.new(dir)
    StoreFixtures.start!(state, uid)
    %{state: state}
  end

  test "a key is bound once for each principal and target", ctx do
    run(ctx, fn ->
      assert WorkloadDispatches.find("agent:a", "vz-1", "k") == nil
      assert {:new, first} = WorkloadDispatches.bind("agent:a", "vz-1", "k", dispatch("1"))
      assert {:bound, ^first} = WorkloadDispatches.bind("agent:a", "vz-1", "k", dispatch("2"))
      assert WorkloadDispatches.find("agent:a", "vz-1", "k") == first

      for {principal, target, key, id} <- [
            {"agent:b", "vz-1", "k", "3"},
            {"agent:a", "vz-2", "k", "4"},
            {"agent:a", "vz-1", "K", "5"}
          ] do
        assert {:new, %{dispatch_id: ^id}} =
                 WorkloadDispatches.bind(principal, target, key, dispatch(id))
      end

      # Two keys never share a dispatch.
      assert WorkloadDispatches.bind("agent:c", "vz-1", "k", dispatch("1")) ==
               {:error, :not_stored}
    end)
  end

  test "of concurrent calls with one key, one binds it", ctx do
    bound =
      1..8
      |> Task.async_stream(
        fn n ->
          run(ctx, fn -> WorkloadDispatches.bind("agent:a", "vz-1", "k", dispatch("#{n}")) end)
        end,
        max_concurrency: 8,
        timeout: 30_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(bound, &match?({:new, _}, &1)) == 1
    assert [_one] = bound |> Enum.map(&elem(&1, 1).dispatch_id) |> Enum.uniq()
    assert run(ctx, fn -> Repo.aggregate(WorkloadDispatch, :count) end) == 1
  end

  test "a delivery is settled once no other one of its dispatch can be accepted", ctx do
    run(ctx, fn ->
      {:new, one} = WorkloadDispatches.bind("agent:a", "vz-1", "k", dispatch("1"))
      {:new, two} = WorkloadDispatches.bind("agent:a", "vz-1", "l", dispatch("2"))
      now = DateTime.utc_now()

      deliver = fn dispatch, seconds ->
        {:ok, delivery} = WorkloadDispatches.deliver(dispatch, DateTime.add(now, seconds))
        delivery
      end

      first = deliver.(one, -10)
      assert WorkloadDispatches.settled?(first)
      second = deliver.(one, 300)
      assert WorkloadDispatches.settled?(second)
      # The second can still be accepted after exOS refused the first.
      refute WorkloadDispatches.settled?(first)
      refute one |> deliver.(300) |> WorkloadDispatches.settled?()
      assert two |> deliver.(300) |> WorkloadDispatches.settled?()
    end)
  end

  test "the database refuses to change or delete a binding or a delivery", ctx do
    run(ctx, fn ->
      {:new, dispatch} = WorkloadDispatches.bind("agent:a", "vz-1", "k", dispatch("1"))
      {:ok, _} = WorkloadDispatches.deliver(dispatch, DateTime.utc_now())

      for {statement, message} <- [
            {"UPDATE workload_dispatches SET dispatch_id = 'x'", ~r/refuses UPDATE/},
            {"DELETE FROM workload_dispatches", ~r/refuses DELETE/},
            {"UPDATE workload_deliveries SET accepted_until = 'x'", ~r/refuses UPDATE/},
            {"DELETE FROM workload_deliveries", ~r/refuses DELETE/}
          ],
          do: assert_raise(Exqlite.Error, message, fn -> Repo.query!(statement) end)
    end)
  end

  defp dispatch(id),
    do: %{
      dispatch_id: id,
      nonce: "n",
      operation: "incus_instance_create",
      contract_version: "1",
      body_hmac: "digest",
      secret_id: "secret"
    }

  defp run(ctx, fun), do: Store.run(ctx.state, fun)
end
