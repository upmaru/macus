defmodule Macus.Access.Projects do
  @moduledoc """
  The Incus projects for agents (`Macus.Access.Project`). An open project is
  no access yet: each agent has only those that the owner gave to it
  (`Macus.Access.Members`).

  There are two kinds. The owner names projects of their own with `set/2`, and
  before the first switch only those. While agents use exOS, that can only close
  them, also the last one. Macus makes the others for the address that an
  agent asked for or that the owner gave (`open/4`). `set/2` leaves those alone.

  Closing one is recorded here at once. From then on Macus signs nothing for an
  agent whose grants at exOS still have the project
  (`Macus.Access.Grants`), and the next list for the VM leaves it out
  (`Macus.Store.ExOSAccess`). `Macus.Access.Closing` says who has confirmed it.

  A change of one project takes its `t:seen/0`, the number and the revision that
  the owner saw. If the project has another revision by now, it changes nothing
  and is `{:error, :changed}`.

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`. Those with a `!` run inside the caller's transaction.
  """

  import Ecto.Query

  alias Macus.Access.{Grants, Members, Project, Requests, Source}
  alias Macus.Repo
  alias Macus.Store.{Actor, Event, Governed, WorkloadRoutes}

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
  `Macus.Incus.Project.Name.choose/3`. It is nil for a project of the owner.
  """
  @spec given() :: %{String.t() => Source.t() | nil}
  def given, do: Map.new(Repo.all(Project), &{&1.name, address(&1)})

  @doc "The project of `address`, also a closed one, or nil."
  @spec of(Source.t()) :: Project.t() | nil
  def of(%Source{address: address, agent: agent}) do
    Repo.one(
      from p in Project,
        where: p.address == ^address and fragment("? IS ?", p.folder_of, ^agent)
    )
  end

  @doc "The project called `name` that is not closed, or nil. Only one can have the name."
  @spec named(String.t()) :: Project.t() | nil
  def named(name),
    do: Repo.one(from p in Project, where: p.name == ^name and p.current_state != "removed")

  defp address(%{address: nil}), do: nil

  defp address(%{address: address, folder_of: nil}),
    do: %Source{kind: :repository, address: address}

  defp address(%{address: address, folder_of: agent}),
    do: %Source{kind: :folder, address: address, agent: agent}

  @doc """
  Makes `names` the agent projects that the owner of `uid` made themselves, and
  closes every other one of theirs. An empty list closes all of these. A project
  that Macus made stays open. Returns all open ones as `list/0` does.

  In the same transaction, the access of each agent to a closed project ends, and
  its grant at exOS that has no project left starts to be withdrawn. These change
  nothing:

    * `{:error, :projects_in_use}`: `names` has a new one, and agents use exOS.
    * `{:error, :name_taken}`: Macus gave one of the names to a project that it
      made, open or not.
  """
  @spec set(non_neg_integer(), term()) :: {:ok, [String.t()]} | {:error, term()}
  def set(uid, names) do
    with :ok <- valid(names) do
      change(uid, fn owner ->
        before = own()
        new = names -- Enum.map(before, & &1.name)

        with false <- taken?(new) && {:error, :name_taken},
             true <-
               (new == [] or WorkloadRoutes.current() == "direct") || {:error, :projects_in_use},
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
    Repo.exists?(from p in Project, where: p.name in ^names and not is_nil(p.address))
  end

  defp active, do: Repo.all(from p in Project, where: p.current_state == "active")
  defp own, do: Enum.filter(active(), &is_nil(&1.address))

  defp count,
    do: Repo.aggregate(from(p in Project, where: p.current_state != "removed"), :count)

  defp name(name, owner) do
    with {:ok, project} <- Repo.insert(%Project{name: name}),
         do: Governed.created(project, owner, "name")
  end

  @doc """
  Records that the owner of `uid` opens the project of `address` to the agent
  `principal`. `name` is what the owner was told
  (`Macus.Incus.Project.Name.choose/3`). Macus still has to make it
  (`opened/1`). A closed one of this address keeps its number and its name.

  It is `{:error, :changed}` if the address has an open project or another name,
  or if the name is not free any more.
  """
  @spec open(non_neg_integer(), Source.t(), String.t(), String.t()) ::
          {:ok, Project.t()} | {:error, term()}
  def open(uid, address, name, principal),
    do: change(uid, &open!(address, name, principal, &1))

  @doc false
  @spec open!(Source.t(), String.t(), String.t(), Actor.t()) ::
          {:ok, Project.t()} | {:error, term()}
  def open!(address, name, principal, owner) do
    with true <- count() < @most || {:error, :too_many_projects},
         {:ok, project} <- opening(of(address), address, name, owner),
         {:ok, _access} <- Members.give(project, principal, owner) do
      Requests.follow!(project)
      {:ok, project}
    end
  end

  defp opening(nil, address, name, owner) do
    with true <- (is_binary(name) and Regex.match?(@name, name)) || {:error, :invalid_projects},
         # Of the owner, or for another address. Host names do not tell capital letters apart.
         taken = Enum.map(Map.keys(given()), &String.downcase/1),
         false <- String.downcase(name) in taken && {:error, :changed} do
      project =
        Repo.insert!(%Project{
          name: name,
          address: address.address,
          folder_of: address.agent,
          current_state: "opening"
        })

      {:ok, _event} = Governed.created(project, owner, "open")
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
  @spec opened(pos_integer()) :: {:ok, Project.t()} | {:error, term()}
  def opened(id) do
    transaction(Actor.system(), fn system ->
      with %Project{} = project <- Repo.get(Project, id) || {:error, :not_found},
           do: Governed.transition(project, system, "activate")
    end)
  end

  @doc """
  The projects whose opening was cancelled and that nobody opened again. Incus can
  still have what Macus made for them (`Macus.Incus.Project.unmake/2`). One that
  the owner closed after it was open is not there: what is in it stays.
  """
  @spec cancelled() :: [Project.t()]
  def cancelled do
    last = from e in Event.of(Project), group_by: e.record_id, select: max(e.id)

    Repo.all(
      from p in Project,
        join: e in Event,
        on: e.record_id == p.id,
        where: e.id in subquery(last) and e.name == "cancel",
        order_by: p.id
    )
  end

  @doc "Closes the project for all agents, or cancels its opening. Nothing in it is changed."
  @spec close(non_neg_integer(), seen()) :: {:ok, Project.t()} | {:error, term()}
  def close(uid, seen), do: change(uid, seen, &close!/2)

  defp close!(project, owner) do
    event = if project.current_state == "opening", do: "cancel", else: "remove"

    with {:ok, project} <- counted(project, owner, event) do
      Members.end_all!(project, owner)
      Requests.follow!(project)
      {:ok, project}
    end
  end

  @doc "Gives the open project that Macus made another address. Its name stays."
  @spec move(non_neg_integer(), seen(), Source.t()) ::
          {:ok, Project.t()} | {:error, term()}
  def move(uid, seen, address) do
    change(uid, seen, fn project, owner ->
      fields = %{address: address.address, folder_of: address.agent}

      with true <- project.address != nil || {:error, :no_address},
           nil <- of(address),
           {:ok, moved} <- counted(project, owner, "move", fields) do
        Requests.follow!(moved)
        {:ok, moved}
      else
        %Project{} -> {:error, :address_taken}
        error -> error
      end
    end)
  end

  @doc """
  Lets the agent `principal` into the project. It needs an agent client.
  `{:error, :access_ending}`: exOS has not confirmed yet that an earlier access of
  this agent to a project of this name ended.
  """
  @spec admit(non_neg_integer(), seen(), String.t()) :: {:ok, Project.t()} | {:error, term()}
  def admit(uid, seen, principal), do: change(uid, seen, &admit!(&1, principal, &2))

  @doc false
  @spec admit!(Project.t(), String.t(), Actor.t()) ::
          {:ok, Project.t()} | {:error, term()}
  def admit!(project, principal, owner) do
    with {:ok, _access} <- Members.give(project, principal, owner),
         do: {:ok, count!(project)}
  end

  @doc "Takes the agent `principal` out of the project."
  @spec dismiss(non_neg_integer(), seen(), String.t()) ::
          {:ok, Project.t()} | {:error, term()}
  def dismiss(uid, seen, principal) do
    change(uid, seen, fn project, owner ->
      with :ok <- Members.end_one!(project, principal, owner),
           do: {:ok, count!(project)}
    end)
  end

  @doc "Takes `principal`, whose agent client the owner removed, out of all its projects."
  @spec leave_all!(String.t(), Actor.t()) :: :ok
  def leave_all!(principal, owner) do
    for project <- Members.of(principal) do
      :ok = Members.end_one!(project, principal, owner)
      count!(project)
    end

    :ok
  end

  # An agent came or went.
  defp count!(project) do
    project = Repo.update!(Ecto.Changeset.change(project, revision: project.revision + 1))
    Requests.follow!(project)
    project
  end

  defp counted(project, owner, event, fields \\ %{}),
    do:
      Governed.transition(project, owner, event, Map.put(fields, :revision, project.revision + 1))

  defp change(uid, {id, revision}, fun) do
    change(uid, fn owner ->
      case Repo.get(Project, id) do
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
          Grants.refresh!(actor, DateTime.utc_now())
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
