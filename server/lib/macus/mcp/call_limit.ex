defmodule Macus.MCP.CallLimit do
  @moduledoc """
  How long a `/mcp` tool call may take.

  A call gets 30 seconds. One that runs a command (`incus_instance_exec`)
  gets the command's own timeout as well: the 30 seconds then cover starting
  the command, the library's grace for killing it at its timeout, and the
  answer. The default and longest command timeouts are the operation's own
  bounds in the locked `opsmaru_incus`.

  `run/2` enforces the limit for one call. The transport has one limit for
  every tool, so `MacusWeb.MCP` sets that just above `longest/0`.
  `connection/1` gives a command's Incus connection the time it needs
  (`Macus.MCP.IncusHost`).

  `config :macus, Macus.MCP.CallLimit, call_ms: ms` replaces the 30 seconds,
  so that tests stay quick.
  """

  alias Opsmaru.Incus.Operations.Composite

  @call_ms 30_000

  # Operations that take `timeout_seconds`, with its default and maximum.
  @commands for %{bounds: %{"max_timeout_seconds" => longest} = bounds} = descriptor <-
                  Composite.all(),
                into: %{},
                do: {descriptor.name, {bounds["default_timeout_seconds"], longest}}

  @longest_command_ms 1_000 *
                        (@commands |> Map.values() |> Enum.map(&elem(&1, 1)) |> Enum.max())

  @doc "The limit of an `execute` call with these arguments, in milliseconds."
  @spec execute(map()) :: pos_integer()
  def execute(%{"operation_id" => operation} = arguments) when is_map_key(@commands, operation) do
    {default, longest} = @commands[operation]

    # The operation refuses any other value before it starts a command.
    seconds =
      case arguments["input"] do
        %{"timeout_seconds" => seconds} when is_integer(seconds) and seconds in 1..longest//1 ->
          seconds

        _ ->
          default
      end

    call_ms() + seconds * 1_000
  end

  def execute(_arguments), do: call_ms()

  @doc "The limit of any other tool call, in milliseconds."
  @spec call_ms() :: pos_integer()
  def call_ms,
    do: Application.get_env(:macus, __MODULE__, []) |> Keyword.get(:call_ms, @call_ms)

  @doc "The longest limit any call can have, in milliseconds."
  @spec longest() :: pos_integer()
  def longest, do: @call_ms + @longest_command_ms

  @doc """
  Connection options for an operation. The library ends a command at the
  connection's `stream_timeout`, and one that prints nothing at its
  `timeout`, so a command's connection allows both the longest command. The
  call's own limit still ends it.
  """
  @spec connection(String.t()) :: keyword()
  def connection(operation) when is_map_key(@commands, operation),
    do: [timeout: longest(), stream_timeout: longest()]

  def connection(_operation), do: []

  @doc """
  Runs `fun` for at most `limit` milliseconds. At the limit its process is
  killed, which closes the Incus connections it owns, and `:timeout` is
  returned; nothing is retried. The process is linked to the caller, so a
  call whose client left or whose token was revoked ends with it.
  """
  @spec run(pos_integer(), (-> result)) :: {:ok, result} | :timeout when result: term()
  def run(limit, fun) do
    # A failure is reported without its reason, which may quote call input.
    task =
      Task.async(fn ->
        try do
          {:ok, fun.()}
        catch
          _kind, _reason -> :failed
        end
      end)

    case Task.yield(task, limit) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, result}} -> {:ok, result}
      nil -> :timeout
      _ -> raise "the tool call failed"
    end
  end
end
