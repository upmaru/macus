defmodule Macus.Store.WorkloadRoutes do
  @moduledoc """
  Which route agent requests take, and what a bearer token may do on it.

  A state starts on the `direct` route. The route is one governed record
  (`Macus.Store.WorkloadRoute`), and its lock version counts the changes, a
  switch to exOS and a rollback alike. A bearer token keeps the count at
  which it was issued. So a token from before a change is known as such for
  ever, and a change can only take authority from it.

  `Macus.MCP.Route` reads the route to choose the path of a call, and
  `Macus.ExOS.Agent` before it signs. Only the owner changes it, with
  `Macus.ExOS.Switch`, which ends the running requests of agents first
  (`Macus.Store.RouteGate`). `change/2` alone does not.

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`.
  """

  import Ecto.Query

  alias Macus.Repo

  alias Macus.Store.{
    Actor,
    AgentClient,
    AgentGrants,
    AgentProjects,
    BearerToken,
    Governed,
    WorkloadRoute
  }

  @type access :: :look_only | :changes

  @doc "The number of route changes so far."
  @spec count() :: non_neg_integer()
  def count, do: (record() || %WorkloadRoute{}).lock_version

  @doc "The current route."
  @spec current() :: String.t()
  def current, do: (record() || %WorkloadRoute{}).current_state

  @doc """
  Changes the route to `route` as the owner of `uid`. Returns the new count.

  The store runs one write transaction at a time, so of two changes to the
  same route at once the later one is `:unchanged`. A switch needs the
  projects that the owner named for agents (`Macus.Store.AgentProjects`), and no
  grant may have a project that is not its agent's own (`:own_projects`). In
  the same transaction, each agent's grants at exOS that a token from before
  the change can no longer use start to be withdrawn.
  """
  @spec change(non_neg_integer(), String.t()) ::
          {:ok, pos_integer()}
          | {:error, :unchanged | :no_agent_projects | :own_projects | :no_owner_actor | term()}
  def change(uid, route) when route in ["exos", "direct"] do
    Repo.transaction(fn ->
      with %Actor{} = owner <- Actor.owner(uid) || {:error, :no_owner_actor},
           true <- current() != route || {:error, :unchanged},
           true <-
             (route == "direct" or AgentProjects.list() != []) || {:error, :no_agent_projects},
           true <- (route == "direct" or not AgentGrants.beyond?()) || {:error, :own_projects},
           {:ok, record} <- ensure(owner),
           {:ok, changed} <- Governed.transition(record, owner, event(route)) do
        AgentGrants.refresh!(owner, DateTime.utc_now())
        changed.lock_version
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp event("exos"), do: "switch"
  defp event("direct"), do: "roll_back"

  defp record, do: Repo.get_by(WorkloadRoute, key: "agents")

  defp ensure(owner) do
    with nil <- record(),
         {:ok, record} <- Repo.insert(%WorkloadRoute{}),
         {:ok, _event} <- Governed.created(WorkloadRoute.Event, record, owner, "create") do
      {:ok, record}
    else
      %WorkloadRoute{} = record -> {:ok, record}
      error -> error
    end
  end

  @doc """
  The path on which `token` can reach instances now: the current route, or
  `"none"` on the direct route for a token from before a rollback. A token
  without a count is from before the first switch.
  """
  @spec path(BearerToken.t()) :: String.t()
  def path(%BearerToken{} = token) do
    route = current()
    if route == "direct" and (token.route_count || 0) != count(), do: "none", else: route
  end

  @doc """
  `path/1` of the token `token_id` at `now`, read together with the route.
  After a route change it is `"none"` on the direct route for a token that is
  missing, not active or expired too. While there was none, no token can be
  from before one, so none is looked up.
  """
  @spec path(String.t() | nil, DateTime.t()) :: String.t()
  def path(token_id, now) do
    {:ok, path} =
      Repo.transaction(fn ->
        with "direct" <- current(),
             true <- count() > 0 do
          case token_id && Repo.get_by(BearerToken, token_id: token_id) do
            %BearerToken{} = token -> if valid?(token, now), do: path(token), else: "none"
            _ -> "none"
          end
        else
          "exos" -> "exos"
          false -> "direct"
        end
      end)

    path
  end

  @doc """
  What the token `token_id` may do through exOS at `now`: its principal and
  `:look_only` or `:changes`, or `:none`.

  It is `:none` on the direct route, for a token that is not active or has
  expired, for one without `incus.read`, and for an agent whose earlier access
  exOS has not confirmed as ended. Changes need all of these: the scope
  `incus.write`, an active agent client, the current count, and that exOS has
  what the owner agreed to in force (`Macus.Store.AgentGrants`). A token
  without a count is from before the first switch.
  """
  @spec access(String.t(), DateTime.t()) :: {:ok, String.t(), access()} | :none
  def access(token_id, now) do
    {:ok, access} =
      Repo.transaction(fn ->
        with "exos" <- current(),
             %BearerToken{} = token <- Repo.get_by(BearerToken, token_id: token_id),
             true <- valid?(token, now),
             true <- "incus.read" in token.scopes,
             false <- AgentGrants.outstanding?(token.principal) do
          {:ok, token.principal, if(changes?(token), do: :changes, else: :look_only)}
        else
          _ -> :none
        end
      end)

    access
  end

  @doc """
  What the owner is told about `token` of an agent client: the path it can
  reach instances on, whether it can make or ask for changes there, and
  whether changes that the token was issued for need the owner's agreement
  again. The path is that of `path/1`. While agents use exOS it also says
  whether the token is valid at `now`, also before the store marks it as
  expired. An invalid one can do nothing, and agreeing again would not help it.
  """
  @spec shown(BearerToken.t(), DateTime.t()) :: %{
          route: String.t(),
          valid: boolean(),
          changes: boolean(),
          agreement_needed: boolean()
        }
  def shown(token, now) do
    write? = "incus.write" in token.scopes

    case path(token) do
      "exos" ->
        valid? = valid?(token, now)
        changes? = valid? and changes?(token)
        needed? = valid? and write? and not changes?
        %{route: "exos", valid: valid?, changes: changes?, agreement_needed: needed?}

      route ->
        changes? = write? and route == "direct"
        %{route: route, valid: true, changes: changes?, agreement_needed: false}
    end
  end

  defp valid?(%{current_state: "active", expires_at: expires_at}, now),
    do: is_nil(expires_at) or DateTime.compare(expires_at, now) == :gt

  defp valid?(_token, _now), do: false

  defp changes?(token) do
    "incus.write" in token.scopes and token.route_count == count() and
      Repo.exists?(
        from c in AgentClient,
          where: c.bearer_token_id == ^token.id and c.current_state == "active"
      ) and AgentGrants.agreed?(token.principal)
  end
end
