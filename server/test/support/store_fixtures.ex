defmodule Macus.TestSupport.StoreFixtures do
  @moduledoc false
  # Starts the server store of an isolated test state under the test's
  # supervisor, as Macus.Application does for a served state.

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Store.{Actor, AgentGrants, AgentProjects}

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

  @doc "Names the projects of agents, which a switch to exOS needs."
  def projects!(state, uid, names \\ ["agents"]) do
    {:ok, _} = Store.run(state, fn -> AgentProjects.set(uid, names) end)
    :ok
  end

  @doc "As if exOS had confirmed that it has nothing any more of what agents lost."
  def withdrawn!(state) do
    {:ok, _} =
      Store.run(state, fn ->
        Repo.transaction(fn ->
          for %{current_state: "withdrawing"} = grant <- AgentGrants.open(),
              do: AgentGrants.move!(grant, Actor.system(), "confirm")
        end)
      end)

    :ok
  end

  @doc "As if exOS had confirmed that the agent `name` may ask for changes."
  def agreed!(state, uid, name) do
    {:ok, :ok} =
      Store.run(state, fn ->
        Repo.transaction(fn ->
          {:ok, _} = AgentGrants.agree!(uid, "agent:" <> name)

          for %{current_state: "requested"} = grant <- AgentGrants.open(),
              do: AgentGrants.move!(grant, Actor.system(), "activate")

          :ok
        end)
      end)

    :ok
  end

  defp config(%Configuration{} = state), do: {:ok, state}
  defp config(path) when is_binary(path), do: Configuration.new(path)
end
