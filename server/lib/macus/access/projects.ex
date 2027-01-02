defmodule Macus.Access.Projects do
  @moduledoc """
  The Incus projects for agents (`Macus.Access.Project`). An open project is
  no access yet: each agent has only those that the owner gave to it
  (`Macus.Access.Members`).

  There are two kinds. The owner names projects of their own with `set/2`, and
  before the first switch only those. While agents use exOS, that can only close
  them, also the last one. Macus makes the others for the address that an
  agent asked for or that the owner gave (`open/4`). `Macus.Access.Opening` does that,
  step by step, and records each step here (`made/1`, `covered/1`, `opened/1`).
  `set/2` leaves those alone.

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

  # Which of those that Macus still opens a document may name, by their step.
  @steps %{open: [], certificate: ["made", "covered"], policy: ["covered"]}

  @doc """
  Names of projects, sorted:

    * `:open`: the open ones. One that Macus still opens is not there.
    * `:certificate`: those for the certificate of exOS, so also those that Macus
      has made in Incus and still opens.
    * `:policy`: those for the baseline and the owner grants, so also those that the
      certificate covers and that Macus still opens.
  """
  @spec list(:open | :certificate | :policy) :: [String.t()]
  def list(which \\ :open) do
    steps = Map.fetch!(@steps, which)

    Repo.all(
      from p in Project,
        where: p.current_state == "active" or (p.current_state == "opening" and p.step in ^steps),
        select: p.name
    )
    |> Enum.sort()
  end

  @doc "The projects that Macus still opens, oldest first."
  @spec opening() :: [Project.t()]
  def opening,
    do: Repo.all(from p in Project, where: p.current_state == "opening", order_by: p.id)

  @doc """
  Every name that was ever given, with its address, for
  `Macus.Incus.Project.Name.choose/3`. It is nil for a project of the owner.
  """
  @spec given() :: %{String.t() => Source.t() | nil}
  def given, do: Map.new(Repo.all(Project), &{&1.name, source(&1)})

  @doc "Whether Macus ever made `project` in Incus. Its name is final then."
  @spec made?(Project.t()) :: boolean()
  def made?(%{id: id}) do
    Repo.exists?(from e in Event.of(%Project{id: id}), where: e.name in ["make", "activate"])
  end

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

  @doc "The address of a project or of a request. It is nil for a project of the owner."
  @spec source(%{address: String.t() | nil, folder_of: String.t() | nil}) :: Source.t() | nil
  def source(%{address: nil}), do: nil

  def source(%{address: address, folder_of: nil}),
    do: %Source{kind: :repository, address: address}

  def source(%{address: address, folder_of: agent}),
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
  (`Macus.Access.Opening`). A closed one of this address keeps its number, and its
  name too if Macus ever made it in Incus.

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
    with :ok <- free(name) do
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
    do: counted(project, owner, "open", %{step: nil})

  # Incus had a project of somebody else with its name, and Macus made none.
  defp opening(%{current_state: "removed"} = project, _address, name, owner) do
    with false <- made?(project) && {:error, :changed},
         :ok <- free(name),
         do: counted(project, owner, "open", %{step: nil, name: name})
  end

  defp opening(_project, _address, _name, _owner), do: {:error, :changed}

  # Not of the owner, and for no address. Host names do not tell capital letters apart.
  defp free(name) do
    taken = Enum.map(Map.keys(given()), &String.downcase/1)

    cond do
      not (is_binary(name) and Regex.match?(@name, name)) -> {:error, :invalid_projects}
      String.downcase(name) in taken -> {:error, :changed}
      true -> :ok
    end
  end

  @doc "Records that Incus has the project of the number `id`. The certificate comes next."
  @spec made(pos_integer()) :: {:ok, Project.t()} | {:error, term()}
  def made(id), do: step(id, nil, "make", %{step: "made"})

  @doc """
  Records that the certificate of exOS covers the project of the number `id`. The
  baseline and the owner grants come next.
  """
  @spec covered(pos_integer()) :: {:ok, Project.t()} | {:error, term()}
  def covered(id), do: step(id, "made", "cover", %{step: "covered"})

  @doc """
  Records that the opening of the project with the number `id` is finished, so its
  agents can use it.
  """
  @spec opened(pos_integer()) :: {:ok, Project.t()} | {:error, term()}
  def opened(id), do: step(id, "covered", "activate", %{})

  # That is no change for the owner, so the revision stays.
  defp step(id, from, event, fields) do
    transaction(Actor.system(), fn system ->
      case Repo.get(Project, id) do
        nil -> {:error, :not_found}
        %{step: step} when step != from -> {:error, :invalid_transition}
        project -> Governed.transition(project, system, event, fields)
      end
    end)
  end

  @doc """
  Cancels the opening of `project`, because Macus cannot finish it:

    * `:foreign`: Incus has a project of its name that is not Macus's, and Macus never
      made one. Then the owner is asked again for each agent that was to have it, if that
      agent may still ask.
    * `:no_access`: on the exOS route, no agent of it has a valid token any more.

  It is `{:error, :changed}` if that is not so, or if the project is not `opening`.
  """
  @spec abandon(Project.t(), :foreign | :no_access) :: {:ok, Project.t()} | {:error, term()}
  def abandon(%Project{id: id}, reason) do
    transaction(Actor.system(), fn system ->
      project = Repo.get!(Project, id)
      agents = Members.holders(project)

      with true <- project.current_state == "opening" || {:error, :changed},
           true <- over?(reason, project, agents) || {:error, :changed},
           {:ok, project} <- close!(project, system, comment: Atom.to_string(reason)) do
        if reason == :foreign, do: Enum.each(agents, &Requests.again!(project, &1))
        {:ok, project}
      end
    end)
  end

  defp over?(:foreign, project, _agents), do: not made?(project)

  defp over?(:no_access, _project, agents) do
    now = DateTime.utc_now()
    WorkloadRoutes.current() == "exos" and not Enum.any?(agents, &Grants.connected?(&1, now))
  end

  @doc """
  The projects whose opening was cancelled and that nobody opened again. Incus can
  still have what Macus made for them (`Macus.Incus.Project.unmake/2`). One that
  the owner closed after it was open is not there: what is in it stays. With a `reason`
  of `abandon/2`, only those that Macus cancelled for it.
  """
  @spec cancelled(:foreign | :no_access | nil) :: [Project.t()]
  def cancelled(reason \\ nil) do
    last = from e in Event.of(Project), group_by: e.record_id, select: max(e.id)

    from(p in Project,
      join: e in Event,
      on: e.record_id == p.id,
      where: e.id in subquery(last) and e.name == "cancel",
      order_by: p.id,
      select: {p, e}
    )
    |> Repo.all()
    |> Enum.filter(fn {_project, event} ->
      reason == nil or event.metadata.comment == Atom.to_string(reason)
    end)
    |> Enum.map(&elem(&1, 0))
  end

  @doc "Closes the project for all agents, or cancels its opening. Nothing in it is changed."
  @spec close(non_neg_integer(), seen()) :: {:ok, Project.t()} | {:error, term()}
  def close(uid, seen), do: change(uid, seen, &close!/2)

  defp close!(project, actor, opts \\ []) do
    event = if project.current_state == "opening", do: "cancel", else: "remove"

    with {:ok, project} <- counted(project, actor, event, %{}, opts) do
      Members.end_all!(project, actor)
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

  @doc """
  Takes the agent `principal` out of the project. If Macus still opens it and nobody
  else is to have it, the opening is cancelled.
  """
  @spec dismiss(non_neg_integer(), seen(), String.t()) ::
          {:ok, Project.t()} | {:error, term()}
  def dismiss(uid, seen, principal) do
    change(uid, seen, fn project, owner ->
      with :ok <- Members.end_one!(project, principal, owner), do: left!(project, owner)
    end)
  end

  # Nobody would use what Macus still makes.
  defp left!(%{current_state: "opening"} = project, owner),
    do:
      if(Members.holders(project) == [], do: close!(project, owner), else: {:ok, count!(project)})

  defp left!(project, _owner), do: {:ok, count!(project)}

  @doc "Takes `principal`, whose agent client the owner removed, out of all its projects."
  @spec leave_all!(String.t(), Actor.t()) :: :ok
  def leave_all!(principal, owner) do
    for project <- Members.of(principal) do
      :ok = Members.end_one!(project, principal, owner)
      {:ok, _project} = left!(project, owner)
    end

    :ok
  end

  # An agent came or went.
  defp count!(project) do
    project = Repo.update!(Ecto.Changeset.change(project, revision: project.revision + 1))
    Requests.follow!(project)
    project
  end

  defp counted(project, actor, event, fields, opts \\ []) do
    fields = Map.put(fields, :revision, project.revision + 1)
    Governed.transition(project, actor, event, fields, opts)
  end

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
