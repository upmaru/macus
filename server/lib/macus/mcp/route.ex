defmodule Macus.MCP.Route do
  @moduledoc """
  Which path a `/mcp` request takes for Incus operations: Macus's own
  executors (`:direct`) or exOS (`:exos`).

  It is read from the store for every request. Nothing in the server changes
  it yet (`Macus.Store.WorkloadRoutes`), so it is `:direct` on every installed
  Macus.

  `:unknown` means that the store did not say. No Incus operation runs then,
  since after a switch the direct path would go around exOS.
  """

  alias Macus.Store
  alias Macus.Store.WorkloadRoutes

  @type t :: :direct | :exos | :unknown

  @doc "The current route. Without a configured state there is only the direct one."
  @spec current() :: t()
  def current do
    case Macus.Auth.owner() do
      {:ok, state, _uid} ->
        case Store.run(state, &WorkloadRoutes.current/0) do
          "direct" -> :direct
          "exos" -> :exos
          _ -> :unknown
        end

      :error ->
        :direct
    end
  rescue
    _ -> :unknown
  catch
    :exit, _ -> :unknown
  end
end
