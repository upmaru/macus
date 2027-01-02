defmodule Macus.Access.Requests do
  @moduledoc """
  What agents asked the owner for (`Macus.Access.Request`). They do it with
  `Macus.MCP.ProjectRequest`, on the exOS route alone.

  A request waits for a day at most, and ends with the token of its agent. At most
  `most/0` of one agent wait, and what the owner denied is not asked again for a
  day, so an agent cannot flood the owner. Its
  answer is one transaction with what follows from it. The store runs one at a
  time, so of two answers the later one finds the request answered. One at the
  moment in which it expires or after that lets it expire.

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`. Those with a `!` run inside the caller's transaction.
  """

  import Ecto.Query

  alias Macus.Access.{Grants, Members, Project, Projects, Request, Source}
  alias Macus.Repo
  alias Macus.Store.{Actor, Governed, WorkloadRoutes}

  # Seconds, also after a denial.
  @waits 86_400
  @most 3

  @doc "The most requests of one agent that wait at the same time."
  @spec most() :: pos_integer()
  def most, do: @most

  @doc """
  What an agent is told that asks with its token `token_id` for the project of
  `input` (`ask/3`):

    * `{:active, name}` once exOS has confirmed that the agent can use it.
    * `:waiting` before that, whether the owner has not answered yet or Macus still
      makes the project. It is the same if another agent has the project.
    * `:denied` for a day after the owner denied it.

  It is `:not_permitted` unless this token allows changes through exOS now, whatever
  the input is. The token is read in the same transaction.
  """
  @spec request(String.t(), term(), DateTime.t()) ::
          {:ok, {:active, String.t()} | :waiting | :denied}
          | {:error, Source.refusal() | :not_permitted | :too_many_requests}
  def request(token_id, input, now \\ DateTime.utc_now()) do
    Repo.transaction(fn ->
      with {:ok, "agent:" <> name = principal, :changes} <- WorkloadRoutes.access(token_id, now),
           {:ok, record} <- ask(name, input, now) do
        told(record, principal)
      else
        {:error, reason} -> Repo.rollback(reason)
        _ -> Repo.rollback(:not_permitted)
      end
    end)
  end

  defp told(%Request{current_state: "denied"}, _principal), do: :denied
  defp told(%Request{}, _principal), do: :waiting

  defp told(%Project{} = project, principal),
    do: if(Members.active?(project, principal), do: {:active, project.name}, else: :waiting)

  @doc """
  The request of the agent `name` for the project of its input
  (`Macus.Access.Source.read/2`), a new one if none waits. If the agent has
  that project already, it is the project. If the owner denied it within the last
  day, it is the denied request. Only an agent that may ask for changes through
  exOS now can have a request, and at most `most/0` that wait. A refused input is
  one fixed word, and nothing of it is stored.
  """
  @spec ask(String.t(), term(), DateTime.t()) ::
          {:ok, Request.t() | Project.t()}
          | {:error, Source.refusal() | :changes_not_allowed | :too_many_requests}
  def ask(name, input, now \\ DateTime.utc_now()) do
    with {:ok, address} <- Source.read(input, name) do
      principal = "agent:" <> name

      Repo.transaction(fn ->
        # So that one that is due makes room.
        expire!(waiting(), now)
        project = Projects.of(address)
        mine = Enum.filter(waiting(), &(&1.principal == principal))
        # The earlier one waits, or the owner has just denied it.
        earlier = Enum.find(mine, &same?(&1, address)) || denied(principal, address, now)

        cond do
          not Grants.may_change?(principal, now) ->
            Repo.rollback(:changes_not_allowed)

          project && Enum.any?(Members.of(principal), &(&1.id == project.id)) ->
            project

          earlier ->
            earlier

          length(mine) >= @most ->
            Repo.rollback(:too_many_requests)

          true ->
            insert!(principal, address, project, now)
        end
      end)
    end
  end

  # A denied request never changes again, so its last change is the denial.
  defp denied(principal, address, now) do
    since = DateTime.add(now, -@waits)

    from(r in Request,
      where: r.principal == ^principal and r.current_state == "denied" and r.updated_at > ^since,
      order_by: [desc: r.id]
    )
    |> Repo.all()
    |> Enum.find(&same?(&1, address))
  end

  defp insert!(principal, address, project, now) do
    request =
      Repo.insert!(
        struct(
          %Request{
            principal: principal,
            address: address.address,
            folder_of: address.agent,
            expires_at: DateTime.add(now, @waits)
          },
          about(project)
        )
      )

    # Agents never act on records. The record says who asked.
    {:ok, _event} = Governed.created(request, Actor.system(), "ask")
    request
  end

  @doc """
  Asks the owner once more for `principal`, whose `project` Macus could not open under
  the name that the owner agreed to. An agent that may not ask now gets no request. It
  can ask itself later, also if it has `most/0` others.
  """
  @spec again!(Project.t(), String.t()) :: :ok
  def again!(project, principal) do
    now = DateTime.utc_now()
    mine = Enum.filter(waiting(), &(&1.principal == principal))
    address = Projects.source(project)

    if Grants.may_change?(principal, now) and length(mine) < @most and
         not Enum.any?(mine, &same?(&1, address)),
       do: insert!(principal, address, project, now)

    :ok
  end

  # What the owner agrees to with it.
  defp about(nil), do: %{kind: "open", agent_project_id: nil}
  defp about(%{current_state: "removed", id: id}), do: %{kind: "open", agent_project_id: id}
  defp about(%{id: id}), do: %{kind: "join", agent_project_id: id}

  defp same?(record, address),
    do: record.address == address.address and record.folder_of == address.agent

  @doc "The requests that wait, oldest first."
  @spec waiting() :: [Request.t()]
  def waiting,
    do: Repo.all(from r in Request, where: r.current_state == "waiting", order_by: r.id)

  @doc """
  The owner of `uid` agrees to the request `id` in its `revision`, and to a
  project of `name`. Returns the project, which Macus still has to make if the
  request is to open it.

  `{:error, :changed}`: the owner saw something else than it is about now. The
  request still waits then, and after every other error but these:
  `{:error, :expired}`, and `{:error, {:answered, state}}` if it was answered
  before.
  """
  @spec approve(non_neg_integer(), pos_integer(), pos_integer(), String.t(), DateTime.t()) ::
          {:ok, Project.t()} | {:error, term()}
  def approve(uid, id, revision, name, now \\ DateTime.utc_now()) do
    answer(uid, id, now, fn request, owner ->
      with true <- request.revision == revision || {:error, :changed},
           {:ok, _} <- Governed.transition(request, owner, "approve"),
           do: carry_out(request, name, owner)
    end)
  end

  defp carry_out(%{kind: "open"} = request, name, owner) do
    Projects.open!(Projects.source(request), name, request.principal, owner)
  end

  defp carry_out(%{kind: "join"} = request, name, owner) do
    case Repo.get!(Project, request.agent_project_id) do
      %{name: ^name} = project -> Projects.admit!(project, request.principal, owner)
      _ -> {:error, :changed}
    end
  end

  @doc "The owner of `uid` denies the request `id`, whatever it is about now."
  @spec deny(non_neg_integer(), pos_integer(), DateTime.t()) ::
          {:ok, Request.t()} | {:error, term()}
  def deny(uid, id, now \\ DateTime.utc_now()),
    do: answer(uid, id, now, &Governed.transition(&1, &2, "deny"))

  defp answer(uid, id, now, fun) do
    Repo.transaction(fn ->
      with %Actor{} = owner <- Actor.owner(uid) || {:error, :no_owner_actor},
           %{current_state: "waiting"} = request <- Repo.get(Request, id),
           [] <- expire!([request], now),
           {:ok, result} <- fun.(request, owner) do
        Grants.refresh!(owner, now)
        {:ok, result}
      else
        nil -> {:error, :not_found}
        %Request{current_state: state} -> {:error, {:answered, state}}
        # This one is kept, unlike what a failed answer began.
        [_expired] -> {:error, :expired}
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, answer} -> answer
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Lets every request expire that is due at `now`. Returns how many."
  @spec expire_due(DateTime.t()) :: non_neg_integer()
  def expire_due(now) do
    {:ok, expired} = Repo.transaction(fn -> expire!(waiting(), now) end)
    length(expired)
  end

  defp expire!(requests, now) do
    due = Enum.filter(requests, &(DateTime.compare(&1.expires_at, now) != :gt))
    Enum.each(due, &move!(&1, Actor.system(), "expire"))
    due
  end

  @doc "Withdraws the waiting requests of each agent that may not ask for changes at `now`."
  @spec refresh!(Actor.t(), DateTime.t()) :: :ok
  def refresh!(actor, now) do
    for request <- waiting(),
        not Grants.may_change?(request.principal, now),
        do: move!(request, actor, "withdraw")

    :ok
  end

  @doc """
  Brings the waiting requests in line with `project`, which has a new revision.
  Each of them is then about something else, so it gets a new revision too. One
  whose agent has the project now is withdrawn.
  """
  @spec follow!(Project.t()) :: :ok
  def follow!(project) do
    for request <- waiting() do
      address = %{address: project.address, agent: project.folder_of}

      cond do
        project.address != nil and same?(request, address) ->
          if Enum.any?(Members.of(request.principal), &(&1.id == project.id)),
            do: move!(request, Actor.system(), "withdraw"),
            else: change!(request, about(project))

        # The project has another address now.
        request.agent_project_id == project.id ->
          change!(request, about(nil))

        true ->
          :ok
      end
    end

    :ok
  end

  defp change!(request, about) do
    request
    |> Ecto.Changeset.change(Map.put(about, :revision, request.revision + 1))
    |> Repo.update!()
  end

  defp move!(request, actor, event) do
    {:ok, request} = Governed.transition(request, actor, event)
    request
  end
end
