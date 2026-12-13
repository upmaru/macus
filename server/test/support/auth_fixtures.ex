defmodule Macus.TestSupport.AuthFixtures do
  @moduledoc false

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Auth.Token
  alias Macus.Store.{BearerToken, BearerTokens}
  alias Macus.TestSupport.StoreFixtures

  @doc "A private state directory with a private gateway directory, and its owner UID."
  def state!(root) do
    state = Path.join(root, "state-#{System.unique_integer([:positive])}")
    gateway = Path.join(state, "server")
    File.mkdir_p!(gateway)
    File.chmod!(state, 0o700)
    File.chmod!(gateway, 0o700)
    {state, File.stat!(state).uid}
  end

  @doc """
  Makes the store of `state` hold exactly `records` as its usable tokens,
  starting the store if needed: absent records are inserted as given (a
  `revoked_at` makes them revoked), a stored record given with a
  `revoked_at` is revoked through its transition, and stored records no
  longer listed are revoked, as removing them from the former JSON store
  did. Returns the database path.
  """
  def store!(state, records) do
    uid = File.stat!(state).uid
    {:ok, config} = Configuration.new(state)
    StoreFixtures.start!(config, uid)

    Store.run(config, fn ->
      listed = MapSet.new(records, & &1["id"])

      for record <- records do
        case BearerTokens.get(record["id"]) do
          nil -> insert!(record)
          token -> update!(uid, token, record)
        end
      end

      for %BearerToken{current_state: "active"} = token <- BearerTokens.list(),
          not MapSet.member?(listed, token.token_id) do
        {:ok, _, _} = BearerTokens.revoke(uid, token.token_id)
      end
    end)

    Macus.Auth.Bearer.invalidate()
    Store.path(config)
  end

  defp insert!(record) do
    Repo.insert!(%BearerToken{
      token_id: record["id"],
      verifier: record["verifier"],
      principal: record["principal"],
      scopes: record["scopes"],
      created_at: BearerTokens.timestamp(record["created_at"]),
      expires_at: BearerTokens.timestamp(record["expires_at"]),
      revoked_at: BearerTokens.timestamp(record["revoked_at"]),
      current_state: if(record["revoked_at"], do: "revoked", else: "active")
    })
  end

  defp update!(uid, token, record) do
    token
    |> Ecto.Changeset.change(
      verifier: record["verifier"],
      scopes: record["scopes"],
      expires_at: BearerTokens.timestamp(record["expires_at"])
    )
    |> Repo.update!()

    if record["revoked_at"] && token.current_state == "active" do
      {:ok, _, false} = BearerTokens.revoke(uid, token.token_id)
    end
  end

  @doc "A token and its record; fails the test on refusal."
  def token!(scopes, opts \\ []) do
    {:ok, token, record} = Token.new(Keyword.get(opts, :principal, "owner"), scopes, opts)
    {token, record}
  end

  @doc "Points the bearer verifier at `state` and `uid` until the test exits."
  def configure!(state, uid) do
    previous =
      {Application.fetch_env(:macus, :state_dir), Application.fetch_env(:macus, Macus.Auth)}

    Application.put_env(:macus, :state_dir, state)
    Application.put_env(:macus, Macus.Auth, owner_uid: uid)

    ExUnit.Callbacks.on_exit(fn ->
      {dir, auth} = previous
      restore(:state_dir, dir)
      restore(Macus.Auth, auth)
    end)
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:macus, key, value)
  defp restore(key, :error), do: Application.delete_env(:macus, key)
end
