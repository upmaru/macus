defmodule Macus.MCP.CallLimitTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Macus.MCP.CallLimit
  alias Opsmaru.Incus.Operations.Composite

  defp exec(input), do: %{"operation_id" => "incus_instance_exec", "input" => input}

  test "a command gets its own timeout on top of the limit of every other call" do
    assert CallLimit.call_ms() == 30_000
    assert CallLimit.execute(%{"operation_id" => "incus_server_get", "input" => %{}}) == 30_000
    assert CallLimit.execute(%{"steps" => [exec(%{"timeout_seconds" => 300})]}) == 30_000
    assert CallLimit.execute(%{}) == 30_000

    assert CallLimit.execute(exec(%{"timeout_seconds" => 1})) == 31_000
    assert CallLimit.execute(exec(%{"timeout_seconds" => 300})) == 330_000
    assert CallLimit.longest() == 330_000
  end

  test "a missing or refused command timeout counts as the default" do
    for input <-
          [%{}, nil, "x"] ++ for(t <- [0, 301, -5, "60", nil], do: %{"timeout_seconds" => t}) do
      assert CallLimit.execute(exec(input)) == 60_000, inspect(input)
    end
  end

  test "the limits follow the library's bounds, and leave room for its kill grace" do
    {:ok, %{bounds: bounds}} = Composite.fetch("incus_instance_exec")
    assert bounds["default_timeout_seconds"] == 30
    assert bounds["max_timeout_seconds"] == 300
    assert bounds["kill_grace_seconds"] * 1_000 < CallLimit.call_ms()

    connection = CallLimit.connection("incus_instance_exec")
    assert connection[:timeout] == CallLimit.longest()
    assert connection[:stream_timeout] == CallLimit.longest()
    assert CallLimit.connection("incus_server_get") == []
  end

  test "the transport's own limit is longer than any call" do
    assert MacusWeb.MCP.runtime().limits.request_timeout_ms > CallLimit.longest()
  end

  test "a call at its limit is killed and leaves its caller running" do
    test = self()

    assert :timeout =
             CallLimit.run(50, fn ->
               send(test, {:running, self()})
               Process.sleep(:infinity)
             end)

    assert_received {:running, pid}
    refute Process.alive?(pid)
    assert CallLimit.run(5_000, fn -> :answer end) == {:ok, :answer}
    assert Process.info(self(), :message_queue_len) == {:message_queue_len, 0}
  end

  test "a failure is raised without its reason, which may quote call input" do
    log =
      capture_log(fn ->
        assert_raise RuntimeError, "the tool call failed", fn ->
          CallLimit.run(5_000, fn -> raise "secret input" end)
        end
      end)

    refute log =~ "secret input"
  end
end
