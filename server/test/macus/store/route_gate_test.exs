defmodule Macus.Store.RouteGateTest do
  # The gate's times are application settings.
  use ExUnit.Case, async: false

  alias Macus.{Configuration, Store}
  alias Macus.MCP.CallLimit
  alias Macus.Store.{RouteGate, WorkloadRoutes}
  alias Macus.TestSupport.StoreFixtures

  # Longer than any test. What a test waits for is always an event.
  @never 3_600_000
  @patience 60_000

  setup do
    root = Path.join(System.tmp_dir!(), "macus-gate-#{System.unique_integer([:positive])}")
    gateway = Path.join([root, "state", "server"])
    File.mkdir_p!(gateway)
    for dir <- [root, Path.dirname(gateway), gateway], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(Path.dirname(gateway))
    ctx = %{state: state, uid: File.lstat!(gateway).uid}
    StoreFixtures.start!(ctx.state, ctx.uid)
    StoreFixtures.projects!(ctx.state, ctx.uid)
    times(wait_ms: @never, grace_ms: @never)
    ctx
  end

  test "a change with nothing running is made at once", ctx do
    assert RouteGate.change(ctx.state, ctx.uid, "exos") == {:ok, %{count: 1, ended: 0}}
    assert RouteGate.change(ctx.state, ctx.uid, "exos") == {:error, :unchanged}
    assert RouteGate.run(ctx.state, fn -> route(ctx) end) == {:ok, {"exos", 1}}
    assert RouteGate.change(ctx.state, ctx.uid, "direct") == {:ok, %{count: 2, ended: 0}}
    assert RouteGate.run(ctx.state, fn -> route(ctx) end) == {:ok, {"direct", 2}}
  end

  for {from, to, before, later} <- [
        {"direct", "exos", {"direct", 0}, {"exos", 1}},
        {"exos", "direct", {"exos", 1}, {"direct", 2}}
      ] do
    test "from #{from} to #{to}, a running request ends on its path and none begins", ctx do
      if unquote(from) == "exos", do: {:ok, _} = RouteGate.change(ctx.state, ctx.uid, "exos")
      request = request(ctx, fn -> {route(ctx), wait(), route(ctx)} end)
      change = change(ctx, unquote(to))
      closed!(ctx)

      # Refused, and not kept for the other path.
      assert RouteGate.run(ctx.state, fn -> flunk("ran") end) == :closed
      assert RouteGate.change(ctx.state, ctx.uid, unquote(to)) == {:error, :route_changing}
      assert route(ctx) == unquote(Macro.escape(before))
      assert Task.yield(change, 0) == nil

      release(request)

      assert {:ok, {unquote(Macro.escape(before)), :released, unquote(Macro.escape(before))}} =
               Task.await(request.task, @patience)

      count = elem(unquote(Macro.escape(later)), 1)
      assert Task.await(change, @patience) == {:ok, %{count: count, ended: 0}}
      assert RouteGate.run(ctx.state, fn -> route(ctx) end) == {:ok, unquote(Macro.escape(later))}
    end
  end

  test "a change to the same route interrupts nothing", ctx do
    request = request(ctx, &wait/0)
    assert RouteGate.change(ctx.state, ctx.uid, "direct") == {:error, :unchanged}
    assert RouteGate.run(ctx.state, fn -> :open end) == {:ok, :open}
    release(request)
    assert Task.await(request.task, @patience) == {:ok, :released}
  end

  test "the change that waits is told with the route", ctx do
    {:ok, status} = RouteGate.status(ctx.state)
    assert %{route: "direct", count: 0, changing: nil} = status
    request = request(ctx, &wait/0)
    change = change(ctx, "exos")
    closed!(ctx)
    assert RouteGate.status(ctx.state) == {:ok, %{status | changing: "exos"}}
    release(request)
    assert {:ok, _} = Task.await(change, @patience)
    assert RouteGate.status(ctx.state) == {:ok, %{status | route: "exos", count: 1}}
  end

  test "a rollback cancels a switch that waits, and it never comes", ctx do
    request = request(ctx, fn -> {wait(), CallLimit.run(@never, fn -> :done end), route(ctx)} end)
    change = change(ctx, "exos")
    closed!(ctx)
    assert RouteGate.change(ctx.state, ctx.uid, "direct") == {:cancelled, 0}
    assert Task.await(change, @patience) == {:error, :switch_cancelled}
    assert {:ok, %{route: "direct", count: 0, changing: nil}} = RouteGate.status(ctx.state)

    # New requests run at once, and the old one goes on.
    assert RouteGate.run(ctx.state, fn -> route(ctx) end) == {:ok, {"direct", 0}}
    release(request)
    assert Task.await(request.task, @patience) == {:ok, {:released, {:ok, :done}, {"direct", 0}}}
    assert RouteGate.run(ctx.state, fn -> route(ctx) end) == {:ok, {"direct", 0}}

    # Another switch is a new decision.
    assert {:ok, %{count: 1}} = RouteGate.change(ctx.state, ctx.uid, "exos")
  end

  test "a cancelled switch tells how many requests it had ended, and kills none later", ctx do
    test = self()

    # It does not take the message as its end.
    request =
      request(ctx, fn ->
        receive do: ({RouteGate, :end} -> send(test, :asked))
        wait()
      end)

    times(wait_ms: 0, grace_ms: @never)
    change = change(ctx, "exos")
    assert_receive :asked, @patience
    assert RouteGate.change(ctx.state, ctx.uid, "direct") == {:cancelled, 1}
    assert Task.await(change, @patience) == {:error, :switch_cancelled}
    release(request)
    assert Task.await(request.task, @patience) == {:ok, :released}
  end

  test "a switch does not cancel a rollback", ctx do
    {:ok, _} = RouteGate.change(ctx.state, ctx.uid, "exos")
    request = request(ctx, &wait/0)
    change = change(ctx, "direct")
    closed!(ctx)
    assert RouteGate.change(ctx.state, ctx.uid, "exos") == {:error, :route_changing}
    release(request)
    assert Task.await(change, @patience) == {:ok, %{count: 2, ended: 0}}
  end

  test "a switch that looked before a rollback does not follow it", ctx do
    {:ok, %{era: era}} = RouteGate.status(ctx.state)
    # Agents were on that path already.
    assert RouteGate.change(ctx.state, ctx.uid, "direct") == {:error, :unchanged}
    assert RouteGate.change(ctx.state, ctx.uid, "exos", era) == {:error, :switch_cancelled}
    assert route(ctx) == {"direct", 0}
    {:ok, %{era: era}} = RouteGate.status(ctx.state)
    assert {:ok, %{count: 1}} = RouteGate.change(ctx.state, ctx.uid, "exos", era)
  end

  test "a call that does not end is ended, and its process is gone before the change", ctx do
    test = self()

    request =
      request(ctx, fn ->
        {
          CallLimit.run(@never, fn ->
            send(test, {:worker, self()})
            wait()
          end),
          # A later part of the same request does not begin.
          CallLimit.run(@never, fn -> flunk("began") end),
          route(ctx)
        }
      end)

    assert_receive {:worker, worker}, @patience
    times(wait_ms: 0, grace_ms: @never)
    assert RouteGate.change(ctx.state, ctx.uid, "exos") == {:ok, %{count: 1, ended: 1}}
    refute Process.alive?(worker)
    assert Task.await(request.task, @patience) == {:ok, {:ended, :ended, {"direct", 0}}}
  end

  test "a request that does not listen is killed", ctx do
    request = request(ctx, &wait/0)
    times(wait_ms: 0, grace_ms: 0)
    assert RouteGate.change(ctx.state, ctx.uid, "exos") == {:ok, %{count: 1, ended: 1}}
    assert {:exit, :killed} = Task.yield(request.task, @patience)
  end

  test "an answer that is there at the end is given", ctx do
    request = request(ctx, fn -> {wait(), CallLimit.run(@never, fn -> :done end)} end)
    change = change(ctx, "exos")
    closed!(ctx)
    # A request that was admitted may still start its work.
    release(request)
    assert Task.await(request.task, @patience) == {:ok, {:released, {:ok, :done}}}
    assert Task.await(change, @patience) == {:ok, %{count: 1, ended: 0}}
  end

  test "a worker of a killed request counts until it is gone, and none begins after it", ctx do
    test = self()

    request =
      request(ctx, fn ->
        send(test, {:admission, RouteGate.admission()})
        wait()
      end)

    assert_receive {:admission, admission}, @patience
    parent = request.pid

    # As when its end reaches the worker later than the gate.
    worker =
      spawn(fn ->
        send(test, {:joined, RouteGate.join(admission, parent)})
        wait()
      end)

    assert_receive {:joined, :ok}, @patience
    change = change(ctx, "exos")
    closed!(ctx)
    Process.exit(parent, :kill)
    assert {:exit, :killed} = Task.yield(request.task, @patience)

    assert RouteGate.join(admission, parent) == :closed
    assert Task.yield(change, 0) == nil
    assert route(ctx) == {"direct", 0}
    send(worker, :release)
    assert Task.await(change, @patience) == {:ok, %{count: 1, ended: 0}}
  end

  test "the change waits for the worker of a call whose caller was killed", ctx do
    test = self()

    request =
      request(ctx, fn ->
        CallLimit.run(@never, fn ->
          # So that it outlives its caller.
          Process.flag(:trap_exit, true)
          send(test, {:worker, self()})
          wait()
        end)
      end)

    assert_receive {:worker, worker}, @patience
    change = change(ctx, "exos")
    closed!(ctx)
    Process.exit(request.pid, :kill)
    assert {:exit, :killed} = Task.yield(request.task, @patience)
    # The gate has seen that exit, because it answers after it.
    assert RouteGate.run(ctx.state, fn -> :open end) == :closed
    assert route(ctx) == {"direct", 0}
    send(worker, :release)
    assert Task.await(change, @patience) == {:ok, %{count: 1, ended: 0}}
  end

  test "a held topic is asked to end when the change begins", ctx do
    :ok = RouteGate.hold(ctx.state)
    change = change(ctx, "exos")
    assert_receive {RouteGate, :end}, @patience
    assert Task.yield(change, 0) == nil
    :ok = RouteGate.release(ctx.state)
    assert {:ok, %{count: 1, ended: 0}} = Task.await(change, @patience)
    assert RouteGate.hold(ctx.state) == :ok
    :ok = RouteGate.release(ctx.state)
  end

  test "a change goes on when the owner's command is gone", ctx do
    request = request(ctx, &wait/0)
    command = spawn(fn -> RouteGate.change(ctx.state, ctx.uid, "exos") end)
    closed!(ctx)
    ref = Process.monitor(command)
    Process.exit(command, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, @patience
    release(request)
    until(fn -> RouteGate.run(ctx.state, fn -> route(ctx) end) == {:ok, {"exos", 1}} end)
  end

  test "a refused change admits requests again", ctx do
    assert RouteGate.change(ctx.state, ctx.uid + 1, "exos") == {:error, :no_owner_actor}
    assert RouteGate.run(ctx.state, fn -> route(ctx) end) == {:ok, {"direct", 0}}
  end

  test "a failure in a request ends its admission", ctx do
    assert_raise RuntimeError, fn -> RouteGate.run(ctx.state, fn -> raise "failed" end) end
    assert {:ok, _} = RouteGate.change(ctx.state, ctx.uid, "exos")
  end

  for {from, to} <- [{"direct", "exos"}, {"exos", "direct"}] do
    test "a server that stops in a change from #{from} to #{to} has made none", ctx do
      if unquote(from) == "exos", do: {:ok, _} = RouteGate.change(ctx.state, ctx.uid, "exos")
      before = route(ctx)
      request = request(ctx, &wait/0)
      change = change(ctx, unquote(to))
      closed!(ctx)

      restart!(ctx)
      # The owner is not told that nothing changed, and the request is gone.
      assert Task.await(change, @patience) == {:error, :route_change_unknown}
      assert {:exit, _} = Task.yield(request.task, @patience)
      assert RouteGate.run(ctx.state, fn -> route(ctx) end) == {:ok, before}

      assert {:ok, %{ended: 0}} = RouteGate.change(ctx.state, ctx.uid, unquote(to))
      restart!(ctx)
      later = {unquote(to), elem(before, 1) + 1}
      assert RouteGate.run(ctx.state, fn -> route(ctx) end) == {:ok, later}
    end
  end

  test "when the gate fails, the requests that it admitted end too", ctx do
    request = request(ctx, &wait/0)
    change = change(ctx, "exos")
    closed!(ctx)
    [{gate, _}] = Registry.lookup(Store.registry(), {RouteGate, dir(ctx)})
    Process.exit(gate, :kill)

    assert {:exit, :killed} = Task.yield(request.task, @patience)
    assert Task.await(change, @patience) == {:error, :route_change_unknown}
    until(fn -> RouteGate.run(ctx.state, fn -> route(ctx) end) == {:ok, {"direct", 0}} end)
  end

  test "without a running store nothing runs", ctx do
    stop!(ctx)
    assert RouteGate.run(ctx.state, fn -> flunk("ran") end) == :unavailable
    assert RouteGate.hold(ctx.state) == :unavailable
    assert RouteGate.status(ctx.state) == {:error, :store_unavailable}
    assert RouteGate.change(ctx.state, ctx.uid, "exos") == {:error, :store_unavailable}
  end

  # A request that is admitted and has begun.
  defp request(ctx, fun) do
    test = self()

    task =
      Task.Supervisor.async_nolink(tasks(), fn ->
        RouteGate.run(ctx.state, fn ->
          send(test, {:began, self()})
          fun.()
        end)
      end)

    assert_receive {:began, pid}, @patience
    %{task: task, pid: pid}
  end

  defp change(ctx, route) do
    Task.Supervisor.async_nolink(tasks(), fn ->
      RouteGate.change(ctx.state, ctx.uid, route)
    end)
  end

  defp tasks do
    case start_supervised({Task.Supervisor, name: __MODULE__.Tasks}) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
      {:error, {{:already_started, pid}, _}} -> pid
    end
  end

  defp wait, do: receive(do: (:release -> :released))
  defp release(request), do: send(request.pid, :release)

  defp closed!(ctx), do: until(fn -> RouteGate.run(ctx.state, fn -> :open end) == :closed end)

  defp until(check, left \\ 6_000) do
    cond do
      check.() -> :ok
      left == 0 -> flunk("it did not happen")
      true -> Process.sleep(10) && until(check, left - 1)
    end
  end

  defp route(ctx),
    do: Store.run(ctx.state, fn -> {WorkloadRoutes.current(), WorkloadRoutes.count()} end)

  defp dir(ctx), do: Configuration.gateway_dir(ctx.state)

  defp stop!(ctx) do
    for child <- [RouteGate, Store.Expiry, Macus.Repo],
        do: :ok = stop_supervised({child, dir(ctx)})
  end

  defp restart!(ctx) do
    stop!(ctx)
    StoreFixtures.start!(ctx.state, ctx.uid)
  end

  defp times(times) do
    previous = Application.fetch_env(:macus, RouteGate)
    Application.put_env(:macus, RouteGate, times)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:macus, RouteGate, value)
        :error -> Application.delete_env(:macus, RouteGate)
      end
    end)
  end
end
