defmodule Macus.Store.AgentProjects do
  @moduledoc """
  The Incus projects that agents may use through exOS. The owner names them
  before the first switch, and every agent's grants cover only those.

  They can change only while agents use the direct route. Grants that are in
  force would otherwise cover other projects than the owner agreed to.

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`.
  """

  import Ecto.Query

  alias Macus.Repo
  alias Macus.Store.{Actor, AgentProject, Governed, WorkloadRoutes}

  # As exOS's policy accepts them. It has no wildcards.
  @name ~r/\A[A-Za-z0-9_][A-Za-z0-9._-]{0,254}\z/
  @most 16

  @doc "The named projects, sorted."
  @spec list() :: [String.t()]
  def list, do: active() |> Enum.map(& &1.name) |> Enum.sort()

  @doc "Makes `names` the agent projects, as the owner of `uid`. Returns them as `list/0` does."
  @spec set(non_neg_integer(), term()) :: {:ok, [String.t()]} | {:error, term()}
  def set(uid, names) do
    with :ok <- valid(names) do
      Repo.transaction(fn ->
        with %Actor{} = owner <- Actor.owner(uid) || {:error, :no_owner_actor},
             "direct" <- WorkloadRoutes.current(),
             before = active(),
             :ok <- each(before, &(&1.name in names or remove(&1, owner))),
             :ok <- each(names -- Enum.map(before, & &1.name), &name(&1, owner)) do
          list()
        else
          "exos" -> Repo.rollback(:projects_in_use)
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end
  end

  defp valid(names) do
    if is_list(names) and length(names) in 1..@most and Enum.uniq(names) == names and
         Enum.all?(names, &(is_binary(&1) and Regex.match?(@name, &1))),
       do: :ok,
       else: {:error, :invalid_projects}
  end

  defp active, do: Repo.all(from p in AgentProject, where: p.current_state == "active")

  defp name(name, owner) do
    with {:ok, project} <- Repo.insert(%AgentProject{name: name}),
         do: Governed.created(AgentProject.Event, project, owner, "name")
  end

  defp remove(project, owner), do: Governed.transition(project, owner, "remove")

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        {:error, reason} -> {:halt, {:error, reason}}
        _ -> {:cont, :ok}
      end
    end)
  end
end
