defmodule Macus.Live.Observers do
  @moduledoc """
  The running observers: a `DynamicSupervisor` of `Macus.Live.Observer`
  processes, which are temporary, and a unique `Registry` naming each by
  its source and key, so one source key has at most one observer.
  """

  @supervisor __MODULE__.Supervisor
  @registry __MODULE__.Registry

  @doc false
  def child_specs do
    [
      {Registry, keys: :unique, name: @registry},
      {DynamicSupervisor, name: @supervisor, strategy: :one_for_one}
    ]
  end

  @doc false
  def via(source, key), do: {:via, Registry, {@registry, {source, key}}}

  @doc "The observer of `key` from `source`, or `nil`."
  @spec whereis(module(), term()) :: pid() | nil
  def whereis(source, key) do
    case Registry.lookup(@registry, {source, key}) do
      [{pid, _}] -> pid
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  The observer of `key`, started if none runs. With `limit: n` in `opts`, a
  new observer starts only while fewer than `n` of `source`'s run, and
  `{:error, :limit}` is returned otherwise; the count and the start are
  made under one lock, so concurrent callers cannot exceed it.
  """
  @spec ensure(module(), term(), keyword()) :: {:ok, pid()} | {:error, term()}
  def ensure(source, key, opts) do
    case {running(source, key), Keyword.get(opts, :limit)} do
      {pid, _} when is_pid(pid) ->
        {:ok, pid}

      {nil, nil} ->
        start(source, key, opts)

      {nil, limit} ->
        :global.trans(
          {{__MODULE__, source}, self()},
          fn -> limited(source, key, opts, limit) end,
          [
            node()
          ]
        )
    end
  end

  defp limited(source, key, opts, limit) do
    cond do
      pid = running(source, key) -> {:ok, pid}
      count(source) < limit -> start(source, key, opts)
      true -> {:error, :limit}
    end
  end

  # The registry drops an observer's name only after it has seen the exit,
  # so a dead observer can still be found. Starting one then replaces it.
  defp running(source, key) do
    case whereis(source, key) do
      pid when is_pid(pid) -> if Process.alive?(pid), do: pid
      nil -> nil
    end
  end

  @doc "The number of running observers of `source`."
  @spec count(module()) :: non_neg_integer()
  def count(source) do
    @registry
    |> Registry.select([{{{source, :_}, :"$1", :_}, [], [:"$1"]}])
    |> Enum.count(&Process.alive?/1)
  rescue
    ArgumentError -> 0
  end

  defp start(source, key, opts) do
    case DynamicSupervisor.start_child(@supervisor, {Macus.Live.Observer, {source, key, opts}}) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  @doc "The number of running observers."
  @spec count() :: non_neg_integer()
  def count, do: DynamicSupervisor.count_children(@supervisor).active
end
