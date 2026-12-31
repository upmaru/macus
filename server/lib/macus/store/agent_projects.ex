defmodule Macus.Store.AgentProjects do
  @moduledoc """
  The Incus projects for agents (`Macus.Store.AgentProject`). An open project is
  no access yet: each agent has only those that the owner gave to it
  (`Macus.Store.ProjectAccesses`).

  There are two kinds. The owner names projects of their own with `set/2`, and
  before the first switch only those. While agents use exOS, that can only close
  projects, also the last one. Macus makes the others for the address that an
  agent asked for or that the owner gave (`open/4`).

  Closing one is recorded here at once. From then on Macus signs nothing for an
  agent whose grants at exOS still have the project
  (`Macus.Store.AgentGrants`), and the next list for the VM leaves it out
  (`Macus.Store.ExOSAccess`). `Macus.ExOS.Closing` says who has confirmed it.

  A change of one project takes its `t:seen/0`, the number and the revision that
  the owner saw. If the project has another revision by now, it changes nothing
  and is `{:error, :changed}`.

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`. Those with a `!` run inside the caller's transaction.
  """

  import Ecto.Query

  alias Macus.ExOS.RepoAddress
  alias Macus.Repo

  alias Macus.Store.{
    Actor,
    AgentGrants,
    AgentProject,
    Governed,
    ProjectAccesses,
    ProjectRequests,
    WorkloadRoutes
  }

  # As exOS's policy accepts them. It has no wildcards.
  @name ~r/\A[A-Za-z0-9_][A-Za-z0-9._-]{0,254}\z/
  # The list for the certificate of exOS takes no more.
  @most 64

  @typedoc "The number and the revision of a project."
  @type seen :: {pos_integer(), pos_integer()}

  @doc "The names of the open projects, sorted. One that Macus still has to make is not open."
  @spec list() :: [String.t()]
  def list, do: active() |> Enum.map(& &1.name) |> Enum.sort()

  @doc """
  Every name that was ever given, with its address, for
  `Macus.ExOS.ProjectName.choose/3`. It is nil for a project of the owner.
  """
  @spec given() :: %{String.t() => RepoAddress.t() | nil}
  def given, do: Map.new(Repo.all(AgentProject), &{&1.name, address(&1)})

  @doc "The project of `address`, also a closed one, or nil."
  @spec of(RepoAddress.t()) :: AgentProject.t() | nil
  def of(%RepoAddress{address: address, agent: agent}) do
    Repo.one(
      from p in AgentProject,
        where: p.address == ^address and fragment("? IS ?", p.folder_of, ^agent)
    )
  end

  defp address(%{address: nil}), do: nil

  defp address(%{address: address, folder_of: nil}),
    do: %RepoAddress{kind: :repository, address: address}

  defp address(%{address: address, folder_of: agent}),
    do: %RepoAddress{kind: :folder, address: address, agent: agent}

  @doc """
  Makes `names` the agent projects, as the owner of `uid`, and closes every
  other one. An empty list closes all. Returns them as `list/0` does.

  In the same transaction, the access of each agent to a closed project ends, and
  its grant at exOS that has no project left starts to be withdrawn. These change
  nothing:

    * `{:error, :projects_in_use}`: `names` has a new one, and agents use exOS.
    * `{:error, :name_taken}`: Macus gave one of the names to a project that it
      made and that is not open.
  """
  @spec set(non_neg_integer(), term()) :: {:ok, [String.t()]} | {:error, term()}
  def set(uid, names) do
    with :ok <- valid(names) do
      change(uid, fn owner ->
        before = active()
        new = names -- Enum.map(before, & &1.name)

        with true <-
               (new == [] or WorkloadRoutes.current() == "direct") || {:error, :projects_in_use},
             false <- taken?(new) && {:error, :name_taken},
             :ok <- each(before, &(&1.name in names or close!(&1, owner))),
             :ok <- each(new, &name(&1, owner)),
             true <- count() <= @most || {:error, :too_many_projects},
             do: {:ok, list()}
      end)
    end
  end

  defp valid(names) do
    if is_list(names) and length(names) <= @most and Enum.uniq(names) == names and
         Enum.all?(names, &(is_binary(&1) and Regex.match?(@name, &1))),
       do: :ok,
       else: {:error, :invalid_projects}
  end

  defp taken?(names) do
    Repo.exists?(from p in AgentProject, where: p.name in ^names and not is_nil(p.address))
  end

  defp active, do: Repo.all(from p in AgentProject, where: p.current_state == "active")

  defp count,
    do: Repo.aggregate(from(p in AgentProject, where: p.current_state != "removed"), :count)

  defp name(name, owner) do
    with {:ok, project} <- Repo.insert(%AgentProject{name: name}),
         do: Governed.created(AgentProject.Event, project, owner, "name")
  end

  @doc """
  Records that the owner of `uid` opens the project of `address` to the agent
  `principal`. `name` is what the owner was told
  (`Macus.ExOS.ProjectName.choose/3`). Macus still has to make it (`opened/1`).
  A closed one of this address keeps its number and its name.

  It is `{:error, :changed}` if the address has an open project or another name,
  or if the name is not free any more.
  """
  @spec open(non_neg_integer(), RepoAddress.t(), String.t(), String.t()) ::
          {:ok, AgentProject.t()} | {:error, term()}
  def open(uid, address, name, principal),
    do: change(uid, &open!(address, name, principal, &1))

  @doc false
  @spec open!(RepoAddress.t(), String.t(), String.t(), Actor.t()) ::
          {:ok, AgentProject.t()} | {:error, term()}
  def open!(address, name, principal, owner) do
    with true <- count() < @most || {:error, :too_many_projects},
         {:ok, project} <- opening(of(address), address, name, owner),
         {:ok, _access} <- ProjectAccesses.give(project, principal, owner) do
      ProjectRequests.follow!(project)
      {:ok, project}
    end
  end

  defp opening(nil, address, name, owner) do
    with true <- (is_binary(name) and Regex.match?(@name, name)) || {:error, :invalid_projects},
         # Of the owner, or for another address. Host names do not tell capital letters apart.
         taken = Enum.map(Map.keys(given()), &String.downcase/1),
         false <- String.downcase(name) in taken && {:error, :changed} do
      project =
        Repo.insert!(%AgentProject{
          name: name,
          address: address.address,
          folder_of: address.agent,
          current_state: "opening"
        })

      {:ok, _event} = Governed.created(AgentProject.Event, project, owner, "open")
      {:ok, project}
    end
  end

  defp opening(%{current_state: "removed", name: name} = project, _address, name, owner),
    do: counted(project, owner, "open")

  defp opening(_project, _address, _name, _owner), do: {:error, :changed}

  @doc """
  Records that Macus made the project of the number `id`, so its agents can use
  it. That is no change for the owner, so its revision stays.
  """
  @spec opened(pos_integer()) :: {:ok, AgentProject.t()} | {:error, term()}
  def opened(id) do
    transaction(Actor.system(), fn system ->
      with %AgentProject{} = project <- Repo.get(AgentProject, id) || {:error, :not_found},
           do: Governed.transition(project, system, "activate")
    end)
  end

  @doc """
  The projects whose opening was cancelled and that nobody opened again. Incus can
  still have what Macus made for them (`Macus.ExOS.IncusProject.unmake/2`). One that
  the owner closed after it was open is not there: what is in it stays.
  """
  @spec cancelled() :: [AgentProject.t()]
  def cancelled do
    last = from e in AgentProject.Event, group_by: e.agent_project_id, select: max(e.id)

    Repo.all(
      from p in AgentProject,
        join: e in AgentProject.Event,
        on: e.agent_project_id == p.id,
        where: e.id in subquery(last) and e.name == "cancel",
        order_by: p.id
    )
  end

  @doc "Closes the project for all agents, or cancels its opening. Nothing in it is changed."
  @spec close(non_neg_integer(), seen()) :: {:ok, AgentProject.t()} | {:error, term()}
  def close(uid, seen), do: change(uid, seen, &close!/2)

  defp close!(project, owner) do
    event = if project.current_state == "opening", do: "cancel", else: "remove"

    with {:ok, project} <- counted(project, owner, event) do
      ProjectAccesses.end_all!(project, owner)
      ProjectRequests.follow!(project)
      {:ok, project}
    end
  end

  @doc "Gives the open project that Macus made another address. Its name stays."
  @spec move(non_neg_integer(), seen(), RepoAddress.t()) ::
          {:ok, AgentProject.t()} | {:error, term()}
  def move(uid, seen, address) do
    change(uid, seen, fn project, owner ->
      fields = %{address: address.address, folder_of: address.agent}

      with true <- project.address != nil || {:error, :no_address},
           nil <- of(address),
           {:ok, moved} <- counted(project, owner, "move", fields) do
        ProjectRequests.follow!(moved)
        {:ok, moved}
      else
        %AgentProject{} -> {:error, :address_taken}
        error -> error
      end
    end)
  end

  @doc """
  Lets the agent `principal` into the project. It needs an agent client.
  `{:error, :access_ending}`: exOS has not confirmed yet that an earlier access of
  this agent to a project of this name ended.
  """
  @spec admit(non_neg_integer(), seen(), String.t()) :: {:ok, AgentProject.t()} | {:error, term()}
  def admit(uid, seen, principal), do: change(uid, seen, &admit!(&1, principal, &2))

  @doc false
  @spec admit!(AgentProject.t(), String.t(), Actor.t()) ::
          {:ok, AgentProject.t()} | {:error, term()}
  def admit!(project, principal, owner) do
    with {:ok, _access} <- ProjectAccesses.give(project, principal, owner),
         do: {:ok, count!(project)}
  end

  @doc "Takes the agent `principal` out of the project."
  @spec dismiss(non_neg_integer(), seen(), String.t()) ::
          {:ok, AgentProject.t()} | {:error, term()}
  def dismiss(uid, seen, principal) do
    change(uid, seen, fn project, owner ->
      with :ok <- ProjectAccesses.end_one!(project, principal, owner),
           do: {:ok, count!(project)}
    end)
  end

  @doc "Takes `principal`, whose agent client the owner removed, out of all its projects."
  @spec leave_all!(String.t(), Actor.t()) :: :ok
  def leave_all!(principal, owner) do
    for project <- ProjectAccesses.of(principal) do
      :ok = ProjectAccesses.end_one!(project, principal, owner)
      count!(project)
    end

    :ok
  end

  # An agent came or went.
  defp count!(project) do
    project = Repo.update!(Ecto.Changeset.change(project, revision: project.revision + 1))
    ProjectRequests.follow!(project)
    project
  end

  defp counted(project, owner, event, fields \\ %{}),
    do:
      Governed.transition(project, owner, event, Map.put(fields, :revision, project.revision + 1))

  defp change(uid, {id, revision}, fun) do
    change(uid, fn owner ->
      case Repo.get(AgentProject, id) do
        nil -> {:error, :not_found}
        %{revision: ^revision, current_state: state} = p when state != "removed" -> fun.(p, owner)
        _ -> {:error, :changed}
      end
    end)
  end

  defp change(uid, fun), do: transaction(Actor.owner(uid), fun)

  # What an agent lost or got is in its grants in the same transaction.
  defp transaction(nil, _fun), do: {:error, :no_owner_actor}

  defp transaction(actor, fun) do
    Repo.transaction(fn ->
      case fun.(actor) do
        {:ok, result} ->
          AgentGrants.refresh!(actor, DateTime.utc_now())
          result

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        {:error, reason} -> {:halt, {:error, reason}}
        _ -> {:cont, :ok}
      end
    end)
  end
end
