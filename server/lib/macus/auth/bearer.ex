defmodule Macus.Auth.Bearer do
  @moduledoc """
  Verifies Macus bearer credentials against the server store
  (`Macus.Store.BearerToken`), with records as described in
  `Macus.Auth.Token`.

  A token verifies when its record exists, its secret matches the verifier
  (constant-time; a missing ID costs the same), its state is `active`, its
  expiry (if any) is in the future at the moment of the request, and its
  scopes are all Macus scopes. Expiry is checked here on every request, so a
  late expiry job (`Macus.Store.Expiry`) never extends a token. Nothing
  verifies while the store is not running. The result is the identity
  `Macus.MCP.Authorization` turns into a decision; the owner key is
  `Macus.Auth.owner_key/1` of the configured owner.

  ## Cache

  Records are cached in memory per state and token ID. Every token
  transition calls `invalidate/0`, which advances a generation; a cached
  record read under an older generation is ignored, so a revocation applies
  to the next request even if a verification was reading the store while it
  committed. `last_used_at` is written at most once a minute per token, as
  an ordinary update outside eventful, because it is not a state change.

  Configuration: the running gateway's state and owner when serving, else
  `config :macus, :state_dir` and `config :macus, Macus.Auth, owner_uid:
  uid` (`Macus.Auth.owner/0`).
  """

  use GenServer

  alias Macus.{Auth, Configuration, Store}
  alias Macus.Auth.Token
  alias Macus.Store.{BearerToken, BearerTokens}

  @table __MODULE__.Cache
  @touch_ms 60_000
  # Compared when no record matches, so a missing ID costs the same.
  @absent_verifier String.duplicate("0", 64)

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    :ets.insert(@table, {:generation, 0})
    {:ok, nil}
  end

  @doc "Advances the cache generation, so no earlier read is used again."
  @spec invalidate() :: :ok
  def invalidate do
    :ets.update_counter(@table, :generation, 1)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Verifies `token`. Returns `{:ok, %{principal, owner_key, scopes,
  expires_at, claims, credential}}` or `{:error, :invalid_token}`; the
  reason never says which check failed. `credential` is the
  `Macus.Auth.Streams` key that keeps the request's streams tied to this
  record.
  """
  @spec verify(term()) :: {:ok, map()} | {:error, :invalid_token}
  def verify(token) do
    now = DateTime.utc_now()

    with {:ok, id, secret} <- Token.parse(token),
         {:ok, state, uid} <- config(),
         {:ok, record} <- lookup(state, id),
         {:ok, record} <- match(record, secret),
         {:ok, expires_at} <- current(record, now),
         true <- Token.scopes?(record["scopes"]) do
      touch(state, id, now)

      {:ok,
       %{
         principal: record["principal"],
         owner_key: Auth.owner_key(uid),
         scopes: record["scopes"],
         expires_at: expires_at,
         claims: %{"token_id" => id},
         credential: {:bearer, id, record["verifier"], record["scopes"]}
       }}
    else
      _ -> {:error, :invalid_token}
    end
  end

  defp lookup(state, id) do
    key = {Configuration.gateway_dir(state), id}
    generation = generation()

    case cached(key) do
      {^generation, record} ->
        if Store.repo(state), do: {:ok, record}, else: :error

      _ ->
        case Store.run(state, fn -> BearerTokens.get(id) end) do
          %BearerToken{} = token ->
            record = BearerTokens.to_map(token, verifier: true)
            cache(key, generation, record)
            {:ok, record}

          nil ->
            {:ok, nil}

          {:error, _} = error ->
            error
        end
    end
  rescue
    _ -> :error
  end

  defp generation do
    case :ets.lookup(@table, :generation) do
      [{:generation, generation}] -> generation
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp cached(key) do
    case :ets.lookup(@table, {:record, key}) do
      [{_, generation, record}] -> {generation, record}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp cache(_key, nil, _record), do: :ok

  defp cache(key, generation, record) do
    :ets.insert(@table, {{:record, key}, generation, record})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # At most one write a minute per token; a failed write never fails the
  # request.
  defp touch(state, id, now) do
    key = {:touched, Configuration.gateway_dir(state), id}
    clock = System.monotonic_time(:millisecond)

    due =
      case :ets.lookup(@table, key) do
        [{_, at}] -> clock - at >= @touch_ms
        [] -> true
      end

    if due do
      :ets.insert(@table, {key, clock})
      Store.run(state, fn -> BearerTokens.touch(id, now) end)
    end

    :ok
  rescue
    _ -> :ok
  end

  defp match(record, secret) do
    expected = if record, do: record["verifier"], else: @absent_verifier

    if Plug.Crypto.secure_compare(Token.verifier(secret), expected) and record,
      do: {:ok, record},
      else: :error
  end

  @doc """
  Every record of the configured state keyed by ID, with verifiers, for
  `Macus.Auth.Streams`; `{:error, reason}` when the store is unavailable.
  """
  @spec records() :: {:ok, %{String.t() => map()}} | {:error, term()}
  def records do
    with {:ok, state, _uid} <- config(),
         tokens when is_list(tokens) <- Store.run(state, &BearerTokens.list/0) do
      {:ok, Map.new(tokens, &{&1.token_id, BearerTokens.to_map(&1, verifier: true)})}
    else
      :error -> {:error, :unconfigured}
      {:error, _} = error -> error
    end
  end

  @doc "Whether a record is active, unrevoked and unexpired at `now`."
  @spec current?(map(), DateTime.t()) :: boolean()
  def current?(record, now), do: match?({:ok, _}, current(record, now))

  defp current(%{"state" => "active", "revoked_at" => nil, "expires_at" => nil}, _now),
    do: {:ok, nil}

  defp current(%{"state" => "active", "revoked_at" => nil, "expires_at" => expires}, now) do
    with {:ok, at, 0} <- DateTime.from_iso8601(expires),
         :gt <- DateTime.compare(at, now) do
      {:ok, at}
    else
      _ -> :error
    end
  end

  defp current(_record, _now), do: :error

  @doc false
  def config, do: Auth.owner()
end
