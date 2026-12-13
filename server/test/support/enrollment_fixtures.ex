defmodule Macus.TestSupport.EnrollmentFixtures do
  @moduledoc false
  # Issues enrollment tokens into the store with the native token shape the
  # control socket returns: the stored record holds the verifier, the native
  # token the secret. Records are inserted as given, so tests can store
  # tokens the control socket would refuse to issue (an expired one, an
  # unbound Docker one).

  alias Macus.{Repo, Store}
  alias Macus.Proxy.Trust
  alias Macus.Store.{Actor, BearerTokens, Governed, TrustToken}
  alias Macus.TestSupport.StoreFixtures

  def issue!(store, name, gateway_der, addresses, opts \\ []) do
    StoreFixtures.start!(store.state, store.uid)
    secret = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
    id = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    expires = Keyword.get(opts, :expires_at, DateTime.add(now, 3_600))
    fields = Keyword.get(opts, :fields, %{})

    Store.run(store.state, fn ->
      %TrustToken{
        token_id: id,
        verifier: Macus.Auth.Token.verifier(secret),
        name: name,
        scope: fields |> Map.get("scopes", ["incus"]) |> hd(),
        client_fingerprint: fields["client_fingerprint"],
        created_at: now,
        expires_at: BearerTokens.timestamp(expires),
        revoked_at: BearerTokens.timestamp(fields["revoked_at"]),
        current_state: if(fields["revoked_at"], do: "revoked", else: "issued")
      }
      |> Repo.insert!()
      |> then(&Governed.created(TrustToken.Event, &1, Actor.owner(store.uid), "issue"))
    end)

    token =
      Base.encode64(
        Jason.encode!(%{
          "client_name" => name,
          "fingerprint" => Trust.fingerprint(gateway_der),
          "addresses" => addresses,
          "secret" => secret,
          "expires_at" => DateTime.to_iso8601(expires)
        })
      )

    %{id: id, token: token, secret: secret}
  end
end
