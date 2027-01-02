defmodule Macus.MCP.ExOS do
  @moduledoc """
  `search` and `execute` while agents reach Incus through exOS
  (`Macus.MCP.Route`).

  Macus's own operations, the `macus` cassette, stay local. One of them exists on
  this route alone: `macus_project_request` (`Macus.MCP.ProjectRequest`). The cassette
  `opsmaru_incus` belongs to exOS: Macus neither searches its own copy nor
  runs it with its own executors, also when exOS does not answer.

  ## Which operations

  Only the three instance reads and `incus_instance_create` are forwarded.
  exOS decides whether the caller may run them. Every other operation is
  `not_found` without a request, and does not appear in a search.

  ## Reads

  To exOS a read is a submission, so it is sent once
  (`Macus.ExOS.Executions`). exOS returns the data only in the answer to it.
  If that answer is lost, or an execution ends later, the data is gone: the
  error says so, that nothing was changed, and that calling again is safe. That
  call is a new submission.

  A call that reaches its limit names the execution once exOS has accepted it,
  whatever Macus was waiting for.

  ## Creates

  A create needs an `idempotency_key` in its input, which a search shows in the
  operation's schema. Macus binds it to a dispatch before it sends anything
  (`Macus.Store.WorkloadDispatches`) and takes it out of the input. The same
  call with the same key sends the same dispatch again, byte for byte, and exOS
  answers with the execution that it has. So an agent repeats its call after a
  lost answer and to see how the create ended. Macus never repeats it itself. A
  changed call under a used key is refused.

  exOS starts a create only after the owner approved it, for which there are up
  to five minutes. The call does not wait that long: it answers with the
  execution and its stage, and claims no success. Macus has no way yet for the
  owner to approve one.

  Nor is one sent for a project that Macus still opens (`Macus.Access.Opening`).

  A create without a project is not sent and binds no key. The answer names
  `macus_project_request`.

  A create that exOS did not submit has a reason, and each reason its own text.
  If exOS refuses a create, Macus says that nothing was created only when no
  other delivery of it can still be accepted.

  ## Search

  exOS is asked for every search and nothing is kept. `macus_project_request` and
  the host results come first, then those of exOS in its order. exOS needs a query of at most
  256 bytes and 16 words, has no tags and returns at most 10 results. A
  search that it cannot take, or does not answer, still returns the host
  results, with exOS under `"unavailable"`.

  The joined answer keeps the limits of tama-dex, which each source keeps only
  for itself: 1024 characters for a description and 64 KiB in all. Input schemas
  are left out first, then results, both from the end, so those of exOS go
  before those of the host.

  ## Configuration

  `config :macus, Macus.MCP.ExOS, client: {module, function, args}` names a
  function that returns `{:ok, %Macus.ExOS.Client{}}`. No release sets it yet.
  Without it every request here is `exos_unavailable`.
  """

  alias Macus.ExOS.{Agent, Client, Executions}
  alias Macus.MCP.{CallLimit, ProjectRequest}
  alias Macus.Store
  alias Macus.Store.{DispatchSecret, WorkloadDispatches}

  @cassette "opsmaru_incus"
  @host "macus"
  @reads ["incus_instance_get", "incus_instance_list", "incus_instance_state_get"]
  @create "incus_instance_create"
  @project_request ProjectRequest.operation()
  @forwarded [@create | @reads]
  # A write never ends as `denied`, so that says nothing about a create.
  @ended ["failed", "indeterminate", "not_submitted"]
  @max_key 256
  @search_limit 10
  @default_limit 5
  @max_description 1024
  @answer_bytes 64 * 1024
  # A search waits less than a call, since it has local results to return.
  @search_ms 10_000
  # `dispatched: true` alone reads like an uncertain write.
  @harmless "Nothing was changed, and calling again is safe."
  @repeat "Repeat this call with the same idempotency_key and input"
  @unreadable "Macus has lost the key that opens exOS's records, and the owner has to decide first."
  @new_key "Another try needs a new idempotency_key."

  @doc "The operations that are forwarded to exOS."
  @spec forwarded() :: [String.t()]
  def forwarded, do: @forwarded

  @doc "The `search` tool on this route."
  @spec search(map(), TamaMCP.Context.t(), GenServer.server()) :: map()
  def search(arguments, context, index \\ Macus.Dex.index()) do
    case Macus.MCP.search(host_only(arguments), context, index) do
      %{"results" => found, "truncated" => truncated} ->
        # Asked only to check the arguments when the caller wants exOS alone.
        host = if arguments["cassette"] == @cassette, do: [], else: found
        truncated = truncated and host != []

        {host, rest} =
          Enum.split(ProjectRequest.search(arguments, context) ++ host, wanted(arguments))

        truncated = truncated or rest != []

        arguments
        |> ask(context)
        |> case do
          {:ok, results, more} ->
            %{"results" => host ++ results, "truncated" => truncated or more}

          :not_asked ->
            %{"results" => host, "truncated" => truncated}

          {:unavailable, reason} ->
            %{"results" => host, "truncated" => truncated, "unavailable" => [reason]}
        end
        |> fit()

      error ->
        error
    end
  end

  defp fit(%{"results" => results} = answer) do
    if results == [] or byte_size(Jason.encode!(answer)) <= @answer_bytes do
      answer
    else
      # The last result that still has its schema, counted from the end.
      case results |> Enum.reverse() |> Enum.find_index(&is_map_key(&1, "input_schema")) do
        nil ->
          fit(%{answer | "results" => Enum.drop(results, -1), "truncated" => true})

        index ->
          fit(%{answer | "results" => List.update_at(results, -1 - index, &without_schema/1)})
      end
    end
  end

  defp without_schema(result),
    do: result |> Map.delete("input_schema") |> Map.put("schema_omitted", true)

  # The index also holds Macus's own copy of the Incus operations.
  defp host_only(%{"cassette" => cassette} = arguments) when cassette != @cassette, do: arguments
  defp host_only(%{} = arguments), do: Map.put(arguments, "cassette", @host)
  defp host_only(arguments), do: arguments

  defp ask(arguments, context) do
    cond do
      Map.get(arguments, "cassette", @cassette) != @cassette -> :not_asked
      Map.get(arguments, "source", @cassette) != @cassette -> :not_asked
      Map.get(arguments, "tags", []) != [] -> unavailable("unsupported_filter")
      is_nil(arguments["query"]) -> unavailable("invalid_search")
      true -> ask_exos(arguments, context)
    end
  end

  defp ask_exos(arguments, context) do
    limit = min(CallLimit.call_ms(), @search_ms)

    asked =
      CallLimit.run(limit, fn ->
        with {:ok, session} <- session(context),
             # The most exOS returns: some may be operations Macus does not forward.
             {:ok, %{results: hits, truncated: more}} <-
               Executions.search(session, arguments["query"], @search_limit, deadline(limit)) do
          case Enum.split(
                 for(%{"operation_id" => id} = hit <- hits, id in @forwarded, do: hit),
                 wanted(arguments)
               ) do
            {hits, rest} -> {translate(hits, arguments), more or rest != []}
          end
        end
      end)

    case asked do
      {:ok, {{:ok, results}, more}} -> {:ok, results, more}
      {:ok, {:error, %{code: "not_permitted"}}} -> :not_asked
      {:ok, {:error, %{code: "invalid_search"}}} -> unavailable("invalid_search")
      {:ok, {:error, %{code: code}}} -> unavailable("exos_unavailable", code)
      {:ok, {:invalid, _more}} -> unavailable("exos_unavailable", "invalid_response")
      :timeout -> unavailable("exos_unavailable", "timeout")
      :ended -> unavailable("exos_unavailable", "route_changing")
    end
  end

  defp wanted(arguments), do: Map.get(arguments, "limit", @default_limit)

  defp translate(hits, arguments) do
    results = Enum.map(hits, &result(&1, Map.get(arguments, "include_schemas", true)))
    if :invalid in results, do: :invalid, else: {:ok, results}
  end

  # exOS's contract in the form of a tama-dex result. exOS has no summary, tags
  # or cassette version, and none is made up.
  defp result(
         %{
           "operation_id" => id,
           "description" => description,
           "input_schema" => %{} = schema,
           "permissions" => permissions,
           "effects" => effects
         } = hit,
         schemas?
       )
       when is_binary(description) and is_list(permissions) and is_binary(effects) do
    if Enum.all?(permissions, &is_binary/1) do
      description = describe(description, hit["usage"])

      base = %{
        "cassette" => @cassette,
        "cassette_version" => nil,
        "operation_id" => id,
        "source" => @cassette,
        "summary" => "",
        "description" => String.slice(description, 0, @max_description),
        "description_truncated" => String.length(description) > @max_description,
        "tags" => [],
        "scopes" => permissions,
        "destructive" => effects == "destructive",
        "deprecated" => false,
        "confirmation" => nil,
        "bounds" => %{}
      }

      if schemas?, do: Map.put(base, "input_schema", keyed(id, schema)), else: base
    else
      :invalid
    end
  end

  defp result(_hit, _schemas?), do: :invalid

  # The key is Macus's own field, so exOS's contract does not have it.
  defp keyed(@create, schema) do
    key = %{
      "type" => "string",
      "minLength" => 1,
      # In characters, so it allows more than the check, which counts bytes.
      "maxLength" => @max_key,
      "description" =>
        "Your name for this request, at most #{@max_key} bytes in UTF-8. Repeat the call with the same key and input to see its state. Use a new key for every other request. Put no secret in it, and derive it from none."
    }

    schema
    |> Map.update("properties", %{"idempotency_key" => key}, &Map.put(&1, "idempotency_key", key))
    |> Map.update("required", ["idempotency_key"], &(&1 ++ ["idempotency_key"]))
  end

  defp keyed(_operation, schema), do: schema

  defp describe(description, usage) when is_binary(usage), do: description <> "\n\n" <> usage
  defp describe(description, _usage), do: description

  defp unavailable(code, reason \\ nil) do
    message =
      case if(reason == "reader_key_missing", do: reason, else: code) do
        "reader_key_missing" ->
          "exOS was not searched. #{@unreadable}"

        "invalid_search" ->
          "exOS was not searched. It needs a query of 1 to 16 words and at most 256 bytes."

        "unsupported_filter" ->
          "exOS was not searched. Its operations have no tags. Search without tags."

        "exos_unavailable" ->
          "exOS did not answer, so its operations are missing here. Try again shortly."
      end

    entry = %{"source" => @cassette, "code" => code, "message" => message}
    {:unavailable, if(reason in [nil, code], do: entry, else: Map.put(entry, "reason", reason))}
  end

  @doc "The `execute` tool on this route."
  @spec execute(map(), TamaMCP.Context.t(), GenServer.server()) :: map()
  def execute(arguments, context, index \\ Macus.Dex.index())

  def execute(
        %{"cassette" => @cassette, "operation_id" => operation, "input" => %{} = input} = call,
        context,
        _index
      )
      when map_size(call) == 3 do
    limit = CallLimit.call_ms()

    # Ends a little before the call is ended, so that the answer can say what
    # is known about the execution.
    deadline = deadline(limit - min(1_000, div(limit, 10)))

    # The call can still be ended first, for example while Macus waits for its
    # store. So `forward/5` hands over what it knows as soon as exOS accepted.
    {caller, ref} = {self(), make_ref()}
    accepted = &send(caller, {ref, &1})
    ended = CallLimit.run(limit, fn -> forward(operation, input, context, deadline, accepted) end)

    known =
      receive do
        {^ref, answer} -> answer
      after
        0 -> unknown(operation, "timeout", nil)
      end

    case ended do
      {:ok, response} -> response
      :timeout -> known
      :ended -> ended_by_owner(operation, known)
    end
  end

  def execute(%{"steps" => steps} = arguments, context, index) when is_list(steps) do
    cond do
      Enum.any?(steps, &match?(%{"cassette" => @cassette}, &1)) ->
        error("not_batchable", "Incus operations run one at a time. Nothing was run.")

      Enum.any?(steps, &ProjectRequest.named?/1) ->
        ProjectRequest.alone()

      true ->
        local(arguments, context, index)
    end
  end

  def execute(%{"cassette" => @host, "operation_id" => @project_request} = call, context, _index),
    do: ProjectRequest.execute(call, context)

  def execute(arguments, context, index), do: local(arguments, context, index)

  # Macus's own executor only, whatever the index holds.
  defp local(arguments, context, index),
    do: Macus.MCP.execute(arguments, context, index, Map.take(Macus.MCP.executors(), [@host]))

  defp forward(operation, input, context, deadline, accepted) when operation in @reads do
    {target, input} = Map.pop(input, "target_id")

    with :ok <- without_key(input),
         {:ok, session} <- session(context),
         session = Map.put(session, :target_id, target),
         {:catalog, {:ok, versions}} <- {:catalog, Executions.versions(session, deadline)},
         {:ok, version} <- Map.fetch(versions, operation),
         body = operation |> Executions.dispatch(version) |> Executions.body(input),
         {:ok, receipt} <- Executions.submit(session, body, deadline) do
      accepted.(answer(receipt, operation, session))
      session |> Executions.await(receipt, deadline) |> answer(operation, session)
    else
      :error -> not_found()
      {:refused, response} -> response
      # Nothing was submitted, whatever became of the question.
      {:catalog, {:error, failure}} -> not_submitted(%{failure | outcome: :not_sent})
      {:error, %{outcome: :unknown} = failure} -> unknown(operation, failure.code, nil)
      {:error, failure} -> not_submitted(failure)
    end
  end

  defp forward(@create, input, context, deadline, accepted) do
    {target, input} = Map.pop(input, "target_id")
    {key, input} = Map.pop(input, "idempotency_key")

    with {:unread, {:ok, session}} <- {:unread, session(context)},
         session = Map.put(session, :target_id, target),
         {:unread, {:ok, principal}} <- {:unread, may_change(session)},
         :ok <- with_key(key),
         :ok <- with_project(input),
         {:unread, {:ok, secret}} <- {:unread, secret(session)},
         {:unread, {:ok, found}} <- {:unread, find(session, principal, key)},
         :ok <- opened(session, principal, input, found),
         session = Map.put(session, :secret, secret),
         {:ok, seen, dispatch, body} <- bind(found, session, principal, key, input, deadline),
         {:unread, {:ok, delivery}} <- {:unread, deliver(session, dispatch, deadline)} do
      case Executions.submit(session, body, deadline) do
        {:ok, receipt} ->
          accepted.(answer(receipt, @create, session))
          session |> Executions.await(receipt, deadline) |> answer(@create, session)

        # exOS has recorded nothing under this dispatch.
        {:error, %{outcome: :refused, code: "execution_forbidden"} = failure} ->
          forbidden(failure, settled?(session, delivery))

        {:error, %{code: "execution_not_readable"} = failure} ->
          unreadable(failure)

        # Any other refused repetition says nothing about the first request.
        {:error, failure} when seen == :bound or failure.outcome == :unknown ->
          unknown(@create, failure.code, nil)

        {:error, %{outcome: :refused, status: 400} = failure} ->
          needs_new_key(failure)

        {:error, failure} ->
          unsent(failure)
      end
    else
      :error -> not_found()
      {:refused, answer} -> answer
      {:unread, {:error, failure}} -> unsent(failure)
    end
  end

  defp forward(_operation, _input, _context, _deadline, _accepted), do: not_found()

  defp with_key(key) when is_binary(key) and byte_size(key) in 1..@max_key, do: :ok

  defp with_key(_key),
    do:
      {:refused,
       error(
         "invalid_input",
         "#{@create} needs an idempotency_key of 1 to #{@max_key} bytes. Nothing was run."
       )}

  defp with_project(%{"project" => project}) when project not in [nil, ""], do: :ok

  defp with_project(_input),
    do:
      {:refused,
       error(
         "invalid_input",
         "#{@create} needs a project, so this call was not sent. Run #{@project_request} in the cassette #{@host} to ask for yours or to find its name.",
         %{"code" => "project_required"}
       )}

  # exOS can allow it a moment before the project is open. Only the agent that is to have
  # it learns that, and no other one that Macus opens something.
  defp opened(session, principal, %{"project" => project}, found) do
    waits? = is_binary(project) and waits?(session, principal, project)

    cond do
      waits? == false ->
        :ok

      waits? == :unknown ->
        {:unread, {:error, not_sent("store_unavailable")}}

      found ->
        {:unread, {:error, not_sent("project_not_ready")}}

      true ->
        {:refused,
         error(
           "not_ready",
           "Macus does not have this project ready, so this call was not sent. Run #{@project_request} in the cassette #{@host} to see when it is.",
           %{"code" => "project_not_ready"}
         )}
    end
  end

  defp waits?(session, principal, project) do
    with {:error, _} <-
           Store.run(session.state, fn -> Macus.Access.Members.waits?(principal, project) end),
         do: :unknown
  end

  defp may_change(session) do
    with {:error, %{code: code}} <-
           Agent.changes(session.client, session.state, session.token_id, session.target_id),
         do: {:error, not_sent(Atom.to_string(code))}
  end

  defp secret(session) do
    with {:error, reason} <- DispatchSecret.fetch(session.state, session.uid),
         do: {:error, not_sent("dispatch_secret_#{reason}")}
  end

  defp find(session, principal, key) do
    target = session.client.target

    case Store.run(session.state, fn -> WorkloadDispatches.find(principal, target, key) end) do
      {:error, :store_unavailable} -> {:error, not_sent("store_unavailable")}
      found -> {:ok, found}
    end
  end

  # Written before the request is sent, so that no later call overlooks it.
  defp deliver(session, dispatch, deadline) do
    until = Agent.accepted_until(max(deadline - System.monotonic_time(:millisecond), 0))

    with {:error, _} <-
           Store.run(session.state, fn -> WorkloadDispatches.deliver(dispatch, until) end),
         do: {:error, not_sent("store_unavailable")}
  end

  # A store that cannot tell leaves it open.
  defp settled?(session, delivery),
    do: Store.run(session.state, fn -> WorkloadDispatches.settled?(delivery) end) == true

  defp forbidden(failure, true),
    do:
      error(
        "not_found",
        "exOS does not allow this, and does not say why. Nothing was created. A changed call needs a new idempotency_key.",
        Map.put(others(failure.error), "code", failure.code)
      )

  defp forbidden(failure, false) do
    message =
      "exOS does not allow this call, but another one with this idempotency_key may still reach it. " <>
        "It is not known yet whether an instance is created. #{@repeat} in some minutes to find out."

    dispatched(message, failure.code)
  end

  defp unreadable(failure),
    do:
      dispatched(
        "exOS has this request, but this caller may no longer read how it ended. " <>
          "It is not known whether the instance was created. " <>
          "Ask the owner before you ask for it again with a new key.",
        failure.code
      )

  defp dispatched(message, code),
    do:
      "dispatch_failed"
      |> error(message, %{"code" => code})
      |> put_in(["error", "dispatched"], true)

  # The changed call is another request, and the key stays bound to this one.
  defp needs_new_key(failure) do
    failure
    |> not_submitted()
    |> update_in(
      ["error", "message"],
      &(sentence(&1) <>
          " This idempotency_key stays bound to this call, so use a new one for a changed call.")
    )
  end

  # Of one call only. Another call with the same key can have sent the request
  # before, or at the same time.
  defp unsent(%{code: code} = failure) when code in ["not_permitted", "other_target"],
    do: not_submitted(failure)

  defp unsent(%{outcome: :refused} = failure),
    do:
      unsent(
        sentence("exOS did not accept this call: #{said(failure.error) || failure.code}"),
        others(failure.error),
        failure.code
      )

  # Repeating it finds nothing out until the owner has acted.
  defp unsent(%{outcome: :not_sent, code: "reader_key_missing" = code}),
    do:
      error(
        "not_ready",
        "This call was not sent. #{@unreadable} Another call with this idempotency_key may have been. #{@repeat} after that to find out.",
        %{"code" => "exos_unavailable", "reason" => code}
      )

  defp unsent(%{code: code}),
    do: unsent("This call was not sent.", %{"reason" => code}, "exos_unavailable")

  defp unsent(what, details, code) do
    message =
      "#{what} Another call with this idempotency_key may have been. #{@repeat} shortly to find out."

    error("not_ready", message, Map.put(details, "code", code))
  end

  # A key that is bound keeps its contract version, so the bytes stay the same
  # when exOS offers a new one.
  defp bind(%{} = dispatch, session, _principal, _key, input, _deadline),
    do: same(:bound, dispatch, session.secret, input)

  defp bind(nil, session, principal, key, input, deadline) do
    with {:catalog, {:ok, versions}} <- {:catalog, Executions.versions(session, deadline)},
         {:ok, version} <- Map.fetch(versions, @create) do
      dispatch = Executions.dispatch(@create, version)
      digest = DispatchSecret.digest(session.secret, Executions.body(dispatch, input))
      dispatch = Map.merge(dispatch, %{body_hmac: digest, secret_id: session.secret.id})
      target = session.client.target

      # Another call with this key may have been faster.
      bound =
        Store.run(session.state, fn ->
          WorkloadDispatches.bind(principal, target, key, dispatch)
        end)

      case bound do
        {:error, _} -> {:unread, {:error, not_sent("store_unavailable")}}
        {seen, dispatch} -> same(seen, dispatch, session.secret, input)
      end
    else
      :error -> :error
      {:catalog, {:error, failure}} -> {:unread, {:error, %{failure | outcome: :not_sent}}}
    end
  end

  # With another secret nothing can be said about this call.
  defp same(_seen, %{secret_id: id}, %{id: other}, _input) when id != other do
    message =
      "Macus can no longer tell whether this is the request that it has for this idempotency_key, so it sent nothing. " <>
        "It is not known whether the instance was created. " <>
        "Look for it with incus_instance_list before you ask for it again with a new key."

    {:refused, dispatched(message, "dispatch_secret_changed")}
  end

  defp same(seen, dispatch, secret, input) do
    body = Executions.body(dispatch, input)

    if DispatchSecret.digest(secret, body) == dispatch.body_hmac,
      do: {:ok, seen, dispatch, body},
      else:
        {:refused,
         error(
           "invalid_input",
           "This idempotency_key belongs to another request, so this one was not sent. Use a new key for it.",
           %{"code" => "idempotency_key_used"}
         )}
  end

  # exOS refuses both names inside an input. A read cannot be recovered with a
  # key, because exOS does not keep its result.
  defp without_key(input) do
    if is_map_key(input, "idempotency_key"),
      do: {:refused, error("invalid_input", "A read takes no idempotency_key. Nothing was run.")},
      else: :ok
  end

  defp answer(%{stage: "succeeded"} = receipt, @create, session) do
    # Only the first answer has the result.
    result =
      receipt.result ||
        %{"message" => "The instance was created. Read it with incus_instance_get."}

    created(result, receipt, session)
  end

  defp answer(%{stage: "succeeded", result: %{} = result}, operation, _session),
    do: operation |> fields() |> Map.put("result", result)

  # Ended later than exOS answered, so the result was never sent.
  defp answer(%{stage: "succeeded"} = receipt, operation, session),
    do: unknown(operation, "result_not_kept", governance(receipt, session))

  # The stage and its reason say more about the instance than exOS's words.
  defp answer(%{stage: stage} = receipt, @create, session) when stage in @ended,
    do: failed(ended(receipt, @create), receipt, @create, session)

  defp answer(%{stage: stage} = receipt, operation, session)
       when operation != @create and stage in ["denied" | @ended] do
    message = if stage != "indeterminate", do: said(receipt.error || %{})
    failed(message || ended(receipt, operation), receipt, operation, session)
  end

  # Still running at the end of the call, or in a stage Macus does not know.
  defp answer(receipt, @create, session),
    do: created(%{"message" => pending(receipt.stage)}, receipt, session)

  defp answer(receipt, operation, session),
    do: unknown(operation, "not_finished", governance(receipt, session))

  defp failed(message, receipt, operation, session) do
    kind = Executions.error_code(receipt) || receipt.stage

    error =
      %{"kind" => kind, "message" => message, "governance" => governance(receipt, session)}
      |> with_details(receipt.error || %{})

    operation
    |> fields()
    |> Map.merge(%{"operation_error" => %{"error" => error}, "dispatched" => true})
  end

  defp created(result, receipt, session),
    do:
      @create
      |> fields()
      |> Map.put("result", Map.put(result, "governance", governance(receipt, session)))

  defp pending("recorded"),
    do:
      "Nothing has been created yet. exOS prepares this and then asks the owner to approve it. #{@repeat} to see its state."

  defp pending("awaiting_approval"),
    do:
      "Nothing has been created yet. The owner has to approve this first, within five minutes of the first call. #{@repeat} to see its state."

  # `running`, and every stage that this version of Macus does not know.
  defp pending(_stage),
    do:
      "The instance may have been created, and Macus does not know how this ended. #{@repeat} to see its state."

  defp ended(%{stage: "not_submitted", reason: reason}, @create),
    do: "#{why(reason)} Nothing was created. #{@new_key}"

  defp ended(%{stage: "failed"}, @create),
    do:
      "The create failed. Look with incus_instance_list whether it left an instance before you ask for it again."

  defp ended(%{stage: "indeterminate"}, @create),
    do:
      "It is not known whether the instance was created. Look for it with incus_instance_list before you ask for it again. " <>
        "If you cannot read that project any more, ask the owner."

  defp ended(%{stage: "denied"}, _read), do: "exOS did not allow this. Nothing was read."
  defp ended(%{stage: "not_submitted"}, _read), do: "exOS did not start this. Nothing was read."
  defp ended(_receipt, _read), do: "exOS could not complete the read. " <> @harmless

  # One text for each reason of `Macus.ExOS.Executions.reasons/0`.
  defp why("approval_denied"),
    do: "The owner refused this, so ask for it again only if they agree."

  defp why("expired"), do: "This was not approved and started in time."
  defp why("not_permitted"), do: "exOS does not allow this, and does not say why."

  defp why("plan_refused"),
    do: "exOS cannot plan this, for example because the image does not exist."

  defp why("provider_refused"), do: "It was refused before it had any effect."
  defp why("provider_unavailable"), do: "exOS could not reach Incus."
  defp why("limit_exceeded"), do: "Too many requests of this caller wait for an approval."
  defp why("refusal_limit"), do: "exOS holds too much content of this caller's refused requests."
  defp why("restarted"), do: "exOS restarted before this was started."
  defp why(nil), do: "exOS did not start this."

  defp fields(operation),
    do: %{"cassette" => @cassette, "operation_id" => operation, "source" => @cassette}

  defp governance(receipt, session) do
    governance = %{
      "execution_id" => receipt.id,
      "stage" => receipt.stage,
      "target_id" => session.client.target
    }

    if receipt.reason, do: Map.put(governance, "reason", receipt.reason), else: governance
  end

  defp not_submitted(%{code: "other_target"}),
    do:
      error("invalid_input", "This Macus does not run the target in target_id. Nothing was run.")

  defp not_submitted(%{code: "not_permitted"}), do: not_found()

  defp not_submitted(%{outcome: :not_sent, code: "reader_key_missing" = code}),
    do:
      error("not_ready", "Nothing was run. #{@unreadable}", %{
        "code" => "exos_unavailable",
        "reason" => code
      })

  defp not_submitted(%{outcome: :refused, code: "execution_forbidden" = code}),
    do:
      error(
        "not_found",
        "exOS does not allow this, and does not say why. Nothing was run.",
        %{"code" => code}
      )

  # exOS's own refusal of this submission.
  defp not_submitted(%{outcome: :refused, code: code, status: status, error: error}) do
    kind = if status == 400, do: "invalid_input", else: "not_ready"
    message = said(error) || "exOS did not accept this. Nothing was run."
    error(kind, message, Map.put(others(error), "code", code))
  end

  defp not_submitted(%{code: code}) do
    details = %{"code" => "exos_unavailable"}
    details = if code == "exos_unavailable", do: details, else: Map.put(details, "reason", code)

    error("not_ready", "exOS is not available. Nothing was run. Try again shortly.", details)
  end

  defp not_found, do: error("not_found", "No such operation is available to this caller.")

  # The owner takes agents off exOS, so repeating the call finds nothing out.
  defp ended_by_owner(operation, known) do
    message =
      "The owner is changing how agents reach instances, so Macus ended this call. " <>
        if(operation in @reads,
          do: "Nothing was changed.",
          else:
            "It is not known whether the instance was created. Ask the owner before you ask for it again."
        )

    # What exOS had accepted, wherever that answer names it.
    execution =
      get_in(known, ["error", "details", "execution"]) || get_in(known, ["result", "governance"])

    details = %{"code" => "route_changing"}
    details = if execution, do: Map.put(details, "execution", execution), else: details

    "dispatch_failed"
    |> error(message, details)
    |> put_in(["error", "dispatched"], true)
  end

  defp unknown(@create, code, _governance),
    do:
      dispatched(
        "It is not known whether exOS has this request. #{@repeat} to find out. It creates at most one instance.",
        code
      )

  defp unknown(_read, code, governance) do
    message =
      case code do
        "result_not_kept" ->
          "The read ended after exOS had answered, and exOS keeps no results."

        "not_finished" ->
          "The read had not ended when the call did, and exOS keeps no results."

        code when code in ["execution_not_readable", "execution_not_found"] ->
          "exOS does not give this caller the result. The read may have run."

        _ ->
          "No complete answer from exOS. The read may have run."
      end

    details = %{"code" => code}
    details = if governance, do: Map.put(details, "execution", governance), else: details

    error = error("dispatch_failed", message <> " " <> @harmless, details)
    put_in(error, ["error", "dispatched"], true)
  end

  defp error(kind, message, details \\ %{}) do
    error = %{"kind" => kind, "dispatched" => false, "message" => message}
    %{"error" => if(details == %{}, do: error, else: Map.put(error, "details", details))}
  end

  # exOS's own words and fields, such as the projects to choose from.
  defp said(%{"message" => message}) when is_binary(message) and message != "",
    do: String.slice(message, 0, 256)

  defp said(_error), do: nil

  # exOS ends some of its messages with a period.
  defp sentence(text), do: String.trim_trailing(text, ".") <> "."

  defp others(error), do: Map.drop(error, ["code", "message", "retryable"])

  defp with_details(operation_error, error) do
    case others(error) do
      others when others == %{} -> operation_error
      others -> Map.put(operation_error, "details", others)
    end
  end

  # The token's ID comes from its verifier, never from the request.
  # `Macus.ExOS.Agent` reads its access from the store. Without `incus.read` a
  # token has none, which is known before anything is asked.
  defp session(context) do
    with %{"token_id" => token_id} when is_binary(token_id) <- context.claims || %{},
         true <- "incus.read" in (context.scopes || []) do
      with {:ok, state, uid} <- Macus.Auth.owner(),
           {:ok, %Client{} = client} <- client() do
        {:ok, %{client: client, state: state, uid: uid, token_id: token_id}}
      else
        _ -> {:error, not_sent("exos_unavailable")}
      end
    else
      _ -> {:error, not_sent("not_permitted")}
    end
  end

  @doc "The configured exOS client, which `/live` uses too (`Macus.Live.Activity`)."
  @spec client() :: {:ok, Client.t()} | :error | {:error, term()}
  def client do
    case Application.get_env(:macus, __MODULE__, [])[:client] do
      {module, function, args} -> apply(module, function, args)
      nil -> :error
    end
  end

  defp not_sent(code), do: %{code: code, outcome: :not_sent, status: nil, error: %{}}

  defp deadline(ms), do: System.monotonic_time(:millisecond) + ms
end
