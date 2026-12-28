defmodule Macus.ExOS.Executions do
  @moduledoc """
  The catalog and execution routes of exOS for the holder of a token: an agent
  call, or a `/live` topic that shows the caller's activity.

  Every function signs for the holder of the session's token
  (`Macus.ExOS.Agent`) and ends at the deadline it is given, a value of
  `System.monotonic_time(:millisecond)`.

  ## Submitting

  `submit/3` sends the `POST /executions` of a dispatch, once. Nothing here
  sends it again, whatever happens to the answer. A dispatch from `dispatch/2`
  has an ID that no one has used. The same dispatch and input always make the
  same bytes (`body/2`), by which exOS knows a repeated request. exOS returns a
  result only in the first answer and does not keep it. `await/3` asks
  `GET /executions/{id}` until the execution has ended or the deadline is
  reached, so it can learn how an execution ended and never what it returned.
  Asking for the status starts nothing, so a failed question is asked again
  within the deadline.

  ## The snapshot

  `snapshot/2` reads what the caller may see on the target as of one journal
  sequence. It comes in pages, each asked for with its own assertion, and is
  returned only when all of them are read. exOS answers `snapshot_expired` when
  it cannot continue. The pages read so far are discarded then and the reading
  starts again, at most three times in all. The events of `activity:{target}`
  after the snapshot's sequence continue it (`event/1`).

  ## Failures

  A failure says what is known about the request:

    * `:not_sent`: exOS did not get it;
    * `:refused`: exOS answered that it does not take it (status 4xx);
    * `:unknown`: exOS may have acted on it. This includes every 5xx answer
      without an execution, because it does not say when exOS stopped. It also
      includes `execution_not_readable` and `execution_not_found` as the answer
      to a submission: the execution exists, and this caller may not read it.

  `execution_forbidden` as the answer to a submission says that exOS has
  recorded nothing under its dispatch ID. An earlier delivery of the same
  dispatch can still arrive until its own signed deadline has passed.

  ## Why nothing was submitted

  A receipt with the stage `not_submitted` has a `reason` beside it, one of
  `reasons/0`. Another one is left out, since its meaning is not known.
  """

  alias Macus.ExOS.{Agent, Client, Error}
  alias Macus.ExOS.Client.Response

  @open ["recorded", "running"]
  @first_pause_ms 100
  @longest_pause_ms 2_000
  @snapshot_attempts 3
  @unreadable ["execution_not_readable", "execution_not_found"]
  @reasons ~w(approval_denied expired not_permitted plan_refused provider_refused
              provider_unavailable limit_exceeded refusal_limit restarted)
  @id ~r/\A[A-Za-z0-9_-]{1,128}\z/
  @next ~r/\A[A-Za-z0-9._~-]{1,4096}\z/
  @max_sequence 9_007_199_254_740_991
  @code ~r/\A[a-z][a-z0-9_]{0,63}\z/

  @typedoc "Who asks, and the target the agent named, if any."
  @type session :: %{
          required(:client) => Client.t(),
          required(:state) => Macus.Configuration.t(),
          required(:token_id) => String.t(),
          optional(:target_id) => term()
        }

  @typedoc """
  `error` is exOS's error object without its code, as far as it sent one.
  """
  @type failure :: %{
          code: String.t(),
          outcome: :not_sent | :refused | :unknown,
          status: pos_integer() | nil,
          error: map()
        }

  @typedoc "exOS's receipt: all but its ID and stage are nil when it has none."
  @type receipt :: %{
          id: String.t(),
          stage: String.t(),
          reason: String.t() | nil,
          result: map() | nil,
          error: map() | nil
        }

  @typedoc "The stage of an execution since the journal sequence `sequence`."
  @type transition :: %{
          id: String.t(),
          stage: String.t(),
          reason: String.t() | nil,
          sequence: non_neg_integer()
        }

  @typedoc "What a submission has besides its input."
  @type dispatch :: %{
          required(:dispatch_id) => String.t(),
          required(:nonce) => String.t(),
          required(:operation) => String.t(),
          required(:contract_version) => String.t(),
          optional(atom()) => term()
        }

  @doc "The contract version of each operation that the caller may see."
  @spec versions(session(), integer()) ::
          {:ok, %{String.t() => String.t()}} | {:error, failure()}
  def versions(session, deadline) do
    with {:ok, body} <- get(session, "/catalog", deadline) do
      with %{"execution_api_versions" => apis, "operations" => operations} <- body,
           true <- is_list(apis) and "1" in apis and is_list(operations),
           versions =
             for(%{"operation_id" => id, "contract_version" => v} <- operations, do: {id, v}),
           true <- length(versions) == length(operations),
           true <- Enum.all?(versions, fn {id, v} -> is_binary(id) and is_binary(v) end),
           true <- versions == Enum.uniq_by(versions, &elem(&1, 0)) do
        {:ok, Map.new(versions)}
      else
        _ -> {:error, invalid_response()}
      end
    end
  end

  @doc "exOS's answer to a catalog search, with its complete contracts."
  @spec search(session(), String.t(), 1..10, integer()) ::
          {:ok, %{results: [map()], truncated: boolean()}} | {:error, failure()}
  def search(session, query, limit, deadline) do
    body = %{"nonce" => random(), "query" => query, "limit" => limit}

    with {:ok, body} <- exchange(session, "POST", "/catalog/search", body, deadline) do
      case body do
        %{"results" => results, "truncated" => truncated}
        when is_list(results) and is_boolean(truncated) ->
          {:ok, %{results: results, truncated: truncated}}

        _ ->
          {:error, invalid_response()}
      end
    end
  end

  @doc "A dispatch that no one has used."
  @spec dispatch(String.t(), String.t()) :: dispatch()
  def dispatch(operation, version),
    do: %{
      dispatch_id: random(),
      nonce: random(),
      operation: operation,
      contract_version: version
    }

  @doc "The body that submits one operation: always the same for the same call."
  @spec body(dispatch(), map()) :: binary()
  def body(dispatch, input) do
    step = %{
      "step_id" => "1",
      "operation_id" => dispatch.operation,
      "contract_version" => dispatch.contract_version,
      "input" => input
    }

    %{"dispatch_id" => dispatch.dispatch_id, "nonce" => dispatch.nonce, "steps" => [step]}
    |> ordered()
    |> Jason.encode!()
  end

  # Elixir gives a map with more than 32 keys no fixed order.
  defp ordered(%{} = map),
    do:
      map
      |> Enum.sort()
      |> Enum.map(fn {k, v} -> {k, ordered(v)} end)
      |> Jason.OrderedObject.new()

  defp ordered(list) when is_list(list), do: Enum.map(list, &ordered/1)
  defp ordered(value), do: value

  @doc "Submits a body of `body/2`, once."
  @spec submit(session(), binary(), integer()) :: {:ok, receipt()} | {:error, failure()}
  def submit(session, body, deadline) do
    with {:ok, status, answer} <- send_request(session, "POST", "/executions", body, deadline) do
      # A failed or denied execution has a receipt too, under an error status.
      with :error <- receipt(answer), do: {:error, status |> failure(answer) |> submitted()}
    end
  end

  defp submitted(%{code: code} = failure) when code in @unreadable,
    do: %{failure | outcome: :unknown}

  defp submitted(failure), do: failure

  @doc """
  Waits until the execution has ended, asking exOS for its status, and
  returns the last receipt that is known. Its stage says whether it ended.
  """
  @spec await(session(), receipt(), integer()) :: receipt()
  def await(session, receipt, deadline), do: await(session, receipt, deadline, @first_pause_ms)

  defp await(session, %{stage: stage} = receipt, deadline, pause) when stage in @open do
    if now() + pause < deadline do
      Process.sleep(pause)
      next = min(pause * 2, @longest_pause_ms)

      case status(session, receipt.id, deadline) do
        {:ok, newer} -> await(session, newer, deadline, next)
        {:error, %{outcome: :refused}} -> receipt
        {:error, _} -> await(session, receipt, deadline, next)
      end
    else
      receipt
    end
  end

  defp await(_session, receipt, _deadline, _pause), do: receipt

  defp status(session, id, deadline) do
    with {:ok, body} <- get(session, "/executions/" <> id, deadline) do
      case receipt(body) do
        {:ok, %{id: ^id} = receipt} -> {:ok, receipt}
        _ -> {:error, invalid_response()}
      end
    end
  end

  defp receipt(%{"execution_id" => id, "stage" => stage} = body)
       when is_binary(id) and is_binary(stage) do
    result = body["result"]
    error = body["error"]

    if Regex.match?(@id, id) and Regex.match?(@code, stage) and
         (is_nil(result) or is_map(result)) and (is_nil(error) or is_map(error)),
       do: {:ok, %{id: id, stage: stage, reason: reason(body), result: result, error: error}},
       else: :error
  end

  defp receipt(_body), do: :error

  defp reason(%{"stage" => "not_submitted", "reason" => reason}) when reason in @reasons,
    do: reason

  defp reason(_body), do: nil

  @doc "The caller's executions as of one sequence, from every page of the snapshot."
  @spec snapshot(session(), integer()) ::
          {:ok, %{sequence: non_neg_integer(), executions: [transition()]}} | {:error, failure()}
  def snapshot(session, deadline), do: snapshot(session, deadline, @snapshot_attempts)

  defp snapshot(session, deadline, attempts) do
    case pages(session, deadline, "/executions", nil, []) do
      {:error, %{code: "snapshot_expired"}} when attempts > 1 ->
        snapshot(session, deadline, attempts - 1)

      result ->
        result
    end
  end

  # `sequence` is that of the pages in `read`, or nil before the first.
  defp pages(session, deadline, path, sequence, read) do
    with {:ok, body} <- get(session, path, deadline) do
      case page(body) do
        {:ok, taken, _, _} when sequence not in [nil, taken] ->
          {:error, invalid_response()}

        {:ok, taken, executions, nil} ->
          {:ok, %{sequence: taken, executions: Enum.concat(Enum.reverse([executions | read]))}}

        {:ok, taken, executions, next} ->
          pages(session, deadline, "/executions?next=" <> next, taken, [executions | read])

        :error ->
          {:error, invalid_response()}
      end
    end
  end

  # `next` goes into a signed path, so only what exOS makes is taken. A caller
  # who signs `executions.read` alone is shown no approvals.
  defp page(%{"sequence" => sequence, "executions" => executions, "next" => next})
       when sequence in 0..@max_sequence and is_list(executions) do
    found =
      for body <- executions, {:ok, seen} <- [transition(body, "journal_sequence")], do: seen

    if length(found) == length(executions) and
         Enum.all?(found, &(&1.sequence <= sequence)) and
         (is_nil(next) or (is_binary(next) and Regex.match?(@next, next))),
       do: {:ok, sequence, found, next},
       else: :error
  end

  defp page(_body), do: :error

  @doc "The transition that an `execution` event of `activity:{target}` reports."
  @spec event(map()) :: {:ok, transition()} | :error
  def event(payload), do: transition(payload, "sequence")

  defp transition(body, field) do
    with {:ok, receipt} <- receipt(body),
         sequence when sequence in 0..@max_sequence <- body[field] do
      {:ok, receipt |> Map.take([:id, :stage, :reason]) |> Map.put(:sequence, sequence)}
    else
      _ -> :error
    end
  end

  @doc "Why a governed write can end as `not_submitted`."
  @spec reasons() :: [String.t()]
  def reasons, do: @reasons

  defp get(session, path, deadline), do: exchange(session, "GET", path, nil, deadline)

  defp exchange(session, method, path, body, deadline) do
    case send_request(session, method, path, body, deadline) do
      {:ok, 200, %{} = answer} -> {:ok, answer}
      {:ok, status, answer} -> {:error, failure(status, answer)}
      error -> error
    end
  end

  defp send_request(session, method, path, body, deadline) do
    request = %{
      method: method,
      path: path,
      headers: if(body, do: [{"content-type", "application/json"}], else: []),
      body: encode(body)
    }

    opts = [timeout_ms: max(deadline - now(), 0), target_id: session[:target_id]]

    case Agent.request(session.client, session.state, session.token_id, request, opts) do
      {:ok, %Response{status: status, body: body}} ->
        case Jason.decode(body) do
          {:ok, answer} -> {:ok, status, answer}
          {:error, _} -> {:ok, status, nil}
        end

      {:error, %Error{code: code, outcome: outcome}} ->
        {:error, %{code: Atom.to_string(code), outcome: outcome, status: nil, error: %{}}}
    end
  end

  defp encode(nil), do: ""
  defp encode(body) when is_binary(body), do: body
  defp encode(body), do: Jason.encode!(body)

  defp failure(status, %{"error" => %{"code" => code} = error}) when is_binary(code) do
    if Regex.match?(@code, code),
      do: %{
        code: code,
        outcome: outcome(status),
        status: status,
        error: Map.delete(error, "code")
      },
      else: %{invalid_response() | status: status, outcome: outcome(status)}
  end

  defp failure(status, _answer),
    do: %{invalid_response() | status: status, outcome: outcome(status)}

  defp outcome(status) when status in 400..499, do: :refused
  defp outcome(_status), do: :unknown

  defp invalid_response,
    do: %{code: "invalid_response", outcome: :unknown, status: nil, error: %{}}

  @doc "exOS's code of a receipt that has an error, if it is a well-formed one."
  @spec error_code(receipt()) :: String.t() | nil
  def error_code(%{error: %{"code" => code}}) when is_binary(code),
    do: if(Regex.match?(@code, code), do: code)

  def error_code(_receipt), do: nil

  # 128 random bits: a dispatch ID no one has used, or the nonce that keeps
  # the signed digest from confirming a guess at the body.
  defp random, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  defp now, do: System.monotonic_time(:millisecond)
end
