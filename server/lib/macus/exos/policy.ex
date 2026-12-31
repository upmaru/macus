defmodule Macus.ExOS.Policy do
  @moduledoc """
  Reads exOS's deployment policy and replaces its owner grants, signed as the
  owner (`GET /policy` and `PUT /policy/owner-grants`).

  exOS replaces the whole owner grants document at once. `replace/3` sends one
  once and says whether exOS has it, has not taken it, or whether that is not
  known. It never sends it again.

  The policy belongs to the host. So these requests name the host as their
  target, and both documents name it too (`host/1`). Grants and approvers name
  the target agents use. exOS refuses a policy request for that target with
  `policy_wrong_target`.
  """

  alias Macus.ExOS.{Agent, Client, Error, OwnerGrants}
  alias Macus.ExOS.Client.Response

  @max_bytes 262_144
  @max_items 256
  @namespace ~r/\A[A-Za-z0-9_][A-Za-z0-9._-]{0,254}\z/
  @reader %{
    "principals" => ~r/\A[A-Za-z0-9._:@\/+-]{1,256}\z/,
    "targets" => ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  }
  @approver Map.merge(@reader, %{
              "operations" => ~r/\A[a-z][a-z0-9_.-]{0,127}\z/,
              "namespaces" => @namespace
            })
  @code ~r/\A[a-z][a-z0-9_]{0,63}\z/

  @typedoc """
  The policy as exOS reports it to the owner. It is in force only while
  `status` is `"active"`. `revision` is 0 and `digest`
  and `document` are nil without owner grants. `not_permitted` has the IDs of
  the grants that the baseline does not allow any more.
  """
  @type t :: %{
          status: String.t() | nil,
          baseline: map(),
          revision: non_neg_integer(),
          digest: String.t() | nil,
          document: map() | nil,
          not_permitted: [String.t()]
        }

  @typedoc """
  `:not_sent` when nothing left this Mac, `:refused` with exOS's code, or
  `:unknown`.
  """
  @type failure :: {:not_sent | :refused | :unknown, String.t()}

  @doc "The ID that the policy documents and the requests about them name as their target."
  @spec host(Client.t()) :: String.t()
  def host(%Client{audience: host}), do: host

  @doc "The policy exOS has."
  @spec read(Client.t(), non_neg_integer()) :: {:ok, t()} | {:error, failure()}
  def read(client, timeout_ms) do
    with :invalid_policy <- report(client, timeout_ms),
         do: {:error, {:unknown, "invalid_response"}}
  end

  @doc """
  Like `read/2`, but distinguishes a complete reply that Macus cannot read
  from a transport error, which can also have the code `invalid_response`.
  """
  @spec report(Client.t(), non_neg_integer()) ::
          {:ok, t()} | :invalid_policy | {:error, failure()}
  def report(client, timeout_ms) do
    with {:ok, body} <- send_request(client, "GET", "/policy", "policy.read", "", timeout_ms),
         {:ok, policy} <- parse(body, host(client)) do
      if current_fields?(policy.baseline) and
           (is_nil(policy.document) or current_fields?(policy.document)),
         do: {:ok, policy},
         else: :invalid_policy
    end
  end

  @doc "Sends `document` as the new owner grants, once."
  @spec replace(Client.t(), map(), non_neg_integer()) :: :ok | {:error, failure()}
  def replace(client, document, timeout_ms) do
    with {:ok, body} <- checked(document), do: put(client, document, body, timeout_ms)
  end

  @doc "Checks the fields and the exact bytes exOS would receive, without sending."
  @spec checked(map()) :: {:ok, binary()} | {:error, failure()}
  def checked(%{"approvers" => entries}) when length(entries) > @max_items,
    do: {:error, {:not_sent, "policy_selector_limit"}}

  def checked(%{"operator_readers" => entries}) when length(entries) > @max_items,
    do: {:error, {:not_sent, "policy_selector_limit"}}

  def checked(%{"grants" => entries}) when length(entries) > @max_items,
    do: {:error, {:not_sent, "policy_grant_limit"}}

  def checked(document) do
    if current_fields?(document) do
      body = OwnerGrants.encode(document)

      if byte_size(body) <= @max_bytes,
        do: {:ok, body},
        else: {:error, {:not_sent, "policy_too_large"}}
    else
      {:error, {:not_sent, "policy_malformed"}}
    end
  end

  # We keep other entries across replacements. Never carry an old field forward
  # or mistake it for an empty grant. Only grants may omit namespaces.
  defp current_fields?(%{"grants" => grants} = document) when is_list(grants) do
    length(grants) <= @max_items and Enum.all?(grants, &grant?/1) and
      selectors?(Map.get(document, "approvers", []), @approver) and
      selectors?(Map.get(document, "operator_readers", []), @reader)
  end

  defp current_fields?(_), do: false

  defp grant?(grant) do
    is_map(grant) and not Map.has_key?(grant, "projects") and
      values?(Map.get(grant, "namespaces", []), @namespace)
  end

  defp selectors?(entries, fields) do
    is_list(entries) and length(entries) <= @max_items and
      Enum.all?(entries, fn entry ->
        is_map(entry) and map_size(entry) == map_size(fields) and
          Enum.all?(fields, fn {name, pattern} -> values?(entry[name], pattern) end)
      end)
  end

  defp values?(values, pattern) do
    is_list(values) and length(values) <= @max_items and
      Enum.all?(values, &(is_binary(&1) and Regex.match?(pattern, &1))) and
      Enum.uniq(values) == values
  end

  defp put(client, document, body, timeout_ms) do
    path = "/policy/owner-grants"
    expected = {document["revision"], OwnerGrants.digest(document)}

    with {:ok, answer} <- send_request(client, "PUT", path, "policy.write", body, timeout_ms) do
      case answer do
        %{"result" => result, "revision" => revision, "digest" => digest}
        when result in ["activated", "unchanged"] and {revision, digest} == expected ->
          :ok

        _ ->
          {:error, {:unknown, "invalid_response"}}
      end
    end
  end

  defp send_request(client, method, path, scope, body, timeout_ms) do
    caller = %{principal: Agent.owner_principal(), scopes: [scope], api_version: "1"}
    headers = if body == "", do: [], else: [{"content-type", "application/json"}]
    request = %{api: :core, method: method, path: path, headers: headers, body: body}
    client = %{client | target: host(client)}

    case Client.request(client, caller, request, timeout_ms: timeout_ms) do
      {:ok, %Response{status: status, body: body}} -> answer(status, decode(body))
      {:error, %Error{code: code, outcome: outcome}} -> {:error, {outcome, to_string(code)}}
    end
  end

  defp answer(200, body), do: {:ok, body}
  # Only a refusal says that nothing changed.
  defp answer(status, body) when status in 400..499, do: {:error, {:refused, code(body)}}
  defp answer(_status, body), do: {:error, {:unknown, code(body)}}

  defp code(%{"error" => %{"code" => code}}) when is_binary(code),
    do: if(Regex.match?(@code, code), do: code, else: "invalid_response")

  defp code(_body), do: "invalid_response"

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, value} -> value
      {:error, _} -> nil
    end
  end

  # An owner gets both documents. Anyone else gets none, or a refusal.
  defp parse(%{"target" => target, "baseline" => %{"document" => %{} = baseline}} = body, target) do
    status = body["status"]

    case body["owner_grants"] do
      nil ->
        {:ok,
         %{
           status: status,
           baseline: baseline,
           revision: 0,
           digest: nil,
           document: nil,
           not_permitted: []
         }}

      %{
        "revision" => revision,
        "digest" => digest,
        "document" => %{"grants" => grants} = document
      } =
          current
      when is_integer(revision) and is_binary(digest) and is_list(grants) ->
        excess = for %{"entry" => "grants/" <> id} <- List.wrap(current["not_permitted"]), do: id

        {:ok,
         %{
           status: status,
           baseline: baseline,
           revision: revision,
           digest: digest,
           document: document,
           not_permitted: excess
         }}

      _ ->
        :invalid_policy
    end
  end

  defp parse(%{"baseline" => nil}, _target), do: {:error, {:refused, "policy_incomplete"}}

  defp parse(%{"target" => other}, target) when other != target,
    do: {:error, {:refused, "policy_wrong_target"}}

  defp parse(_body, _target), do: :invalid_policy
end
