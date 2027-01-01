defmodule Macus.ExOS.SnapshotTest do
  # `Macus.ExOS.Executions.snapshot/2` against answers that exOS must not give.
  use ExUnit.Case, async: true

  alias Macus.{Configuration, Store}
  alias Macus.Access.Agents
  alias Macus.ExOS.{Client, Executions, Key}
  alias Macus.Store.WorkloadRoutes
  alias Macus.TestSupport.{ExOSRouter, StoreFixtures}

  setup do
    root = Path.join(System.tmp_dir!(), "mxs-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    StoreFixtures.start!(state, uid)
    StoreFixtures.projects!(state, uid)
    {:ok, key} = Key.create(state, uid)
    names = [gateway: "macus", audience: "vz", target: "vz-1", domain: "macus.internal"]
    {:ok, client} = Client.new(state, uid, [key: key] ++ names)

    {:ok, _} = Store.run(state, fn -> WorkloadRoutes.change(uid, "exos") end)
    StoreFixtures.agreed!(state, uid, "claude")

    token_id =
      Store.run(state, fn ->
        {:ok, _token, agent} = Agents.add(uid, "claude", true)
        agent.bearer_token.token_id
      end)

    seed = %{
      "version" => 1,
      "host_id" => "vz",
      "domain" => "macus.internal",
      "targets" => ["vz-1"],
      "gateways" => [%{"id" => "macus", "keys" => [Key.seed_entry(key)]}]
    }

    answers = start_supervised!({Agent, fn -> [] end})

    handler = fn _request ->
      Agent.get_and_update(answers, fn [answer | rest] -> {answer, rest} end)
    end

    router =
      start_supervised!(
        {ExOSRouter, path: Configuration.exos_socket(state), seed: seed, handler: handler}
      )

    session = %{client: client, state: state, token_id: token_id}
    %{session: session, answers: answers, router: router}
  end

  test "pages of one sequence are one snapshot, with what it needs of each execution", ctx do
    first = page(%{"executions" => [execution("a", 3)], "next" => "XCP.a-b_c"})
    # A page can have nothing for the caller and still not be the last.
    empty = page(%{"executions" => [], "next" => "XCP.d"})

    denied = Map.merge(execution("b", 9), %{"stage" => "not_submitted", "reason" => "expired"})
    last = page(%{"executions" => [denied]})

    assert read(ctx, [first, empty, last]) ==
             {:ok,
              %{
                sequence: 9,
                executions: [
                  %{id: "a", stage: "running", reason: nil, sequence: 3},
                  %{id: "b", stage: "not_submitted", reason: "expired", sequence: 9}
                ]
              }}

    assert paths(ctx) == [
             "/executions",
             "/executions?next=XCP.a-b_c",
             "/executions?next=XCP.d"
           ]
  end

  test "an answer that is not a page of it is never taken for one", ctx do
    more = page(%{"next" => "XCP.a"})

    for answers <- [
          [json(%{})],
          [json([])],
          [{200, [], "not json"}],
          [page(%{"sequence" => nil})],
          [page(%{"sequence" => -1})],
          [page(%{"sequence" => 9.0})],
          [page(%{"executions" => nil})],
          [page(%{"executions" => [nil]})],
          [page(%{"executions" => [Map.delete(execution("a", 3), "execution_id")]})],
          [page(%{"executions" => [Map.delete(execution("a", 3), "journal_sequence")]})],
          [page(%{"executions" => [execution("a/../b", 3)]})],
          # Committed after the sequence that the page claims to show.
          [page(%{"executions" => [execution("a", 10)]})],
          [page(%{"next" => ""})],
          [page(%{"next" => 5})],
          [page(%{"next" => "XCP.a&after=1"})],
          [page(%{"next" => "XCP.a\n"})],
          [page(%{"next" => String.duplicate("a", 4_097)})],
          [json(%{"sequence" => 9, "executions" => []})],
          # Pages of different sequences are not one state.
          [more, page(%{"sequence" => 10})],
          [more, page(%{"sequence" => 8})]
        ] do
      before = length(paths(ctx))
      assert {answers, {:error, %{code: "invalid_response"}}} = {answers, read(ctx, answers)}
      assert length(paths(ctx)) == before + length(answers)
    end
  end

  test "a page that is not answered ends the reading, and nothing is asked twice", ctx do
    more = page(%{"next" => "XCP.a"})
    assert {:error, %{outcome: :unknown}} = read(ctx, [more, :close])
    assert length(paths(ctx)) == 2

    unavailable = %{"error" => %{"code" => "journal_unavailable", "retryable" => true}}
    assert {:error, %{code: "journal_unavailable"}} = read(ctx, [json(unavailable, 503)])
    assert length(paths(ctx)) == 3
  end

  defp read(ctx, answers) do
    Agent.update(ctx.answers, fn _ -> answers end)
    Executions.snapshot(ctx.session, System.monotonic_time(:millisecond) + 5_000)
  end

  defp paths(ctx), do: for(request <- ExOSRouter.verified(ctx.router), do: request.path)

  defp page(changes) do
    %{"sequence" => 9, "approvals" => [], "executions" => [], "next" => nil}
    |> Map.merge(changes)
    |> json()
  end

  defp execution(id, sequence),
    do: %{"execution_id" => id, "stage" => "running", "journal_sequence" => sequence}

  defp json(body, status \\ 200),
    do: {status, [{"content-type", "application/json"}], Jason.encode!(body)}
end
