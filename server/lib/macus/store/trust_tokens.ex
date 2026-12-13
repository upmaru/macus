defmodule Macus.Store.TrustTokens do
  @moduledoc """
  Native enrollment tokens in the store (`Macus.Store.TrustToken`).

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`. The owner issues and revokes tokens through the
  control socket (as the owner actor); redemption and expiry are the
  server's own transitions (as `system:macus`).

  A token is the native `api.CertificateAddToken`: base64 of `{"addresses",
  "client_name", "expires_at", "fingerprint", "secret"}` with the gateway
  certificate's SHA-256 fingerprint, which the client checks before sending
  it, and 32 random bytes of secret as hex. Only the secret's SHA-256 is
  stored. Every token expires within one minute to thirty days and enrolls
  one client, named by the token: an Incus client, or, for a bound token
  with the `docker` scope, a certificate for the Docker Engine API only.
  """

  import Ecto.Query

  alias Macus.Auth.Token
  alias Macus.Repo
  alias Macus.Store.{Actor, BearerTokens, Governed, TrustToken}

  @max_issued 1_024
  @max_addresses 8
  @lifetimes 60..(30 * 86_400)
  @hex64 ~r/\A[0-9a-f]{64}\z/

  @doc """
  Issues a token as the owner of `uid`. Attributes: `name`, `addresses`
  (1 to 8 `HOST:PORT`), `server_fingerprint`, `expires_at`, and optionally
  `client_fingerprint` (binds the token to that certificate) and `scope`
  (`"incus"`, the default, or `"docker"`, which must be bound). Returns the
  native token, once, and the record.
  """
  @spec issue(non_neg_integer(), map(), keyword()) ::
          {:ok, String.t(), TrustToken.t()} | {:error, term()}
  def issue(uid, attrs, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now()) |> DateTime.truncate(:second)

    with {:ok, owner} <- owner(uid),
         {:ok, request} <- validate(attrs, now) do
      secret = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
      id = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

      Repo.transaction(fn ->
        with :ok <- capacity(),
             {:ok, created} <- insert(id, secret, request, now),
             {:ok, _event} <-
               Governed.created(TrustToken.Event, created, owner, "issue",
                 parameters: %{"name" => request.name, "scope" => request.scope}
               ) do
          created
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
      |> case do
        {:ok, created} -> {:ok, native(request, secret), created}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp validate(attrs, now) do
    name = attrs["name"]
    addresses = attrs["addresses"]
    server = attrs["server_fingerprint"]
    client = attrs["client_fingerprint"]
    scope = attrs["scope"] || "incus"

    with true <- Token.principal?(name) || {:error, :invalid_name},
         true <- addresses?(addresses) || {:error, :invalid_addresses},
         true <- hex64?(server) || {:error, :invalid_fingerprint},
         true <- (is_nil(client) or hex64?(client)) || {:error, :invalid_fingerprint},
         true <- scope in ["incus", "docker"] || {:error, :invalid_scope},
         true <- (scope == "incus" or not is_nil(client)) || {:error, :unbound_docker_token},
         {:ok, expires_at} <- expiry(attrs["expires_at"], now) do
      {:ok,
       %{
         name: name,
         addresses: addresses,
         server_fingerprint: server,
         client_fingerprint: client,
         scope: scope,
         expires_at: expires_at
       }}
    end
  end

  defp expiry(value, now) when is_binary(value) do
    with {:ok, at, 0} <- DateTime.from_iso8601(value),
         at = DateTime.truncate(at, :second),
         true <- DateTime.diff(at, now) in @lifetimes do
      {:ok, at}
    else
      _ -> {:error, :invalid_expiry}
    end
  end

  defp expiry(_value, _now), do: {:error, :invalid_expiry}

  defp addresses?(addresses) do
    is_list(addresses) and addresses != [] and length(addresses) <= @max_addresses and
      length(Enum.uniq(addresses)) == length(addresses) and Enum.all?(addresses, &address?/1)
  end

  # HOST:PORT or [IPv6]:PORT with a port from 1 to 65535, as the Swift
  # command accepted.
  defp address?(value) when is_binary(value) and byte_size(value) <= 255 do
    case Regex.run(~r/\A(\[[0-9A-Fa-f:]+\]|[A-Za-z0-9][A-Za-z0-9.-]*):(\d{1,5})\z/, value) do
      [_, _host, port] -> String.to_integer(port) in 1..65_535
      nil -> false
    end
  end

  defp address?(_value), do: false

  defp hex64?(value), do: is_binary(value) and Regex.match?(@hex64, value)

  defp capacity do
    issued = Repo.aggregate(from(t in TrustToken, where: t.current_state == "issued"), :count)
    if issued < @max_issued, do: :ok, else: {:error, :too_many_tokens}
  end

  defp insert(id, secret, request, now) do
    %{
      token_id: id,
      verifier: Token.verifier(secret),
      name: request.name,
      scope: request.scope,
      client_fingerprint: request.client_fingerprint,
      created_at: now,
      expires_at: request.expires_at,
      current_state: "issued"
    }
    |> TrustToken.changeset()
    |> Repo.insert()
  end

  @doc "The native token string, as `api.CertificateAddToken.String()` encodes it."
  @spec native(map(), String.t()) :: String.t()
  def native(request, secret) do
    %{
      "addresses" => request.addresses,
      "client_name" => request.name,
      "expires_at" => BearerTokens.iso(request.expires_at),
      "fingerprint" => request.server_fingerprint,
      "secret" => secret
    }
    |> Jason.encode!()
    |> Base.encode64()
  end

  @doc "Every record, oldest first."
  @spec list() :: [TrustToken.t()]
  def list, do: Repo.all(from(t in TrustToken, order_by: [asc: t.id]))

  @doc "The record with public ID `token_id`, or nil."
  @spec get(String.t()) :: TrustToken.t() | nil
  def get(token_id) when is_binary(token_id), do: Repo.get_by(TrustToken, token_id: token_id)

  @doc """
  Revokes an issued token as the owner of `uid`, so the server refuses it.
  A token already revoked returns `already_revoked: true`; a redeemed or
  expired one is `{:error, {:not_issued, state}}`. A certificate a token
  already enrolled stays trusted.
  """
  @spec revoke(non_neg_integer(), String.t(), keyword()) ::
          {:ok, TrustToken.t(), boolean()} | {:error, term()}
  def revoke(uid, token_id, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, owner} <- owner(uid),
         %TrustToken{} = token <- get(token_id) || {:error, :not_found} do
      case token.current_state do
        "revoked" ->
          {:ok, token, true}

        "issued" ->
          with {:ok, revoked} <-
                 Governed.transition(token, owner, "revoke", %{
                   revoked_at: DateTime.truncate(now, :second)
                 }) do
            {:ok, revoked, false}
          end

        state ->
          {:error, {:not_issued, state}}
      end
    end
  end

  @doc """
  Redeems `secret` for the certificate with SHA-256 `fingerprint` at `now`,
  following the native order. A token that is unknown, not issued, or bound
  to another certificate is refused without being consumed. An expired one
  is consumed as `expired` and refused. Otherwise it becomes `redeemed` by
  that certificate. Returns the redeemed record, `{:error, 403}` for any
  refusal (including a concurrent redemption that won) or `{:error, 503}`.
  """
  @spec redeem(String.t(), String.t(), DateTime.t()) ::
          {:ok, TrustToken.t()} | {:error, 403 | 503}
  def redeem(secret, fingerprint, now) when is_binary(secret) do
    now = DateTime.truncate(now, :second)

    with %Actor{} = system <- Actor.system() || {:error, 503},
         %TrustToken{current_state: "issued"} = token <-
           Repo.get_by(TrustToken, verifier: Token.verifier(secret)) || {:error, 403},
         :ok <- bound(token, fingerprint) do
      if DateTime.compare(token.expires_at, now) == :gt do
        token
        |> Governed.transition(system, "redeem", %{redeemed_at: now, redeemed_by: fingerprint})
        |> refused()
      else
        _ = Governed.transition(token, system, "expire")
        {:error, 403}
      end
    else
      %TrustToken{} -> {:error, 403}
      {:error, status} -> {:error, status}
    end
  end

  def redeem(_secret, _fingerprint, _now), do: {:error, 403}

  defp bound(%TrustToken{client_fingerprint: nil}, _fingerprint), do: :ok

  defp bound(%TrustToken{client_fingerprint: expected}, fingerprint)
       when is_binary(fingerprint) do
    if Plug.Crypto.secure_compare(expected, fingerprint), do: :ok, else: {:error, 403}
  end

  defp bound(_token, _fingerprint), do: {:error, 403}

  defp refused({:ok, token}), do: {:ok, token}
  defp refused({:error, :state_changed}), do: {:error, 403}
  defp refused({:error, :invalid_transition}), do: {:error, 403}
  defp refused({:error, _reason}), do: {:error, 503}

  @doc """
  Transitions every issued token whose expiry has passed to `expired` as
  `system:macus`. Returns how many expired.
  """
  @spec expire_due(DateTime.t()) :: non_neg_integer()
  def expire_due(now) do
    case Actor.system() do
      nil ->
        0

      system ->
        from(t in TrustToken, where: t.current_state == "issued" and t.expires_at <= ^now)
        |> Repo.all()
        |> Enum.count(&match?({:ok, _}, Governed.transition(&1, system, "expire")))
    end
  end

  @doc "The record as the string-keyed map listings and the control socket use."
  @spec to_map(TrustToken.t()) :: map()
  def to_map(%TrustToken{} = token) do
    %{
      "id" => token.token_id,
      "name" => token.name,
      "scope" => token.scope,
      "state" => token.current_state,
      "client_fingerprint" => token.client_fingerprint,
      "created_at" => BearerTokens.iso(token.created_at),
      "expires_at" => BearerTokens.iso(token.expires_at),
      "revoked_at" => BearerTokens.iso(token.revoked_at),
      "redeemed_at" => BearerTokens.iso(token.redeemed_at),
      "redeemed_by" => token.redeemed_by
    }
  end

  defp owner(uid) do
    case Actor.owner(uid) do
      %Actor{} = actor -> {:ok, actor}
      nil -> {:error, :no_owner_actor}
    end
  end
end
