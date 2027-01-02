defmodule Macus.TestSupport.StoreFixtures do
  @moduledoc false
  # Starts the server store of an isolated test state under the test's
  # supervisor, as Macus.Application does for a served state.

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Access.{Grants, Member, Members, Project, Projects}
  alias Macus.Store.{Actor, Governed}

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
    {:ok, _} = Store.run(state, fn -> Projects.set(uid, names) end)
    :ok
  end

  @doc """
  Finishes the opening of the project `id`, as if each step had succeeded. Runs in the
  caller's `Macus.Store.run/2` and returns what the last step does.
  """
  def opened(id) do
    with {:ok, _} <- Projects.made(id), {:ok, _} <- Projects.covered(id), do: Projects.opened(id)
  end

  @doc """
  The owner gives the agent `name`, which is connected already, each open project
  of `names` that it does not have. By default these are all.
  """
  def access!(state, uid, name, names \\ nil) do
    :ok =
      Store.run(state, fn ->
        for project <- others("agent:" <> name, names),
            do:
              {:ok, _} =
                Projects.admit(uid, {project.id, project.revision}, "agent:" <> name)

        :ok
      end)
  end

  @doc """
  As if the agent `name` had been connected before and got these projects then, also
  if it has no client now. For tests in which an agreement or the reads start with
  projects.
  """
  def had!(state, uid, name, names \\ nil) do
    {:ok, :ok} =
      Store.run(state, fn ->
        Repo.transaction(fn ->
          owner = Actor.owner(uid)

          for %{id: id} <- others("agent:" <> name, names) do
            access =
              Repo.insert!(%Member{principal: "agent:" <> name, agent_project_id: id})

            {:ok, _} = Governed.created(access, owner, "give")
          end

          Grants.refresh!(owner, DateTime.utc_now())
        end)
      end)

    :ok
  end

  defp others(principal, names) do
    has = Members.projects(principal)

    for %{current_state: "active", name: name} = project <- Repo.all(Project),
        name not in has and (names == nil or name in names),
        do: project
  end

  @doc "As if exOS had confirmed that it has nothing any more of what agents lost."
  def withdrawn!(state) do
    {:ok, _} =
      Store.run(state, fn ->
        Repo.transaction(fn ->
          for %{current_state: "withdrawing"} = grant <- Grants.open(),
              do: Grants.move!(grant, Actor.system(), "confirm")
        end)
      end)

    :ok
  end

  @doc """
  As if exOS had confirmed that the agent `name` may ask for changes, in each open
  project.
  """
  def agreed!(state, uid, name) do
    had!(state, uid, name)

    {:ok, :ok} =
      Store.run(state, fn ->
        Repo.transaction(fn ->
          {:ok, _} = Grants.agree!(uid, "agent:" <> name)

          for %{current_state: "requested"} = grant <- Grants.open(),
              do: Grants.move!(grant, Actor.system(), "activate")

          :ok
        end)
      end)

    :ok
  end

  defp config(%Configuration{} = state), do: {:ok, state}
  defp config(path) when is_binary(path), do: Configuration.new(path)
end
