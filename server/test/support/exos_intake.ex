defmodule Macus.TestSupport.ExOSIntake do
  @moduledoc """
  exOS's catalog and execution intake, as a handler for
  `Macus.TestSupport.ExOSRouter`. It is a fixture and no evidence about a real
  exOS.

  The rules are those of upmaru/exos at commit
  `0d6b4792c8cc80cc857555bb88f33c2ba36e9d6f`:

    * the catalog: `docs/catalog.md`, `lib/exos/catalog.ex`,
      `lib/exos/web/catalog_controller.ex`;
    * the intake, its receipts and status codes: `docs/execution-intake.md`,
      `lib/exos/executions.ex`, `lib/exos/executions/submission.ex`,
      `lib/exos/web/execution_controller.ex` and its test;
    * the refusals: `lib/exos/admission/error.ex`;
    * the three instance reads, which exOS has specified and not built: the
      change `add-governed-incus-providers`, "Governed instance reads" and
      "One project per read".

  exOS does not say yet which status `project_required` and `result_too_large`
  have, nor in which field the first names the projects. Here they are failed
  executions, with the projects in `projects`. Macus must not depend on either.

  A create follows the requirement "Governed writes at the intake" at commit
  `2907257894ef03ae7efde2b8863ea046ab02ebda`, which exOS has specified and not
  built: it needs all four scopes and a project, and
  waits for `decide/2`, which stands for the owner. exOS does not say yet how a
  decision reaches it, nor which stage a waiting execution shows. That stage is
  the option `:waiting`, by default the name in its design, `"awaiting_approval"`.

  `submitted`, a process, is told of every new execution that was not denied.
  """

  use Agent

  alias Opsmaru.Incus.Operations.Composite

  @reads ~w(incus_instance_get incus_instance_list incus_instance_state_get)
  @result_limit 256 * 1024
  @response_limit 65_536
  @intake ~w(executions.read executions.submit)

  @doc """
  Options: `:submitted`; `:run`, the provider, a function of the operation
  and input that returns `{:ok, result}`, `{:error, code}` or `{:error, code,
  fields}`; `:projects`, those the policy allows (`["agents"]`); `:answer`:

    * `:whole`, the receipt with its result;
    * `:lost`, no answer after the operation ran;
    * `{:late, n}`, an execution that still runs for `n` questions.
  """
  def start_link(opts) do
    defaults = %{
      submitted: nil,
      run: fn _operation, _input ->
        {:ok, %{"items" => [], "count" => 0, "truncated" => false}}
      end,
      projects: ["agents"],
      answer: :whole,
      waiting: "awaiting_approval",
      created: [],
      offered: contracts(),
      executions: %{},
      submissions: []
    }

    Agent.start_link(fn -> Map.merge(defaults, Map.new(opts)) end)
  end

  @doc "Changes options while it runs."
  def set(intake, opts), do: Agent.update(intake, &Map.merge(&1, Map.new(opts)))

  @doc "Removes an operation from the catalog and from execution."
  def withdraw(intake, operation),
    do: Agent.update(intake, &%{&1 | offered: Map.delete(&1.offered, operation)})

  @doc """
  Ends every create that waits: the owner's `:approve` or `:deny`, or
  `:expire`, or after an approval `:fail` and `:lose`, an unknown outcome.
  """
  def decide(intake, decision) do
    Agent.update(intake, fn state ->
      waiting = for {key, %{waits: true} = execution} <- state.executions, do: {key, execution}

      Enum.reduce(waiting, state, fn {key, execution}, state ->
        state = put_in(state.executions[key], Map.merge(execution, decided(decision)))

        if decision == :approve,
          do: %{state | created: [execution.input | state.created]},
          else: state
      end)
    end)
  end

  defp decided(:approve), do: %{waits: false, stage: "succeeded", code: "ok"}
  defp decided(:deny), do: %{waits: false, stage: "denied", code: "approval_denied"}
  defp decided(:expire), do: %{waits: false, stage: "not_submitted", code: "deadline_exceeded"}

  defp decided(:fail), do: %{waits: false, stage: "failed", code: "native"}
  defp decided(:lose), do: %{waits: false, stage: "indeterminate", code: "outcome_unknown"}

  @doc "The input of every create that Incus got, oldest first."
  def created(intake), do: Agent.get(intake, &Enum.reverse(&1.created))

  @doc "Every new execution, oldest first."
  def submissions(intake), do: Agent.get(intake, &Enum.reverse(&1.submissions))

  def handler(intake), do: fn request -> serve(intake, request) end

  defp serve(intake, %{claims: claims, method: method, path: path, body: body}) do
    case {method, path} do
      {"GET", "/catalog"} ->
        versioned(claims, [nil, "1"], fn -> catalog(intake, claims) end)

      {"POST", "/catalog/search"} ->
        versioned(claims, ["1"], fn -> search(intake, claims, body) end)

      {"POST", "/executions"} ->
        submit(intake, claims, body)

      {"GET", "/executions/" <> rest} when rest != "" ->
        versioned(claims, ["1"], fn -> status(intake, claims, rest) end)

      _ ->
        refuse(404, "unknown_route", "no ExOS context serves this path")
    end
  end

  defp versioned(claims, versions, fun) do
    if claims["api_version"] in versions,
      do: fun.(),
      else: json(400, %{error: %{code: "unsupported_execution_api", retryable: false}})
  end

  # The catalog

  defp catalog(intake, claims) do
    operations =
      for contract <- visible(intake, claims),
          do: Map.take(contract, [:operation_id, :contract_version])

    json(200, %{execution_api_versions: ["1"], operations: operations})
  end

  defp search(intake, claims, body) do
    {nonce, body} = body |> Jason.decode!() |> Map.pop("nonce")
    limit = Map.get(body, "limit", 5)

    with true <- nonce?(nonce),
         %{"query" => query} when is_binary(query) and byte_size(query) <= 256 <- body,
         [] <- Map.keys(body) -- ["query", "limit"],
         terms = ~r/[\p{L}\p{N}\p{Co}]+/u |> Regex.scan(query) |> List.flatten(),
         true <- length(terms) in 1..16 and is_integer(limit) and limit in 1..10 do
      found = Enum.filter(visible(intake, claims), &matches?(&1, terms))
      fit(Enum.take(found, limit), length(found) > limit)
    else
      _ -> json(400, %{error: %{code: "invalid_search", retryable: false}})
    end
  end

  defp fit(results, truncated) do
    answer = %{results: results, truncated: truncated}

    if byte_size(Jason.encode!(answer)) <= @response_limit or results == [],
      do: json(200, answer),
      else: fit(Enum.drop(results, -1), true)
  end

  # exOS searches the ID, description, usage and input fields by prefix.
  defp matches?(contract, terms) do
    fields = contract.input_schema["properties"] |> Map.keys()
    text = Enum.join([contract.operation_id, contract.description, contract.usage | fields], " ")
    words = text |> String.downcase() |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)

    Enum.all?(terms, fn term ->
      Enum.any?(words, &String.starts_with?(&1, String.downcase(term)))
    end)
  end

  defp visible(intake, claims) do
    for {_id, contract} <- Enum.sort(Agent.get(intake, & &1.offered)),
        contract.permissions -- claims["scopes"] == [],
        do: contract
  end

  # The intake

  defp submit(intake, claims, body) do
    with {:ok, dispatch, step} <- parse(Jason.decode!(body)),
         {_, "1"} <- {:api, claims["api_version"]},
         {_, []} <- {:scopes, @intake -- claims["scopes"]},
         :ok <- project(Agent.get(intake, & &1), claims, step) do
      key = {claims["gateway"], dispatch}

      case Agent.get(intake, & &1.executions[key]) do
        nil -> create(intake, claims, key, step, body)
        execution -> recover(execution, claims, body)
      end
    else
      {:api, _} ->
        refuse(400, "unsupported_execution_api", "unsupported version or enrollment mode")

      {:scopes, _} ->
        refuse(403, "execution_forbidden", "execution access denied")

      :error ->
        refuse(400, "invalid_submission", "expected one execution step")

      # exOS does not say which status and code this has.
      :project_refused ->
        refuse(404, "operation_not_available", "operation is not available")

      {:project_required, projects} ->
        error = %{code: "project_required", message: "name one of the projects"}

        json(400, %{error: Map.merge(error, %{retryable: false, projects: projects, more: false})})
    end
  end

  # The project of a write is never chosen for the caller.
  defp project(state, claims, %{"operation_id" => id, "input" => input}) do
    contract = state.offered[id]

    cond do
      contract == nil or contract.effects != "destructive" -> :ok
      ["executions.mutate" | contract.permissions] -- claims["scopes"] != [] -> :ok
      not is_map_key(input, "project") -> {:project_required, state.projects}
      input["project"] in state.projects -> :ok
      true -> :project_refused
    end
  end

  defp parse(%{"dispatch_id" => dispatch, "nonce" => nonce, "steps" => [step]} = body)
       when map_size(body) == 3 and map_size(step) == 4 do
    with %{"step_id" => id, "operation_id" => op, "contract_version" => v, "input" => %{} = input} <-
           step,
         true <- Enum.all?([dispatch, id, op, v], &identifier?/1) and nonce?(nonce),
         false <- is_map_key(input, "target_id") or is_map_key(input, "idempotency_key") do
      {:ok, dispatch, step}
    else
      _ -> :error
    end
  end

  defp parse(_body), do: :error

  defp create(intake, claims, key, step, body) do
    state = Agent.get(intake, & &1)
    outcome = decide(state, claims, step)

    execution =
      Map.merge(outcome, %{
        id: uuid(),
        principal: claims["principal"],
        target: claims["target"],
        deadline: claims["deadline"],
        step_id: step["step_id"],
        input: step["input"],
        digest: :crypto.hash(:sha256, body),
        questions: 0
      })

    ran? = outcome.stage != "denied"

    submission = %{
      principal: claims["principal"],
      operation: step["operation_id"],
      input: step["input"]
    }

    Agent.update(intake, fn state ->
      state = put_in(state.executions[key], Map.delete(execution, :result))
      if ran?, do: %{state | submissions: [submission | state.submissions]}, else: state
    end)

    if ran? and state.submitted, do: send(state.submitted, {:submitted, step["operation_id"]})

    case state.answer do
      :whole -> receipt(execution)
      :lost -> :close
      {:late, _} when ran? -> receipt(running(execution))
      {:late, _} -> receipt(execution)
    end
  end

  defp recover(execution, claims, body) do
    if execution.principal == claims["principal"] and execution.target == claims["target"] and
         execution.digest == :crypto.hash(:sha256, body),
       do: receipt(execution),
       else: refuse(409, "dispatch_conflict", "dispatch ID is unavailable")
  end

  defp decide(state, claims, %{
         "operation_id" => id,
         "contract_version" => version,
         "input" => input
       }) do
    contract = state.offered[id]

    cond do
      is_nil(contract) or contract.contract_version != version ->
        denied("unavailable")

      contract.permissions -- claims["scopes"] != [] ->
        denied("unavailable")

      Map.keys(input) -- Map.keys(contract.input_schema["properties"]) != [] ->
        denied("invalid_input")

      # `executions.mutate` stands for a dispatch that has its approval.
      contract.effects == "destructive" and "executions.mutate" not in claims["scopes"] ->
        denied("approval_required")

      contract.effects == "destructive" ->
        %{stage: state.waiting, code: nil, waits: true}

      true ->
        read(state, id, input)
    end
  end

  defp read(%{projects: projects, run: run}, id, input) do
    case input["project"] || projects do
      [project] -> ran(run.(id, Map.put(input, "project", project)))
      [_ | _] -> Map.put(denied("project_required"), :fields, %{projects: projects})
      project -> if project in projects, do: ran(run.(id, input)), else: denied("unavailable")
    end
  end

  defp ran({:ok, result}) do
    if byte_size(Jason.encode!(result)) <= @result_limit,
      do: %{stage: "succeeded", code: "ok", result: result},
      else: %{stage: "failed", code: "result_too_large"}
  end

  defp ran({:error, code}), do: %{stage: "failed", code: code}
  defp ran({:error, code, fields}), do: %{stage: "failed", code: code, fields: fields}

  defp denied(code), do: %{stage: "denied", code: code}

  # Status

  defp status(intake, claims, rest) do
    case String.split(rest, "/events", parts: 2) do
      [id] -> show(intake, claims, id)
      # No test reads an event yet.
      [_id, _query] -> json(200, %{events: [], after: 0, more: false})
    end
  end

  defp show(intake, claims, id) do
    execution =
      Agent.get_and_update(intake, fn state ->
        case Enum.find(state.executions, fn {_key, e} -> e.id == id end) do
          nil ->
            {nil, state}

          {key, execution} ->
            execution = %{execution | questions: execution.questions + 1}
            {{execution, state.answer}, put_in(state.executions[key], execution)}
        end
      end)

    cond do
      "executions.read" not in claims["scopes"] ->
        refuse(403, "execution_forbidden", "execution access denied")

      is_nil(execution) or elem(execution, 0).principal != claims["principal"] ->
        refuse(404, "execution_not_found", "execution not found")

      true ->
        {execution, answer} = execution

        case answer do
          {:late, n} when execution.questions <= n -> receipt(running(execution), 200)
          _ -> receipt(execution, 200)
        end
    end
  end

  defp running(execution),
    do: execution |> Map.merge(%{stage: "running", code: nil}) |> Map.drop([:result, :fields])

  defp receipt(execution, status \\ nil) do
    body = %{
      execution_id: execution.id,
      stage: execution.stage,
      deadline: execution.deadline,
      journal_sequence: 7,
      steps: [%{step_id: execution.step_id, stage: execution.stage}],
      correlation_id: execution.id
    }

    body =
      case execution do
        %{result: result} ->
          Map.put(body, :result, result)

        %{code: code} when code in [nil, "ok"] ->
          body

        %{code: code} ->
          Map.put(
            body,
            :error,
            Map.merge(%{code: code, retryable: false}, execution[:fields] || %{})
          )
      end

    json(status || status(execution.code), body)
  end

  defp status(code) when code in [nil, "ok"], do: 202
  defp status("invalid_input"), do: 400
  defp status("approval_required"), do: 403
  defp status(code) when code in ["unavailable", "not_found"], do: 404
  defp status("limit_exceeded"), do: 429
  defp status("reader_key_unavailable"), do: 503
  defp status(_code), do: 500

  @doc "A refusal without a receipt."
  def refuse(status, code, message),
    do: json(status, %{error: %{code: code, message: message, retryable: status == 503}})

  defp json(status, body),
    do:
      {status, [{"content-type", "application/json"}, {"cache-control", "no-store"}],
       Jason.encode!(body)}

  defp nonce?(value), do: is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9_-]{22,128}\z/, value)
  defp identifier?(id), do: is_binary(id) and Regex.match?(~r/\A[A-Za-z0-9._:-]{1,128}\z/, id)

  defp uuid do
    <<a::binary-size(8), b::binary-size(4), c::binary-size(4), d::binary-size(4), e::binary>> =
      Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    Enum.join([a, b, c, d, e], "-")
  end

  # The contracts are those of the locked `opsmaru_incus`, as exOS has planned.
  # The last two are not for Macus to forward yet, or at all.
  defp contracts do
    incus =
      for {_path, item} <- Composite.openapi()["paths"],
          {_method, %{"operationId" => id} = op} <- item,
          id in ["incus_instance_create" | @reads],
          into: %{} do
        effects = if id in @reads, do: "read_only", else: "destructive"
        schema = op["requestBody"]["content"]["application/json"]["schema"]
        {id, contract(id, op["description"], schema, op["x-tama-scopes"], effects)}
      end

    schema = %{"type" => "object", "properties" => %{}, "additionalProperties" => false}
    text = "Read one bounded sample of the host that runs every instance."

    Map.put(
      incus,
      "system.sample",
      contract("system.sample", text, schema, ["incus.read"], "read_only")
    )
  end

  defp contract(id, description, schema, permissions, effects) do
    %{
      operation_id: id,
      contract_version: "1",
      description: description,
      usage: "Call #{id} with contract version 1 and an input object matching input_schema.",
      input_schema: schema,
      result_schema: %{"type" => "object"},
      permissions: permissions,
      resource_fields: [],
      effects: effects,
      idempotent: effects == "read_only",
      failure_codes: ["unavailable"],
      approval: if(effects == "read_only", do: "none", else: "required"),
      rollback: "not_applicable"
    }
  end
end
