defmodule Macus.Access.Members do
  @moduledoc """
  Which agent has which project (`Macus.Access.Member`). Only the owner
  gives one and takes it back, through `Macus.Access.Projects`, which also
  counts it in the revision of the project. An agent whose client the owner
  removes loses all of them, so one that is added later under the same name
  starts without a project.

  The grants of an agent follow from this (`Macus.Access.Grants`).

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`. All but `agents/0`, `projects/1`, `holders/1` and those with a `?` run inside
  the caller's transaction.
  """

  import Ecto.Query

  alias Macus.Access.{Member, Project, Projects}
  alias Macus.Repo
  alias Macus.Store.{Actor, Governed}

  @doc """
  The names of the projects that each agent gets in the owner grants, by its principal,
  sorted. Besides the open ones, these are those that Macus still opens and that the
  policy may have already (`Macus.Access.Projects.list/1`).
  """
  @spec agents() :: %{String.t() => [String.t()]}
  def agents do
    from(a in Member,
      join: p in assoc(a, :agent_project),
      where: a.current_state != "ended" and p.name in ^Projects.list(:policy),
      where: p.current_state != "removed",
      order_by: p.name,
      select: {a.principal, p.name}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc "The names of the open projects of the agent `principal`, sorted."
  @spec projects(String.t()) :: [String.t()]
  def projects(principal),
    do:
      principal
      |> of()
      |> Enum.filter(&(&1.current_state == "active"))
      |> Enum.map(& &1.name)
      |> Enum.sort()

  @doc "The agents that have `project` or are to get it."
  @spec holders(Project.t()) :: [String.t()]
  def holders(project),
    do: Repo.all(from a in open(project), order_by: a.id, select: a.principal)

  @doc "The projects of `principal`, also those that Macus still has to make."
  @spec of(String.t()) :: [Project.t()]
  def of(principal) do
    Repo.all(
      from a in Member,
        join: p in assoc(a, :agent_project),
        where: a.principal == ^principal and a.current_state != "ended",
        order_by: p.id,
        select: p
    )
  end

  @doc "Whether `project` is open and exOS has confirmed the access of `principal` to it."
  @spec active?(Project.t(), String.t()) :: boolean()
  def active?(project, principal) do
    project.current_state == "active" and
      Repo.exists?(
        from a in open(project),
          where: a.principal == ^principal and a.current_state == "active"
      )
  end

  @doc "Whether exOS has confirmed the access of any agent to `project`, open or not."
  @spec confirmed?(Project.t()) :: boolean()
  def confirmed?(project),
    do: Repo.exists?(from a in open(project), where: a.current_state == "active")

  @doc "Whether `principal` is to get the project of `name`, and Macus still opens it."
  @spec waits?(String.t(), String.t()) :: boolean()
  def waits?(principal, name),
    do: Enum.any?(of(principal), &(&1.name == name and &1.current_state == "opening"))

  @doc """
  Gives `principal` an access to `project`. The agent needs a client. While exOS
  has not confirmed the end of an earlier access of this agent to a project of
  this name, it is `{:error, :access_ending}`. A create from before that end could
  not be told from a later one otherwise.
  """
  @spec give(Project.t(), String.t(), Actor.t()) ::
          {:ok, Member.t()} | {:error, :unknown_agent | :has_access | :access_ending}
  def give(project, principal, owner) do
    earlier =
      Repo.all(
        from a in Member,
          join: p in assoc(a, :agent_project),
          where:
            a.principal == ^principal and p.name == ^project.name and is_nil(a.ended_revision),
          select: a.current_state
      )

    cond do
      not client?(principal) -> {:error, :unknown_agent}
      Enum.any?(earlier, &(&1 != "ended")) -> {:error, :has_access}
      earlier != [] -> {:error, :access_ending}
      true -> {:ok, insert!(project, principal, owner)}
    end
  end

  defp client?("agent:" <> name),
    do:
      Repo.exists?(
        from c in Macus.Access.Agent, where: c.name == ^name and c.current_state == "active"
      )

  defp client?(_principal), do: false

  defp insert!(project, principal, owner) do
    access = Repo.insert!(%Member{principal: principal, agent_project_id: project.id})
    {:ok, _event} = Governed.created(access, owner, "give")
    access
  end

  @doc "Ends the access of `principal` to `project`."
  @spec end_one!(Project.t(), String.t(), Actor.t()) :: :ok | {:error, :not_found}
  def end_one!(project, principal, actor) do
    case Repo.one(from a in open(project), where: a.principal == ^principal) do
      nil -> {:error, :not_found}
      access -> move!(access, actor, "end") && :ok
    end
  end

  @doc "Ends every access to `project`."
  @spec end_all!(Project.t(), Actor.t()) :: :ok
  def end_all!(project, actor), do: Enum.each(Repo.all(open(project)), &move!(&1, actor, "end"))

  defp open(project),
    do:
      from(a in Member,
        where: a.agent_project_id == ^project.id and a.current_state != "ended"
      )

  @doc """
  The accesses that exOS can have by now and has not confirmed yet, each with its project
  (`Macus.Access.Projects.list/1`).
  """
  @spec granting() :: [Member.t()]
  def granting do
    Repo.all(
      from a in Member,
        join: p in assoc(a, :agent_project),
        where: a.current_state == "granting" and p.current_state != "removed",
        where: p.name in ^Projects.list(:policy),
        preload: [agent_project: p]
    )
  end

  @doc "The ended accesses of which exOS may still have something, each with its project."
  @spec ending() :: [Member.t()]
  def ending do
    Repo.all(
      from a in Member,
        where: a.current_state == "ended" and is_nil(a.ended_revision),
        preload: :agent_project
    )
  end

  @doc "Records that exOS confirmed `access`, or its end with the owner grants of `revision`."
  @spec confirm!(Member.t(), pos_integer() | nil) :: Member.t()
  def confirm!(access, revision \\ nil)

  def confirm!(%{current_state: "granting"} = access, nil),
    do: move!(access, Actor.system(), "activate")

  def confirm!(%{current_state: "ended"} = access, revision) when is_integer(revision),
    do: move!(access, Actor.system(), "confirm", %{ended_revision: revision})

  defp move!(access, actor, event, fields \\ %{}) do
    {:ok, access} = Governed.transition(access, actor, event, fields)
    access
  end
end
