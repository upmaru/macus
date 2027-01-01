defmodule Macus.Access.Agents do
  @moduledoc """
  The owner's agent clients (`Macus.Access.Agent`) and their tokens.

  A client's token carries one of two fixed sets of scopes, chosen here and
  never by the caller: look only, or, when the owner allows changes, those
  plus `incus.write` and `incus.exec`. No client gets a scope that deletes,
  changes the runtime or reaches the native API. A token issued while agents
  use exOS leaves out `incus.exec`, which exOS does not offer yet, so that no
  token has it by accident later.

  A new token replaces the old one in two steps, because the owner's `macus`
  writes the token file in between:

    1. `add/4` issues the token together with its record, in one
       transaction. The client's earlier token stays valid.
    2. `complete/3`, once the file is in place, revokes every other token of
       the client and moves its record to `rotated`.

  If something fails in between, both tokens are valid and both have an
  `active` record, so the next `complete/3` or `remove/3` revokes them. At
  no point is a client's token valid without a record that can revoke it.

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2` and acts as the owner actor of `uid`.
  """

  import Ecto.Query

  alias Macus.Access.{Grants, Members, Projects}
  alias Macus.ExOS.OwnerGrantsDelivery
  alias Macus.Repo
  alias Macus.Store.{Actor, BearerTokens, Governed, WorkloadRoutes}

  @look_only ~w(runtime.read incus.read)
  @changes @look_only ++ ~w(incus.write incus.exec)
  @lifetime 90 * 86_400
  # A name is also a file name, and the Mac's file system ignores case.
  @name ~r/\A[a-z0-9][a-z0-9_-]{0,62}\z/

  @doc "The scopes of a client that may make changes, or of one that may only look."
  @spec scopes(boolean(), String.t()) :: [String.t()]
  def scopes(allow_changes, route \\ "direct")
  def scopes(true, "direct"), do: @changes
  def scopes(true, "exos"), do: @changes -- ["incus.exec"]
  def scopes(false, _route), do: @look_only

  @doc """
  Issues a token with principal `agent:NAME` and its client record.
  `allow_changes` states the access of this token, whatever the client had
  before. Options: `:expires_at` (default 90 days from now), `:now`. Returns
  the token, once, and the record.

  While agents use exOS, `Macus.ExOS.OwnerGrantsDelivery.add/5` calls this
  once exOS has the grants for changes in force. Without them it is
  `{:error, :agreement_needed}`.
  """
  @spec add(non_neg_integer(), term(), term(), keyword()) ::
          {:ok, String.t(), Macus.Access.Agent.t()} | {:error, term()}
  def add(uid, name, allow_changes, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    expires_at = Keyword.get(opts, :expires_at) || DateTime.add(now, @lifetime)

    with :ok <- valid_name(name),
         true <- is_boolean(allow_changes) || {:error, :invalid_access},
         {:ok, owner} <- owner(uid) do
      Repo.transaction(fn ->
        route = WorkloadRoutes.current()

        with true <-
               (not allow_changes or route == "direct" or Grants.agreed?("agent:" <> name)) ||
                 {:error, :agreement_needed},
             {:ok, token, record} <-
               BearerTokens.issue_agent(uid, name, scopes(allow_changes, route),
                 expires_at: expires_at,
                 now: now
               ),
             {:ok, client} <-
               %{name: name, allow_changes: allow_changes, bearer_token_id: record.id}
               |> Macus.Access.Agent.changeset()
               |> Repo.insert(),
             {:ok, _event} <-
               Governed.created(Macus.Access.Agent.Event, client, owner, "add",
                 parameters: %{
                   "name" => name,
                   "allow_changes" => allow_changes,
                   "token_id" => record.token_id
                 }
               ) do
          # The client's earlier token may have expired a moment ago.
          Grants.refresh!(owner, now)
          {token, %{client | bearer_token: record}}
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
      |> case do
        {:ok, {token, client}} -> {:ok, token, client}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Makes the token `token_id` the client's only one: every other active record
  of `name` becomes `rotated` and its token is revoked, in one transaction.
  `{:error, :not_found}` when `token_id` is not the token of an active
  record of `name`, and `{:error, :token_expired}` when it no longer works;
  then nothing changes. Option: `:now`. Returns the record and those it
  replaced.
  """
  @spec complete(non_neg_integer(), term(), term(), keyword()) ::
          {:ok, Macus.Access.Agent.t(), [Macus.Access.Agent.t()]} | {:error, term()}
  def complete(uid, name, token_id, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    finish(uid, name, "rotate", fn active ->
      case Enum.split_with(active, &(&1.bearer_token.token_id == token_id)) do
        {[%{bearer_token: %{current_state: "active"} = token} = current], others} ->
          # Its state changes only some time after it expires.
          if DateTime.compare(token.expires_at, now) == :gt,
            do: {current, others},
            else: Repo.rollback(:token_expired)

        _ ->
          Repo.rollback(:not_found)
      end
    end)
  end

  @doc """
  Revokes the client's tokens and moves its records to `removed`, in one
  transaction. With `token_id`, only the record of that token. Without a record
  left the agent loses its projects too, so a later one of this name has none.
  `{:error, :not_found}` when there is none.
  """
  @spec remove(non_neg_integer(), term(), term()) ::
          {:ok, [Macus.Access.Agent.t()]} | {:error, term()}
  def remove(uid, name, token_id \\ nil) do
    with {:ok, nil, removed} <-
           finish(uid, name, "remove", fn active ->
             case Enum.filter(active, &(token_id in [nil, &1.bearer_token.token_id])) do
               [] -> Repo.rollback(:not_found)
               clients -> {nil, clients}
             end
           end) do
      {:ok, removed}
    end
  end

  defp finish(uid, name, event, select) do
    with :ok <- valid_name(name),
         {:ok, owner} <- owner(uid) do
      Repo.transaction(fn ->
        {kept, ended} = select.(active(name))
        ended = Enum.map(ended, &finish_one(&1, uid, owner, event))
        if active(name) == [], do: gone!("agent:" <> name, owner)
        {kept, ended}
      end)
      |> tap(fn _ -> Macus.Auth.Bearer.invalidate() end)
      |> case do
        {:ok, {kept, ended}} -> {:ok, kept, ended}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp gone!(principal, owner) do
    Projects.leave_all!(principal, owner)
    Grants.refresh!(owner, DateTime.utc_now())
  end

  defp finish_one(client, uid, owner, event) do
    with {:ok, ended} <- Governed.transition(client, owner, event),
         {:ok, token} <- revoke(client.bearer_token, uid, client.name) do
      %{ended | bearer_token: token}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # A token that expired, or that the owner revoked by its ID, is dead already.
  defp revoke(%{current_state: "active"} = token, uid, name) do
    with {:ok, revoked, _already} <-
           BearerTokens.revoke(uid, token.token_id, comment: "agent client #{name}") do
      {:ok, revoked}
    end
  end

  defp revoke(token, _uid, _name), do: {:ok, token}

  @doc """
  The active records, by name and then oldest first. A client has more than
  one only while a new token is not completed.
  """
  @spec list() :: [Macus.Access.Agent.t()]
  def list do
    Repo.all(
      from c in Macus.Access.Agent,
        where: c.current_state == "active",
        order_by: [asc: c.name, asc: c.id],
        preload: :bearer_token
    )
  end

  defp active(name) do
    Repo.all(
      from c in Macus.Access.Agent,
        where: c.name == ^name and c.current_state == "active",
        order_by: c.id,
        preload: :bearer_token
    )
  end

  @doc "The record as the control socket shows it, with its token's scopes, times and state."
  @spec to_map(Macus.Access.Agent.t()) :: map()
  def to_map(%Macus.Access.Agent{bearer_token: token} = client) do
    token = BearerTokens.to_map(token)

    %{
      "name" => client.name,
      "state" => client.current_state,
      "allow_changes" => client.allow_changes,
      "token_id" => token["id"],
      "token_state" => token["state"],
      "scopes" => token["scopes"],
      "created_at" => token["created_at"],
      "expires_at" => token["expires_at"],
      "last_used_at" => token["last_used_at"]
    }
  end

  @doc "The route and its agent rows from one generation, also for an empty list."
  @spec listing((-> Macus.ExOS.OwnerGrantsDelivery.view())) :: {String.t(), [map()]}
  def listing(view), do: listing(&list/0, view, 1)

  @doc """
  `to_map/1` with the access that the client has on the current route, for
  `macus mcp client add` and `list`. `allow_changes` is then whether the owner's
  agreement to changes is in force on that route.

  While agents use exOS it also has:

    * `projects`: the open projects that the owner gave to this agent, which is no
      access yet (`Macus.Access.Members`).
    * `project_access`: for each of them the state of `look`, and of `create` if
      changes are allowed (`t:Macus.ExOS.OwnerGrantsDelivery.reach/0`). Only
      `working` is access, and only where the certificate of exOS covers the
      project in Incus too (`Macus.Incus.Access.limit/2`). While a withdrawal is
      outstanding all are `waiting`. It is empty for a token that is not valid
      any more.
    * `withdrawal_outstanding`: exOS still has to confirm the end of an earlier
      access, or of the access to a project that the agent lost.
    * `exos_answers`: whether exOS answered for this route generation.
    * `route_changed`: true only when a second change invalidated the retry.
      Then `exos_answers` is false even if exOS answered for an earlier route.

  `view` asks exOS (`Macus.ExOS.OwnerGrantsDelivery.view/1`), and only then.
  Apply `local_access/2` to the final rows before returning them to the owner.
  """
  @spec shown([Macus.Access.Agent.t()], (-> Macus.ExOS.OwnerGrantsDelivery.view())) :: [map()]
  def shown(clients, view), do: listing(fn -> clients end, view, 1) |> elem(1)

  # The generation changes even for a rollback followed by a switch back.
  # Never keep the store transaction open across either remote read.
  defp listing(load, view, retries) do
    {:ok, {generation, route, clients, outstanding}} = Repo.transaction(fn -> snapshot(load) end)
    exos = if route == "exos" and clients != [], do: view.()

    {:ok, answer} =
      Repo.transaction(fn ->
        cond do
          WorkloadRoutes.count() == generation ->
            {route, rows(clients, outstanding, exos)}

          retries > 0 ->
            :retry

          true ->
            # Do not lose an already issued token on repeated changes. Show
            # only local facts. There was no answer for this generation.
            {_, current, clients, outstanding} = snapshot(load)

            if current == "exos" do
              local = rows(clients, outstanding, OwnerGrantsDelivery.view(nil))
              {current, Enum.map(local, &Map.put(&1, "route_changed", true))}
            else
              {current, rows(clients, outstanding, nil)}
            end
        end
      end)

    if answer == :retry, do: listing(load, view, retries - 1), else: answer
  end

  defp snapshot(load) do
    route = WorkloadRoutes.current()
    clients = load.()

    # Before exOS is asked. What it confirms later can be missing in its answer.
    outstanding =
      for %{bearer_token: %{principal: principal}} <- clients,
          route == "exos" and Grants.outstanding?(principal),
          do: principal

    {WorkloadRoutes.count(), route, clients, outstanding}
  end

  defp rows(clients, outstanding, exos) do
    now = DateTime.utc_now()

    for %{bearer_token: token} = client <- clients do
      access = WorkloadRoutes.shown(token, now)

      shown =
        Map.merge(to_map(client), %{
          "allow_changes" => access.changes,
          "workload_route" => access.route,
          "agreement_needed" => access.agreement_needed
        })

      if exos && access.route == "exos" do
        outstanding? = token.principal in outstanding

        shown
        |> Map.merge(%{
          "projects" => Members.projects(token.principal),
          "project_access" => project_access(token, access, outstanding?, exos.reach),
          "withdrawal_outstanding" => outstanding?,
          "exos_answers" => exos.answers
        })
        |> Map.update!(
          "token_state",
          &if(&1 == "active" and not access.valid, do: "expired", else: &1)
        )
      else
        shown
      end
    end
  end

  @doc """
  Checks the local prerequisite once for the final exOS rows, outside the
  transactions. Even if a route change invalidated both policy answers, the
  owner can still learn why Macus cannot read what exOS records. A local
  failure turns only working grants into `blocked`, preserving the agreement.
  A token that is no longer valid still shows the failure with no project access.
  """
  @spec local_access([map()], (-> :ok | {:error, term()})) :: [map()]
  def local_access([%{"workload_route" => "exos"} | _] = rows, readable) do
    case readable.() do
      :ok -> rows
      {:error, {:reader_key, _}} -> Enum.map(rows, &blocked(&1, "reader_key_missing"))
      {:error, _} -> Enum.map(rows, &blocked(&1, "access_unavailable"))
    end
  end

  def local_access(rows, _readable), do: rows

  defp blocked(shown, reason) do
    state = fn
      "working" -> "blocked"
      other -> other
    end

    access =
      for project <- shown["project_access"] do
        project |> Map.update!("look", state) |> Map.update!("create", state)
      end

    Map.merge(shown, %{"access_blocked" => reason, "project_access" => access})
  end

  defp project_access(_token, %{valid: false}, _outstanding?, _reach), do: []

  # Macus signs nothing for the agent until then.
  defp project_access(token, access, true, _reach) do
    create = if access.changes, do: "waiting"
    for name <- Members.projects(token.principal), do: in_project(name, "waiting", create)
  end

  defp project_access(token, access, false, reach) do
    look = reach.(token.principal, "look")
    create = if access.changes, do: reach.(token.principal, "changes"), else: %{}

    for name <- Members.projects(token.principal),
        do: in_project(name, look[name], create[name])
  end

  defp in_project(name, look, create),
    do: %{"project" => name, "look" => look, "create" => create}

  @doc "Whether `name` can name a client."
  @spec valid_name(term()) :: :ok | {:error, :invalid_client_name}
  def valid_name(name) do
    if is_binary(name) and Regex.match?(@name, name),
      do: :ok,
      else: {:error, :invalid_client_name}
  end

  defp owner(uid) do
    case Actor.owner(uid) do
      %Actor{} = actor -> {:ok, actor}
      nil -> {:error, :no_owner_actor}
    end
  end
end
