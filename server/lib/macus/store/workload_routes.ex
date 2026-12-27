defmodule Macus.Store.WorkloadRoutes do
  @moduledoc """
  Which route agent requests take, and what a bearer token may do on it.

  A state starts on the `direct` route. Every change is counted, a switch to
  exOS and a rollback alike, and a bearer token keeps the count at which it
  was issued. So a token from before a change is known as such for ever, and
  a change can only take authority from it.

  Nothing in the server changes the route yet. `Macus.MCP.Route` reads it to
  choose the path of a call, and `Macus.ExOS.Agent` before it signs.

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`.
  """

  import Ecto.Query

  alias Macus.Repo
  alias Macus.Store.{Actor, AgentClient, BearerToken, WorkloadRoute}

  @type access :: :look_only | :changes

  @doc "The number of route changes so far."
  @spec count() :: non_neg_integer()
  def count, do: Repo.aggregate(WorkloadRoute, :count)

  @doc "The current route."
  @spec current() :: String.t()
  def current do
    Repo.one(from r in WorkloadRoute, order_by: [desc: r.id], limit: 1, select: r.route) ||
      "direct"
  end

  @doc "Records a change to `route` as the owner of `uid`. Returns the new count."
  @spec change(non_neg_integer(), String.t()) ::
          {:ok, pos_integer()} | {:error, :unchanged | :no_owner_actor}
  def change(uid, route) when route in ["exos", "direct"] do
    Repo.transaction(fn ->
      with %Actor{id: actor} <- Actor.owner(uid) || {:error, :no_owner_actor},
           true <- current() != route || {:error, :unchanged} do
        Repo.insert!(%WorkloadRoute{route: route, actor_id: actor})
        count()
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  What the token `token_id` may do through exOS at `now`: its principal and
  `:look_only` or `:changes`, or `:none`.

  It is `:none` on the direct route, for a token that is not active or has
  expired, and for one without `incus.read`. Changes need all of these: the
  scope `incus.write`, an active agent client and the current count. A token
  without a count is from before the first switch.
  """
  @spec access(String.t(), DateTime.t()) :: {:ok, String.t(), access()} | :none
  def access(token_id, now) do
    {:ok, access} =
      Repo.transaction(fn ->
        with "exos" <- current(),
             %BearerToken{current_state: "active"} = token <-
               Repo.get_by(BearerToken, token_id: token_id),
             true <- is_nil(token.expires_at) or DateTime.compare(token.expires_at, now) == :gt,
             true <- "incus.read" in token.scopes do
          {:ok, token.principal, if(changes?(token), do: :changes, else: :look_only)}
        else
          _ -> :none
        end
      end)

    access
  end

  defp changes?(token) do
    "incus.write" in token.scopes and token.route_count == count() and
      Repo.exists?(
        from c in AgentClient,
          where: c.bearer_token_id == ^token.id and c.current_state == "active"
      )
  end
end
