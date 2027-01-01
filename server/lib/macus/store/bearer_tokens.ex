defmodule Macus.Store.BearerTokens do
  @moduledoc """
  Bearer credentials in the store (`Macus.Store.BearerToken`).

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`. Owner administration acts as the owner actor of
  `uid`; expiry acts as `system:macus`. A token's secret leaves the server
  only in `issue/4`'s and `prepare_local/3`'s results, once; records hold the
  verifier. Each transition invalidates the verification cache
  (`Macus.Auth.Bearer`).
  """

  import Ecto.Query

  alias Macus.Access.Grants
  alias Macus.Auth.Token
  alias Macus.Repo
  alias Macus.Store.{Actor, BearerToken, Governed, WorkloadRoutes}

  @max_active 4_096
  @local_principal "macus-local-cli"
  @local_scopes ~w(runtime.read runtime.write runtime.delete)

  @doc "The principal of the credential `macus start` prepares for the local CLI."
  @spec local_principal() :: String.t()
  def local_principal, do: @local_principal

  @doc "The scopes of the local CLI credential."
  @spec local_scopes() :: [String.t()]
  def local_scopes, do: @local_scopes

  @doc """
  Issues a token for `principal` with `scopes` as the owner of `uid`.
  Options: `:expires_at`, `:now`. The local CLI principal is reserved.
  Returns the token, once, and its record.
  """
  @spec issue(non_neg_integer(), String.t(), [String.t()], keyword()) ::
          {:ok, String.t(), BearerToken.t()} | {:error, term()}
  def issue(uid, principal, scopes, opts \\ []) do
    if principal == @local_principal,
      do: {:error, :reserved_principal},
      else: issue_token(uid, principal, scopes, opts)
  end

  @doc """
  Issues the token of the agent client `name` (`Macus.Access.Agents`),
  with principal `agent:NAME`. `issue/4` accepts no such principal, so every
  agent token has a client record.
  """
  @spec issue_agent(non_neg_integer(), String.t(), [String.t()], keyword()) ::
          {:ok, String.t(), BearerToken.t()} | {:error, term()}
  def issue_agent(uid, name, scopes, opts),
    do: issue_token(uid, "agent:" <> name, scopes, Keyword.put(opts, :agent, true))

  defp issue_token(uid, principal, scopes, opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, owner} <- owner(uid),
         {:ok, token, record} <- Token.new(principal, scopes, Keyword.put(opts, :now, now)) do
      Repo.transaction(fn ->
        with :ok <- capacity(),
             {:ok, created} <- insert(record),
             {:ok, _event} <-
               Governed.created(BearerToken.Event, created, owner, "issue",
                 parameters: %{"principal" => principal, "scopes" => scopes}
               ) do
          {token, created}
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
      |> case do
        {:ok, {token, created}} -> {:ok, token, created}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp capacity do
    active = Repo.aggregate(from(t in BearerToken, where: t.current_state == "active"), :count)
    if active < @max_active, do: :ok, else: {:error, :too_many_tokens}
  end

  defp insert(record) do
    %{
      token_id: record["id"],
      verifier: record["verifier"],
      principal: record["principal"],
      scopes: record["scopes"],
      created_at: timestamp(record["created_at"]),
      expires_at: timestamp(record["expires_at"]),
      route_count: WorkloadRoutes.count(),
      current_state: "active"
    }
    |> BearerToken.changeset()
    |> Repo.insert()
  end

  @doc "Every record, oldest first."
  @spec list() :: [BearerToken.t()]
  def list, do: Repo.all(from(t in BearerToken, order_by: [asc: t.id]))

  @doc "The record with public ID `token_id`, or nil."
  @spec get(String.t()) :: BearerToken.t() | nil
  def get(token_id) when is_binary(token_id), do: Repo.get_by(BearerToken, token_id: token_id)

  @doc """
  Revokes an active token as the owner of `uid`. A token already revoked
  keeps its first revocation and returns `already_revoked: true`.
  """
  @spec revoke(non_neg_integer(), String.t(), keyword()) ::
          {:ok, BearerToken.t(), boolean()} | {:error, term()}
  def revoke(uid, token_id, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, owner} <- owner(uid),
         %BearerToken{} = token <- get(token_id) || {:error, :not_found} do
      case token.current_state do
        "revoked" ->
          {:ok, token, true}

        _ ->
          with {:ok, revoked} <- revoke_as(token, owner, now, opts), do: {:ok, revoked, false}
      end
    end
  end

  defp revoke_as(token, actor, now, opts) do
    fields = %{revoked_at: DateTime.truncate(now, :second)}

    result =
      Repo.transaction(fn ->
        case Governed.transition(token, actor, "revoke", fields, Keyword.take(opts, [:comment])) do
          {:ok, revoked} ->
            Grants.refresh!(actor, now)
            revoked

          {:error, reason} ->
            Repo.rollback(reason)
        end
      end)

    Macus.Auth.Bearer.invalidate()
    result
  end

  @doc """
  Prepares the local CLI's credential as the owner of `uid`. `current` is
  the `%{"id" => id, "verifier" => verifier}` of the token file the CLI
  holds, or nil. When it names an active, unexpired local record with the
  local scopes it is kept (`{:ok, :kept}`). Otherwise every other active
  local record is revoked and a new token is issued, in one transaction:
  `{:ok, {:issued, token, record}}`.
  """
  @spec prepare_local(non_neg_integer(), map() | nil, keyword()) ::
          {:ok, :kept | {:issued, String.t(), BearerToken.t()}} | {:error, term()}
  def prepare_local(uid, current, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, owner} <- owner(uid) do
      Repo.transaction(fn ->
        active =
          from(t in BearerToken,
            where: t.principal == ^@local_principal and t.current_state == "active"
          )
          |> Repo.all()
          |> Enum.filter(&unexpired?(&1, now))

        if Enum.any?(active, &matches?(&1, current)) do
          :kept
        else
          replace_local(owner, active, now)
        end
      end)
      |> tap(fn _ -> Macus.Auth.Bearer.invalidate() end)
    end
  end

  defp replace_local(owner, active, now) do
    Enum.each(active, fn token ->
      case Governed.transition(
             token,
             owner,
             "revoke",
             %{revoked_at: DateTime.truncate(now, :second)},
             comment: "replaced by a new local CLI credential"
           ) do
        {:ok, _} -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end
    end)

    case issue_token(owner_uid(owner), @local_principal, @local_scopes, now: now) do
      {:ok, token, record} -> {:issued, token, record}
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp owner_uid(%Actor{key: "macus-owner:" <> uid}), do: String.to_integer(uid)

  defp matches?(_token, nil), do: false

  defp matches?(%BearerToken{} = token, %{"id" => id, "verifier" => verifier})
       when is_binary(id) and is_binary(verifier) do
    token.token_id == id and Plug.Crypto.secure_compare(token.verifier, verifier) and
      token.scopes == @local_scopes
  end

  defp matches?(_token, _current), do: false

  defp unexpired?(%BearerToken{expires_at: nil}, _now), do: true

  defp unexpired?(%BearerToken{expires_at: expires_at}, now),
    do: DateTime.compare(expires_at, now) == :gt

  defp expire(token, system, now) do
    Repo.transaction(fn ->
      case Governed.transition(token, system, "expire") do
        {:ok, _expired} -> Grants.refresh!(system, now)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  Transitions every active token whose expiry has passed to `expired` as
  `system:macus`, and starts to withdraw what only they gave an agent at
  exOS. Returns how many expired. A token that changed meanwhile is skipped.
  """
  @spec expire_due(DateTime.t()) :: non_neg_integer()
  def expire_due(now) do
    case Actor.system() do
      nil ->
        0

      system ->
        due =
          from(t in BearerToken,
            where:
              t.current_state == "active" and not is_nil(t.expires_at) and t.expires_at <= ^now
          )
          |> Repo.all()

        count =
          Enum.count(due, fn token ->
            match?({:ok, _}, expire(token, system, now))
          end)

        if count > 0, do: Macus.Auth.Bearer.invalidate()
        count
    end
  end

  @doc "Records `now` as the token's last use. Not a state change, so no event."
  @spec touch(String.t(), DateTime.t()) :: :ok
  def touch(token_id, now) do
    from(t in BearerToken, where: t.token_id == ^token_id)
    |> Repo.update_all(set: [last_used_at: DateTime.truncate(now, :second)])

    :ok
  end

  @doc """
  The record as the string-keyed map verification, streams and the control
  socket use. Never includes the verifier unless `verifier: true`.
  """
  @spec to_map(BearerToken.t(), keyword()) :: map()
  def to_map(%BearerToken{} = token, opts \\ []) do
    map = %{
      "id" => token.token_id,
      "principal" => token.principal,
      "scopes" => token.scopes,
      "state" => token.current_state,
      "created_at" => iso(token.created_at),
      "expires_at" => iso(token.expires_at),
      "revoked_at" => iso(token.revoked_at),
      "last_used_at" => iso(token.last_used_at)
    }

    if Keyword.get(opts, :verifier, false),
      do: Map.put(map, "verifier", token.verifier),
      else: map
  end

  defp owner(uid) do
    case Actor.owner(uid) do
      %Actor{} = actor -> {:ok, actor}
      nil -> {:error, :no_owner_actor}
    end
  end

  @doc false
  def timestamp(nil), do: nil
  def timestamp(%DateTime{} = at), do: DateTime.truncate(at, :second)

  def timestamp(value) when is_binary(value) do
    {:ok, at, 0} = DateTime.from_iso8601(value)
    DateTime.truncate(at, :second)
  end

  @doc false
  def iso(nil), do: nil
  def iso(%DateTime{} = at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end
