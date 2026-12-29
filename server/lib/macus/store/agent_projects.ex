defmodule Macus.Store.AgentProjects do
  @moduledoc """
  The Incus projects that agents may use through exOS. The owner names them
  before the first switch, and every agent's grants cover only those.

  While agents use exOS, the owner can only close projects, also the last one.
  Opening one would let an agent reach more than the owner agreed to.

  Closing one is recorded here at once. From then on Macus signs nothing for an
  agent whose grants at exOS still have the project
  (`Macus.Store.AgentGrants`), and the next list for the VM leaves it out
  (`Macus.Store.ExOSAccess`). `Macus.ExOS.Closing` says who has confirmed it.

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`.
  """

  import Ecto.Query

  alias Macus.Repo
  alias Macus.Store.{Actor, AgentGrants, AgentProject, Governed, WorkloadRoutes}

  # As exOS's policy accepts them. It has no wildcards.
  @name ~r/\A[A-Za-z0-9_][A-Za-z0-9._-]{0,254}\z/
  @most 16

  @doc "The named projects, sorted."
  @spec list() :: [String.t()]
  def list, do: active() |> Enum.map(& &1.name) |> Enum.sort()

  @doc """
  Makes `names` the agent projects, as the owner of `uid`, and closes every
  other one. An empty list closes all. Returns them as `list/0` does.

  In the same transaction, each agent's grant at exOS that has no project left
  starts to be withdrawn. `{:error, :projects_in_use}` changes nothing: `names`
  has a new one, and agents use exOS.
  """
  @spec set(non_neg_integer(), term()) :: {:ok, [String.t()]} | {:error, term()}
  def set(uid, names) do
    with :ok <- valid(names) do
      Repo.transaction(fn ->
        before = active()
        new = names -- Enum.map(before, & &1.name)

        with %Actor{} = owner <- Actor.owner(uid) || {:error, :no_owner_actor},
             true <-
               (new == [] or WorkloadRoutes.current() == "direct") || {:error, :projects_in_use},
             :ok <- each(before, &(&1.name in names or remove(&1, owner))),
             :ok <- each(new, &name(&1, owner)) do
          AgentGrants.refresh!(owner, DateTime.utc_now())
          list()
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end
  end

  defp valid(names) do
    if is_list(names) and length(names) <= @most and Enum.uniq(names) == names and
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
