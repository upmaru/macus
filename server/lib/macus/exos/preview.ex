defmodule Macus.ExOS.Preview do
  @moduledoc """
  The sealed preview of one pending exOS create. No route calls this yet.

  Only the owner control router sets `macus_store`, after checking the peer
  UID. Its caller must obtain the item and the content response itself from
  exOS for this installation, never from the body of a control request.
  The process stays sensitive for the rest of the answer. Keep the result
  there and discard it after use, without logging or persisting any part.

  The approval ID of a governed write is its execution ID. The plan digest
  belongs to that pending item. Only exOS can compute it.
  """

  alias Macus.ExOS.Client.Response
  alias Macus.ExOS.{ReaderKey, Seal}
  alias Macus.Store
  alias Macus.Store.ExOSIdentity

  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/
  @digest ~r/\A[0-9a-f]{64}\z/
  @agent ~r/\Aagent:[a-z0-9][a-z0-9_-]{0,62}\z/
  @max_integer 9_007_199_254_740_991
  @unreadable {:error, :content_unreadable}

  @derive {Inspect, only: []}
  @enforce_keys [:execution_id, :step_id, :plan_sha256, :expires_at, :principal, :preview]
  defstruct @enforce_keys ++ [:comparison]

  @type t :: %__MODULE__{}
  @type reason :: :not_permitted | :content_removed | :reader_key_missing | :content_unreadable

  @doc "Opens one response from GET /journal/{sequence}/content. Sends nothing."
  @spec open(Plug.Conn.t(), map(), Response.t()) :: {:ok, t()} | {:error, reason()}
  def open(
        %Plug.Conn{
          path_info: ["control" | _],
          private: %{macus_store: %Store{} = store},
          req_headers: headers
        },
        item,
        reply
      ) do
    if Enum.any?(headers, fn {name, _} -> String.downcase(name, :ascii) == "authorization" end) do
      {:error, :not_permitted}
    else
      Process.flag(:sensitive, true)
      with :ok <- waiting(item), do: read(store, item, reply)
    end
  catch
    # Neither a decoder exception nor its arguments belong in the caller's logs.
    _, _ -> @unreadable
  end

  def open(_, _, _), do: {:error, :not_permitted}

  @doc "Whether a snapshot item still names one waiting create."
  @spec waiting?(term()) :: boolean()
  def waiting?(item), do: waiting(item) == :ok

  # Accept the snapshot and the operator event, which also has a stage.
  # Executions.body/2 submits exactly one step with this ID.
  defp waiting(
         %{
           "status" => "pending",
           "sequence" => sequence,
           "execution_id" => id,
           "approval_id" => id,
           "step_id" => "1",
           "operation_id" => "incus_instance_create",
           "contract_version" => "1",
           "expires_at" => expiry,
           "plan_sha256" => hash
         } = item
       )
       when sequence in 1..@max_integer and expiry in 1..@max_integer do
    if map_size(Map.delete(item, "stage")) == 9 and
         Map.get(item, "stage", "awaiting_approval") == "awaiting_approval" and
         matches?(id, @uuid) and matches?(hash, @digest) and fresh?(expiry),
       do: :ok,
       else: @unreadable
  end

  defp waiting(_), do: @unreadable

  defp read(_, _, %Response{status: 410, body: body}) do
    case decode(body) do
      %{"error" => %{"code" => "journal_content_removed"}} -> {:error, :content_removed}
      _ -> @unreadable
    end
  end

  defp read(store, %{"sequence" => sequence} = item, %Response{status: 200, body: body}) do
    with %{
           "sequence" => ^sequence,
           "content" => %{"id" => id, "key_id" => key, "length" => length} = ref,
           "content_sha256" => digest,
           "sealed" => sealed
         } = response
         when map_size(response) == 4 and map_size(ref) == 3 and
                length in 1..4_194_304 and is_binary(sealed) <- decode(body),
         true <- matches?(id, @uuid) and matches?(key, @digest),
         true <- Base.encode16(:crypto.hash(:sha256, sealed), case: :lower) == digest,
         {:ok, host, pair} <- reader(store, key),
         {:ok, bytes} when byte_size(bytes) == length <-
           Seal.open(pair, "journal/#{host}/#{id}", sealed),
         {:ok, result} <- bind(decode(bytes), item),
         true <- fresh?(result.expires_at) do
      {:ok, result}
    else
      {:error, :reader_key_missing} = missing -> missing
      _ -> @unreadable
    end
  end

  defp read(_, _, _), do: @unreadable

  defp reader(%Store{state: state, uid: uid}, id) do
    Store.run(state, fn ->
      with %{current_state: "installed", host_id: host} <- ExOSIdentity.host(),
           true <- ExOSIdentity.host_id?(host),
           %{current_state: status} when status in ["current", "retired"] <-
             ExOSIdentity.reader_key(id),
           {:ok, key} <- ReaderKey.load(state, uid, id) do
        {:ok, host, key.pair}
      else
        {:error, :missing} -> {:error, :reader_key_missing}
        _ -> @unreadable
      end
    end)
  end

  # The gateway and target are fixed by Macus.ExOS.Identity. Neither comes
  # from the agent or from the content response.
  defp bind(
         %{
           "gateway" => "macus",
           "target" => "local",
           "principal" => principal,
           "approval_id" => id,
           "operation_id" => operation,
           "contract_version" => version,
           "effects" => "destructive",
           "expires_at" => expires,
           "preview" => preview
         } = shown,
         %{
           "execution_id" => id,
           "operation_id" => operation,
           "contract_version" => version,
           "expires_at" => expires
         } = item
       ) do
    if map_size(Map.delete(shown, "comparison")) == 9 and matches?(principal, @agent) and
         comparison?(shown) and create?(preview) do
      {:ok,
       %__MODULE__{
         execution_id: id,
         step_id: item["step_id"],
         plan_sha256: item["plan_sha256"],
         expires_at: expires,
         principal: principal,
         preview: preview,
         comparison: shown["comparison"]
       }}
    else
      @unreadable
    end
  end

  defp bind(_, _), do: @unreadable

  # The optional comparison is evidence for the owner. No proposed limits
  # are applied here.
  defp comparison?(%{
         "comparison" =>
           %{
             "normal" => normal,
             "inside" => inside,
             "asks_because" => reasons,
             "differs" => differences,
             "use" => use,
             "suggested" => suggestion
           } = comparison
       }) do
    map_size(comparison) == 6 and is_boolean(inside) and
      (is_nil(normal) or is_map(normal)) and (is_nil(suggestion) or is_map(suggestion)) and
      reasons != [] and names?(reasons) and is_list(differences) and
      Enum.all?(differences, &is_map/1) and is_map(use)
  end

  defp comparison?(shown), do: not Map.has_key?(shown, "comparison")

  defp create?(
         %{
           "type" => "container",
           "project" => project,
           "name" => name,
           "description" => description,
           "start" => start,
           "ephemeral" => ephemeral,
           "image" => %{"remote" => remote, "fingerprint" => fingerprint} = image,
           "profiles" => profiles,
           "networks" => networks,
           "config" => config,
           "devices" => devices,
           "restricted" => %{"config" => keys, "devices" => names} = restricted,
           "omitted" => %{"config" => hidden, "devices" => omitted} = omitted_fields
         } = preview
       )
       when map_size(preview) == 13 and map_size(image) == 2 and map_size(restricted) == 2 and
              map_size(omitted_fields) == 2 and is_boolean(start) and is_boolean(ephemeral) and
              is_binary(description) and is_map(devices) and is_map(omitted) do
    names?([project, name, remote]) and matches?(fingerprint, @digest) and
      Enum.all?([profiles, networks, keys, names], &names?/1) and visible?(config, hidden) and
      Enum.all?(devices, fn {device, values} -> visible?(values, Map.get(omitted, device, [])) end) and
      Enum.all?(Map.keys(omitted), &Map.has_key?(devices, &1))
  end

  defp create?(_), do: false

  defp visible?(values, hidden) do
    is_map(values) and Enum.all?(values, fn {_, value} -> is_binary(value) end) and
      names?(hidden) and not Enum.any?(hidden, &Map.has_key?(values, &1))
  end

  defp names?(names), do: is_list(names) and Enum.all?(names, &(is_binary(&1) and &1 != ""))
  defp matches?(text, pattern), do: is_binary(text) and Regex.match?(pattern, text)
  defp fresh?(expires), do: System.os_time(:millisecond) < expires

  # A normal map decoder would silently choose one of two conflicting keys.
  defp decode(bytes) when is_binary(bytes) and byte_size(bytes) <= 16 * 1_048_576 do
    case Jason.decode(bytes, objects: :ordered_objects, strings: :copy) do
      {:ok, value} -> unique(value)
      _ -> :error
    end
  end

  defp decode(_), do: :error

  defp unique(%Jason.OrderedObject{values: pairs}) do
    Enum.reduce(pairs, %{}, fn {key, value}, map ->
      if Map.has_key?(map, key), do: throw(:ambiguous)
      Map.put(map, key, unique(value))
    end)
  end

  defp unique(list) when is_list(list), do: Enum.map(list, &unique/1)

  defp unique(value) when is_number(value) and value not in -@max_integer..@max_integer,
    do: throw(:invalid_number)

  defp unique(value), do: value
end
