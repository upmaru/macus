defmodule Macus.Docker.Mutations do
  @moduledoc false

  alias Opsmaru.Containers.Docker.Route

  @version ~r/\A\/v\d+\.\d+(?=\/)/
  @name_writes [
    "/containers/create",
    "/containers/{name:.*}/rename",
    "/networks/create",
    "/volumes/create"
  ]

  def route?("POST", path) do
    decoded = path |> then(&Regex.replace(@version, &1, "")) |> URI.decode()

    case Route.match("POST", decoded) do
      %{"path" => route} -> route in @name_writes
      _ -> false
    end
  rescue
    ArgumentError -> false
  end

  def route?(_, _), do: false

  # Each embedded server owns one Docker target. The local global server
  # releases the lock even when Cowboy kills a request during a relay. The
  # Plug still runs in the calling request process that owns its adapter.
  def run(timeout, fun) do
    lock = {{__MODULE__, :engine}, self()}
    deadline = System.monotonic_time(:millisecond) + timeout
    take(lock, deadline, fun)
  end

  defp take(lock, deadline, fun) do
    remaining = deadline - System.monotonic_time(:millisecond)

    cond do
      remaining <= 0 ->
        :busy

      :global.set_lock(lock, [node()], 0) ->
        try do
          case deadline - System.monotonic_time(:millisecond) do
            left when left > 0 -> {:ok, fun.(left)}
            _ -> :busy
          end
        after
          :global.del_lock(lock, [node()])
        end

      true ->
        Process.sleep(min(remaining, 25))
        take(lock, deadline, fun)
    end
  end
end
