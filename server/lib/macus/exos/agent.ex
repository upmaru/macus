defmodule Macus.ExOS.Agent do
  @moduledoc """
  What Macus signs for a caller with a bearer credential on `/mcp` or `/live`.

  The scopes come from the fixed table of the `exos-relay` requirement
  "Scopes signed for agents" and never from the token. The access is read from
  the store for every request (`Macus.Store.WorkloadRoutes.access/2`), so a
  token that was revoked, replaced or has expired since it was verified signs
  nothing. A route or topic outside the table is refused before a connection
  is opened, and so is every request while agents use the direct path.

  | exOS route | `:look_only` | `:changes` |
  | --- | --- | --- |
  | `GET /catalog`, `POST /catalog/search` | `incus.read` | and `incus.write` |
  | `POST /executions` | `executions.read`, `executions.submit`, `incus.read` | and `executions.mutate`, `incus.write` |
  | `GET /executions`, `GET /executions/{id}`, its events, joins of `executions:{id}` and `activity:{target}` | `executions.read` | the same |

  ## The owner

  exOS knows the owner as `macus:owner`. Only an entry point that
  authenticates the owner may sign that name, so a credential that carries it
  is refused here too, although none can be issued. `journal.read` shows every
  caller's work. It is for a view shown to the owner, like
  `approvals.decide` and `policy.*`, and none of them is in the table.

  ## Time to decide

  A submission that may contain a change can wait for the owner, so its signed
  deadline is five minutes, whatever the agent's call still has left. A
  look-only submission cannot wait for anyone and ends with the call.

  ## Without the reader key

  exOS seals what an agent sends to a key that only Macus can open. While the
  file of that key is missing or damaged (`Macus.ExOS.Identity.readable/2`),
  nothing but receipts is asked for, with the code `:reader_key_missing`. The
  receipts are not sealed.
  """

  alias Macus.{Configuration, Store}
  alias Macus.ExOS.{Client, Error, Identity}
  alias Macus.Store.WorkloadRoutes

  @owner "macus:owner"
  @api_version "1"
  @decision_ms 300_000
  # What exOS allows a clock to differ, by default.
  @skew_ms 30_000
  @receipts ["executions.read"]
  @execution ~r/\A\/executions\/[A-Za-z0-9_-]{1,128}(\/events)?\z/
  @topic ~r/\Aexecutions:[A-Za-z0-9_-]{1,128}\z/

  @doc "The owner's principal at exOS, which no bearer credential can have."
  @spec owner_principal() :: String.t()
  def owner_principal, do: @owner

  @doc """
  The latest time at which exOS can accept a change that is signed within the
  next `timeout_ms`. exOS takes an assertion for 30 seconds after its deadline,
  and its clock can be as much behind this one before it refuses them all.
  """
  @spec accepted_until(non_neg_integer()) :: DateTime.t()
  def accepted_until(timeout_ms),
    do: DateTime.add(DateTime.utc_now(), timeout_ms + @decision_ms + 2 * @skew_ms, :millisecond)

  @doc """
  Sends one request to exOS core for the holder of the token `token_id`, once
  (`Macus.ExOS.Client.request/4`). Options: `:timeout_ms`, the wait of the
  call, and `:target_id`, the target the agent named, if any.
  """
  @spec request(Client.t(), Configuration.t(), String.t(), map(), keyword()) ::
          {:ok, Client.Response.t()} | {:error, Error.t()}
  def request(client, state, token_id, %{method: method, path: path} = request, opts \\ []) do
    {target, opts} = Keyword.pop(opts, :target_id)

    with :ok <- target(client, target),
         {:ok, principal, access} <- access(state, token_id),
         {:ok, scopes} <- scopes(method, path, access),
         :ok <- if(scopes == @receipts, do: :ok, else: readable(client, state)) do
      # Only what the owner may have to approve outlives the call.
      lifetime = if "executions.mutate" in scopes, do: @decision_ms

      request =
        request
        |> Map.take([:method, :path, :headers, :body])
        |> Map.merge(%{api: :core, lifetime_ms: lifetime})

      Client.request(client, caller(principal, scopes), request, opts)
    end
  end

  @doc """
  The caller to sign for a join of `topic` (`Macus.ExOS.Channels`) by the
  holder of the token `token_id`.
  """
  @spec join(Client.t(), Configuration.t(), String.t(), String.t()) ::
          {:ok, Client.caller()} | {:error, Error.t()}
  def join(client, state, token_id, topic) do
    with {:ok, principal, _access} <- access(state, token_id),
         true <- topic == "activity:" <> client.target or Regex.match?(@topic, topic) do
      {:ok, caller(principal, @receipts)}
    else
      false -> refuse(:not_permitted)
      error -> error
    end
  end

  @doc """
  The principal of the holder of the token `token_id`, if it may ask for
  changes at exOS now. `request/5` asks the store again before it signs.
  """
  @spec changes(Client.t(), Configuration.t(), String.t(), term()) ::
          {:ok, String.t()} | {:error, Error.t()}
  def changes(client, state, token_id, target_id) do
    with :ok <- target(client, target_id),
         {:ok, principal, access} <- access(state, token_id) do
      cond do
        access != :changes -> refuse(:not_permitted)
        readable(client, state) != :ok -> refuse(:reader_key_missing)
        true -> {:ok, principal}
      end
    end
  end

  defp readable(client, state) do
    if Identity.readable(state, client.owner_uid) == :ok,
      do: :ok,
      else: refuse(:reader_key_missing)
  end

  defp target(_client, nil), do: :ok
  defp target(%{target: target}, target), do: :ok
  defp target(_client, _other), do: refuse(:other_target)

  # Fails closed: without the store nothing is known about the token.
  defp access(state, token_id) do
    case Store.run(state, fn -> WorkloadRoutes.access(token_id, DateTime.utc_now()) end) do
      {:ok, principal, access} when principal != @owner -> {:ok, principal, access}
      _ -> refuse(:not_permitted)
    end
  end

  defp scopes(method, path, access) do
    # The query is signed with the path and changes no scope.
    [route | _query] = String.split(path, "?", parts: 2)

    cond do
      {method, route} in [{"GET", "/catalog"}, {"POST", "/catalog/search"}] ->
        {:ok, operations(access)}

      {method, route} == {"POST", "/executions"} ->
        {:ok, submission(access) ++ operations(access)}

      method == "GET" and (route == "/executions" or Regex.match?(@execution, route)) ->
        {:ok, @receipts}

      true ->
        refuse(:not_permitted)
    end
  end

  defp operations(:look_only), do: ["incus.read"]
  defp operations(:changes), do: ["incus.read", "incus.write"]

  defp submission(:look_only), do: ["executions.submit" | @receipts]
  defp submission(:changes), do: ["executions.mutate" | submission(:look_only)]

  defp caller(principal, scopes),
    do: %{principal: principal, scopes: scopes, api_version: @api_version}

  defp refuse(code), do: {:error, %Error{code: code, outcome: :not_sent}}
end
