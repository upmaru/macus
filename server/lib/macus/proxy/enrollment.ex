defmodule Macus.Proxy.Enrollment do
  @moduledoc """
  Expiring single-use native certificate enrollment tokens for the gateway.

  An untrusted standard Incus client enrolls with `incus remote add NAME
  TOKEN`, which sends `POST /1.0/certificates` with `trust_token` set to a
  native certificate add token (`api.CertificateAddToken`): base64 of
  `{"client_name", "fingerprint", "addresses", "secret", "expires_at"}`,
  where the fingerprint is the gateway certificate's and the client checks
  it before sending the token. Only the owner issues tokens, with `macus
  server trust token issue`; the token itself exists only in the file that
  command creates.

  Tokens live in the server store (`Macus.Store.TrustTokens`), issued by
  the owner through the control socket. A record holds the token's
  verifier (the lowercase hex SHA-256 of its secret), never the secret; its
  name, scope (`incus`, the default, or `docker`), optional bound
  `client_fingerprint` and expiry; and its governed state: `issued`, then
  `redeemed` with the certificate that presented it, `revoked` or
  `expired`.

  Redemption is serialized here and follows the native order: the token
  is consumed (the `redeem` transition committed) before anything else, so
  a consumed token never enrolls again even after a failure, and an expired
  token is consumed (`expire`) and refused. Only then is the presented TLS
  peer certificate, whose private key the TLS handshake proved, added to
  gateway trust (`Macus.Proxy.Trust`) with the token's scope, named by the
  token. Nothing from the request other than the token and the peer
  certificate is used, and nothing reaches the guest.

  A token whose record carries `client_fingerprint` (issued by `macus
  client setup`, which must pass it on the `incus remote add` command line)
  is bound to that certificate: any other peer certificate is refused with
  403 before the token is consumed, so a token seen by someone else neither
  enrolls them nor spends the owner's token. Redeeming a bound token for a
  certificate that is already trusted succeeds without adding a duplicate,
  because the owner explicitly issued it for that certificate; one trusted
  with the other scope is refused with 409 after the token is consumed, as
  a certificate holds one scope.

  A Docker token (scope `docker`) must be bound; the store refuses an
  unbound one. A Docker certificate is enrolled by the
  owner's own `macus` for a key it just generated, so it never needs a
  token that anyone else could redeem. Its trust entry is described as
  Docker-only (`description/1`). Without a running store nothing enrolls.
  """

  use GenServer

  alias Macus.Store
  alias Macus.Store.{TrustToken, TrustTokens}
  alias Macus.Proxy.Trust

  @max_token_bytes 8_192

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, :ok, Keyword.put_new(opts, :name, __MODULE__))

  @impl true
  def init(:ok), do: {:ok, nil}

  @doc """
  Decodes a native certificate add token as the native server does: strict
  base64 of a JSON object with a non-empty client name, gateway
  fingerprint, address list and secret.
  """
  @spec decode(term()) :: {:ok, map()} | :error
  def decode(token) when is_binary(token) and byte_size(token) <= @max_token_bytes do
    with {:ok, json} <- Base.decode64(token),
         {:ok,
          %{
            "client_name" => name,
            "fingerprint" => fingerprint,
            "addresses" => [_ | _] = addresses,
            "secret" => secret
          }} <- Jason.decode(json),
         true <- Enum.all?([name, fingerprint, secret], &(is_binary(&1) and &1 != "")) do
      {:ok, %{client_name: name, fingerprint: fingerprint, addresses: addresses, secret: secret}}
    else
      _ -> :error
    end
  end

  def decode(_token), do: :error

  @doc """
  Redeems `secret` for the DER peer certificate `der` at `now`. Returns
  `{:ok, fingerprint}` once the certificate is trusted, or `{:error,
  status}`: 403 for an unknown, revoked, consumed or expired token, 409 when
  the certificate is already trusted (the token is still consumed) and 503
  when a store is unusable.
  """
  @spec redeem(Trust.store(), String.t(), binary(), DateTime.t(), GenServer.server()) ::
          {:ok, String.t()} | {:error, 403 | 409 | 503}
  def redeem(store, secret, der, now, server \\ __MODULE__),
    do: GenServer.call(server, {:redeem, store, secret, der, now})

  @impl true
  def handle_call({:redeem, store, secret, der, now}, _from, state) do
    {:reply, redeem_now(store, secret, der, now), state}
  end

  defp redeem_now(store, secret, der, now) do
    case Store.run(store.state, fn -> TrustTokens.redeem(secret, Trust.fingerprint(der), now) end) do
      {:ok, %TrustToken{} = token} -> enroll(store, token, der, now)
      {:error, 403} -> {:error, 403}
      {:error, _} -> {:error, 503}
    end
  end

  # Reading

  @doc """
  The issued tokens' records of the store's state, as string-keyed maps
  (`Macus.Store.TrustTokens.to_map/1`); `{:error, 503}` without a running
  store.
  """
  @spec tokens(Trust.store()) :: {:ok, [map()]} | {:error, 503}
  def tokens(%{state: state}) do
    case Store.run(state, &TrustTokens.list/0) do
      tokens when is_list(tokens) -> {:ok, Enum.map(tokens, &TrustTokens.to_map/1)}
      {:error, _} -> {:error, 503}
    end
  end

  @doc """
  The consumed tokens: `%{"id", "redeemed_at", "fingerprint"}` for every
  redeemed token.
  """
  @spec redemptions(Trust.store()) :: {:ok, [map()]} | {:error, 503}
  def redemptions(store) do
    with {:ok, tokens} <- tokens(store) do
      {:ok,
       for %{"state" => "redeemed"} = token <- tokens do
         %{
           "id" => token["id"],
           "redeemed_at" => token["redeemed_at"],
           "fingerprint" => token["redeemed_by"]
         }
       end}
    end
  end

  defp enroll(store, %TrustToken{} = token, der, now) do
    scope = token.scope
    entry = Trust.entry(der, token.name, description(scope), now, scope)
    bound? = not is_nil(token.client_fingerprint)

    Trust.update(store, fn entries ->
      case Enum.find(entries, &(&1["fingerprint"] == entry["fingerprint"])) do
        nil -> {:ok, entries ++ [entry], entry["fingerprint"]}
        %{"scopes" => [^scope]} when bound? -> {:noop, entry["fingerprint"]}
        _ -> {:error, 409}
      end
    end)
    |> case do
      {:ok, fingerprint} -> {:ok, fingerprint}
      {:error, 409} -> {:error, 409}
      {:error, _reason} -> {:error, 503}
    end
  end

  @doc """
  The description a certificate enrolled with `scope` gets. A Docker one
  says so, because native listings show every certificate as an
  unrestricted client.
  """
  @spec description(String.t()) :: String.t()
  def description("docker"), do: "Docker Engine API only (docker scope)"
  def description(_scope), do: ""
end
