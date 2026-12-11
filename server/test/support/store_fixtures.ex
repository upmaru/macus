defmodule Macus.TestSupport.StoreFixtures do
  @moduledoc false
  # Starts the server store of an isolated test state under the test's
  # supervisor, as Macus.Application does for a served state.

  alias Macus.{Configuration, Store}

  @doc """
  Prepares and starts the store for `state` (a `Macus.Configuration` or a
  state directory) and owner `uid` unless one already runs. Returns the store.
  """
  def start!(state, uid, opts \\ []) do
    {:ok, state} = config(state)

    case Store.repo(state) do
      nil ->
        {:ok, store} = Store.prepare(state, uid, Keyword.put_new(opts, :account, "owner"))

        for spec <- Store.child_specs(store) do
          ExUnit.Callbacks.start_supervised!(spec)
        end

        store

      _pid ->
        %Store{state: state, uid: uid, path: Store.path(state), account: "owner"}
    end
  end

  defp config(%Configuration{} = state), do: {:ok, state}
  defp config(path) when is_binary(path), do: Configuration.new(path)
end
