defmodule Macus.Store.ExpiryTest do
  # Bearer verification reads the owner from the application environment.
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Auth.Bearer
  alias Macus.Store.{BearerToken, Event, Expiry, TrustToken, TrustTokens}
  alias Macus.TestSupport.{AuthFixtures, DexFixtures, StoreFixtures}

  @server String.duplicate("a", 64)

  setup do
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    {dir, uid} = AuthFixtures.state!(root)
    AuthFixtures.configure!(dir, uid)
    {:ok, state} = Configuration.new(dir)
    store = StoreFixtures.start!(state, uid)
    %{dir: dir, state: state, uid: uid, store: store}
  end

  defp events(state, schema) do
    Store.run(state, fn ->
      Repo.all(from e in Event.of(schema), order_by: e.id, preload: :actor)
      |> Enum.map(&{&1.name, &1.actor.key})
    end)
  end

  test "the expiry job runs under every store", ctx do
    ids = Enum.map(Store.child_specs(ctx.store), & &1.id)
    assert {Expiry, Configuration.gateway_dir(ctx.state)} in ids
    assert {:ok, %{bearer_tokens: 0, trust_tokens: 0}} = Expiry.run(ctx.store, DateTime.utc_now())
  end

  test "verification refuses at expiry before the job runs; the job then expires as the system",
       ctx do
    {token, record} = AuthFixtures.token!(["incus.read"])
    {live, live_record} = AuthFixtures.token!(["incus.read"])
    past = DateTime.utc_now() |> DateTime.add(-1) |> DateTime.truncate(:second)

    AuthFixtures.store!(ctx.dir, [
      %{record | "expires_at" => DateTime.to_iso8601(past)},
      live_record
    ])

    # Still active in the store, refused anyway.
    assert Store.run(ctx.state, fn -> Repo.get_by!(BearerToken, token_id: record["id"]) end).current_state ==
             "active"

    assert Bearer.verify(token) == {:error, :invalid_token}
    assert {:ok, _} = Bearer.verify(live)

    assert {:ok, %{bearer_tokens: 1, trust_tokens: 0}} = Expiry.run(ctx.store, DateTime.utc_now())

    assert Store.run(ctx.state, fn -> Repo.get_by!(BearerToken, token_id: record["id"]) end).current_state ==
             "expired"

    # Fixture records carry no creation event; the expiry is the only one.
    assert events(ctx.state, BearerToken) == [{"expire", "system:macus"}]

    assert Bearer.verify(token) == {:error, :invalid_token}
    assert {:ok, _} = Bearer.verify(live)
    assert {:ok, %{bearer_tokens: 0}} = Expiry.run(ctx.store, DateTime.utc_now())
  end

  test "an issued trust token is refused at expiry and the job expires it", ctx do
    now = DateTime.utc_now()

    attrs = %{
      "name" => "laptop",
      "addresses" => ["127.0.0.1:8443"],
      "server_fingerprint" => @server,
      "expires_at" => now |> DateTime.add(120) |> DateTime.to_iso8601()
    }

    {:ok, _token, issued} = Store.run(ctx.state, fn -> TrustTokens.issue(ctx.uid, attrs) end)
    later = DateTime.add(now, 300)

    assert {:ok, %{trust_tokens: 0}} = Expiry.run(ctx.store, now)
    assert {:ok, %{trust_tokens: 1}} = Expiry.run(ctx.store, later)

    assert Store.run(ctx.state, fn -> Repo.get!(TrustToken, issued.id) end).current_state ==
             "expired"

    assert events(ctx.state, TrustToken) == [
             {"issue", "macus-owner:#{ctx.uid}"},
             {"expire", "system:macus"}
           ]
  end

  test "without a running store the job reports and skips", ctx do
    stop_supervised!({Macus.Repo, Configuration.gateway_dir(ctx.state)})
    assert {:error, :store_unavailable} = Expiry.run(ctx.store, DateTime.utc_now())
  end
end
