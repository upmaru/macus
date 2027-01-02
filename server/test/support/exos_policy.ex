defmodule Macus.TestSupport.ExOSPolicy do
  @moduledoc """
  exOS's deployment policy in `baseline` mode, as a handler for
  `Macus.TestSupport.ExOSRouter`. It is a fixture and no evidence about a real
  exOS.

  The policy fields follow upmaru/exos at commit `94af842`:
  `docs/deployment-policy.md`, `lib/exos/policy/document.ex`,
  `containment.ex`, `owner_grants.ex`, `store.ex` and
  `lib/exos/web/policy_controller.ex`. It checks the fields that Macus writes
  and knows no clock or validity window.

  `lists?/3` and `reads?/4` are what exOS makes of the policy when an agent
  searches and when it reads (`lib/exos/policy.ex` at commit `94af842`,
  `listed?/3` and `evaluate/4`). With `stopped: status` it has none in force.

  `:put` says what happens to the next `PUT`s:

    * `:answered`;
    * `:lost`, the document is taken and the answer is not sent;
    * `:unavailable`, it is taken and the answer is a `503`;
    * `:held`, neither, until `arrive/1` delivers it as a slow network would;
    * `{:refused, status, code}`.

  With `get: :lost` a `GET` has no answer. With `silent: true` that also is so after the
  next `PUT` without an answer, as when the connection to exOS is gone from then on.

  The host is `"vz"` and agents use the target `"vz-1"`. As in exOS (`served/2` in
  `owner_grants.ex` and `designated/3` in `store.ex` at commit `3d76c74`), both
  documents and each request about them name the host. Grants and approvers name
  the target. The seed of a test has to list both.
  """

  use Agent

  @owner "macus:owner"
  @host "vz"
  @target "vz-1"
  @id ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  @principal ~r/\A[A-Za-z0-9._:@\/+-]{1,256}\z/
  @lists ~w(principals targets operations namespaces images image_remotes profiles networks
            instance_types config_keys device_types host_paths)
  @required ~w(format kind issuer target revision grants)
  @optional ~w(not_before expires_at approvers operator_readers)

  def start_link(opts) do
    defaults = %{
      baseline: baseline(),
      current: nil,
      used: nil,
      held: [],
      put: :answered,
      get: :ok,
      silent: false,
      stopped: nil
    }

    Agent.start_link(fn -> Map.merge(defaults, Map.new(opts)) end)
  end

  @doc "Changes options while it runs."
  def set(policy, opts), do: Agent.update(policy, &Map.merge(&1, Map.new(opts)))

  @doc "The owner grants in force."
  def document(policy), do: Agent.get(policy, & &1.current)

  def revision(policy), do: document(policy)["revision"]

  @doc "The entries of the owner grants that go beyond the baseline."
  def beyond(policy) do
    case Agent.get(policy, & &1) do
      %{current: nil} -> []
      %{current: current, baseline: baseline} -> excess(current, baseline)
    end
  end

  @doc "The baseline in force."
  def bounds(policy), do: Agent.get(policy, & &1.baseline)

  @doc "The held documents arrive now. Returns what exOS makes of each."
  def arrive(policy) do
    Agent.get_and_update(policy, fn state ->
      {answers, state} = Enum.map_reduce(Enum.reverse(state.held), state, &replace(&2, &1))
      {answers, %{state | held: []}}
    end)
  end

  @doc "The operations that both documents allow `principal` in each project."
  def allowed(policy, principal) do
    for grant <- (document(policy) || %{"grants" => []})["grants"],
        principal in grant["principals"],
        operation <- grant["operations"],
        project <- grant["namespaces"] || [],
        uniq: true,
        do: {operation, project}
  end

  @doc "Whether the agent of `claims` finds `operation`, which asks for no project."
  def lists?(policy, claims, operation),
    do: judge(policy, fn layer -> Enum.any?(layer, &names?(&1, claims, operation)) end)

  @doc "Whether exOS runs the read `operation` in `project` for the agent of `claims`."
  def reads?(policy, claims, operation, project) do
    judge(policy, fn layer ->
      covering =
        for grant <- layer,
            names?(grant, claims, operation),
            project in (grant["namespaces"] || []),
            Map.get(grant, "limits", %{}) == %{},
            do: grant["approval"]

      Enum.uniq(covering) == ["restricted"]
    end)
  end

  @doc """
  Whether the policy lets the agent of `claims` ask for the write `operation` in
  `project`. exOS looks again when the owner approves it and before it is sent.
  """
  def writes?(policy, claims, operation, project) do
    judge(policy, fn layer ->
      Enum.any?(layer, &(names?(&1, claims, operation) and project in (&1["namespaces"] || [])))
    end)
  end

  @doc "The projects of all grants in which exOS runs the read."
  def readable(policy, claims, operation) do
    for grant <- Agent.get(policy, & &1.baseline)["grants"],
        project <- grant["namespaces"] || [],
        reads?(policy, claims, operation, project),
        uniq: true,
        do: project
  end

  defp judge(policy, verdict) do
    case Agent.get(policy, & &1) do
      %{stopped: nil, current: %{"grants" => own}, baseline: %{"grants" => bounds}} ->
        verdict.(own) and verdict.(bounds)

      _ ->
        false
    end
  end

  defp names?(grant, claims, operation) do
    %{"principal" => principal, "gateway" => gateway, "target" => target} = claims

    new =
      for %{"gateway" => ^gateway, "prefix" => prefix} <- grant["new_principals"] || [],
          do: prefix

    target in grant["targets"] and operation in grant["operations"] and
      (principal in grant["principals"] or
         (principal not in new and String.starts_with?(principal, new)))
  end

  @doc "A baseline as a provisioner could write it for this Mac."
  def baseline do
    projects = ["agents", "builds", "default"]
    any = [%{"gateway" => "macus", "prefix" => "agent:"}]
    base = %{"principals" => [], "new_principals" => any, "targets" => [@target]}

    %{
      "format" => "exos-policy/1",
      "kind" => "baseline",
      "issuer" => "macus",
      "target" => @host,
      "revision" => 1,
      "owners" => [@owner],
      "grants" => [
        Map.merge(base, %{
          "id" => "reads",
          "operations" =>
            ~w(incus_instance_get incus_instance_list incus_instance_state_get incus_instance_logs),
          "namespaces" => projects,
          "approval" => "restricted"
        }),
        Map.merge(base, %{
          "id" => "containers",
          "operations" => ["incus_instance_create", "incus_instance_delete"],
          "namespaces" => projects,
          "images" => [String.duplicate("a1", 32)],
          "image_remotes" => ["local"],
          "profiles" => ["default"],
          "instance_types" => ["container"],
          "config_keys" => ["limits.cpu", "limits.memory"],
          "limits" => %{"cpu" => 2, "memory_bytes" => 4_294_967_296},
          "approval" => "restricted"
        })
      ],
      "approvers" => [
        %{
          "principals" => [@owner],
          "targets" => [@target],
          "operations" => ["incus_instance_create"],
          "namespaces" => projects
        }
      ],
      "operator_readers" => [%{"principals" => [@owner], "targets" => [@target]}]
    }
  end

  def handler(policy), do: fn request -> serve(policy, request) end

  defp serve(policy, %{method: "GET", path: "/policy", claims: claims}) do
    authorized(claims, "policy.read", fn ->
      Agent.get(policy, fn state -> if state.get == :lost, do: :close, else: report(state) end)
    end)
  end

  defp serve(policy, %{method: "PUT", path: "/policy/owner-grants"} = request) do
    authorized(request.claims, "policy.write", fn ->
      Agent.get_and_update(policy, fn state ->
        state = if state.silent, do: %{state | get: :lost, silent: false}, else: state

        case state.put do
          {:refused, status, code} ->
            {refuse(status, code), state}

          :held ->
            {:close, %{state | held: [request.body | state.held]}}

          how ->
            {{status, body}, state} = replace(state, request.body)

            answer =
              case how do
                :answered -> json(status, body)
                :unavailable -> refuse(503, "policy_unavailable")
                :lost -> :close
              end

            {answer, state}
        end
      end)
    end)
  end

  defp serve(_policy, _request), do: json(200, %{})

  defp authorized(claims, scope, fun) do
    cond do
      claims["api_version"] != "1" -> refuse(400, "unsupported_execution_api")
      scope not in claims["scopes"] -> refuse(403, "scope_missing")
      claims["target"] != @host -> refuse(422, "policy_wrong_target")
      claims["principal"] != @owner -> refuse(403, "policy_forbidden")
      true -> fun.()
    end
  end

  defp report(state) do
    json(200, %{
      "mode" => "baseline",
      "target" => @host,
      "status" => state.stopped || if(state.current, do: "active", else: "policy_incomplete"),
      "policy" => nil,
      "baseline" => full(state.baseline),
      "owner_grants" =>
        if(state.current,
          do: Map.put(full(state.current), "not_permitted", excess(state.current, state.baseline))
        )
    })
  end

  defp full(document) do
    document
    |> Map.take(["issuer", "revision"])
    |> Map.merge(%{"digest" => digest(document), "document" => document})
  end

  defp replace(state, body) do
    document = Jason.decode!(body)

    with true <- valid?(document) || {400, "policy_malformed"},
         true <- document["kind"] == "owner_grants" || {422, "policy_wrong_kind"},
         true <- document["target"] == @host || {422, "policy_wrong_target"},
         true <- document["issuer"] == @owner || {422, "policy_wrong_issuer"},
         [] <- excess(document, state.baseline),
         {:ok, result} <- newer(state.used, document) do
      answer = %{
        "result" => result,
        "revision" => document["revision"],
        "digest" => digest(document)
      }

      used = {document["revision"], digest(document)}
      {{200, answer}, %{state | current: document, used: used}}
    else
      {status, code} -> {{status, error(code)}, state}
      entries -> {{422, error("policy_outside_baseline", %{"entries" => entries})}, state}
    end
  end

  # exOS remembers the highest revision, also after it lost the document.
  defp newer(nil, _document), do: {:ok, "activated"}

  defp newer({revision, digest}, document) do
    cond do
      document["revision"] > revision -> {:ok, "activated"}
      document["revision"] < revision -> {409, "policy_older"}
      digest(document) == digest -> {:ok, "unchanged"}
      true -> {409, "policy_revision_conflict"}
    end
  end

  defp valid?(document) do
    closed?(document, @required, @optional) and document["format"] == "exos-policy/1" and
      is_integer(document["revision"]) and document["revision"] > 0 and
      length(document["grants"]) <= 256 and Enum.all?(document["grants"], &grant?/1) and
      unique?(Enum.map(document["grants"], & &1["id"])) and
      Enum.all?(Map.get(document, "approvers", []), &approver?/1)
  end

  defp approver?(entry) do
    fields = ~w(principals targets operations namespaces)
    closed?(entry, fields, []) and Enum.all?(fields, &is_list(entry[&1]))
  end

  defp grant?(grant) do
    closed?(grant, ~w(id approval principals targets operations), ["limits" | @lists]) and
      Regex.match?(@id, grant["id"]) and grant["approval"] in ["always", "restricted"] and
      Enum.all?(grant["principals"], &Regex.match?(@principal, &1)) and
      Enum.all?(@lists, &(unique?(grant[&1] || []) and length(grant[&1] || []) <= 256))
  end

  defp closed?(map, required, optional),
    do: required -- Map.keys(map) == [] and Map.keys(map) -- (required ++ optional) == []

  defp unique?(list), do: Enum.uniq(list) == list

  # Each entry has to fit inside a single one of the baseline.
  defp excess(document, baseline) do
    grants =
      for grant <- document["grants"],
          fields = nearest(grant, baseline["grants"]),
          fields != [],
          do: %{"entry" => "grants/" <> grant["id"], "fields" => fields}

    grants ++
      for section <- ["approvers", "operator_readers"],
          bounds = Map.get(baseline, section, []),
          {entry, index} <- Enum.with_index(Map.get(document, section, [])),
          fields = nearest_selector(entry, bounds),
          fields != [],
          do: %{"entry" => "#{section}/#{index}", "fields" => fields}
  end

  defp nearest_selector(_entry, []), do: ["operations"]

  defp nearest_selector(entry, bounds) do
    bounds
    |> Enum.map(fn bound -> for {key, names} <- entry, names -- bound[key] != [], do: key end)
    |> Enum.min_by(&length/1)
  end

  defp nearest(_grant, []), do: ["operations"]

  defp nearest(grant, bounds),
    do: bounds |> Enum.map(&beyond(grant, &1)) |> Enum.min_by(&length/1)

  defp beyond(grant, bound) do
    new = for %{"prefix" => prefix} <- bound["new_principals"] || [], do: prefix
    named = Enum.reject(grant["principals"], &String.starts_with?(&1, new))
    limits = grant["limits"] || %{}
    caps = bound["limits"] || %{}

    within? =
      Map.keys(limits) == Map.keys(caps) and Enum.all?(limits, fn {k, v} -> v <= caps[k] end)

    lists =
      for field <- @lists,
          values = if(field == "principals", do: named, else: grant[field] || []),
          values -- (bound[field] || []) != [],
          do: field

    lists ++
      if(within?, do: [], else: ["limits"]) ++
      if(bound["approval"] == "always" and grant["approval"] != "always",
        do: ["approval"],
        else: []
      )
  end

  @doc "The digest over RFC 8785's form, written without Macus's code."
  def digest(document) do
    hash = :crypto.hash(:sha256, canonical(document))
    "sha256:" <> Base.encode16(hash, case: :lower)
  end

  defp canonical(map) when is_map(map) do
    members = for key <- Enum.sort(Map.keys(map)), do: ~s("#{key}":) <> canonical(map[key])
    "{" <> Enum.join(members, ",") <> "}"
  end

  defp canonical(list) when is_list(list),
    do: "[" <> Enum.map_join(list, ",", &canonical/1) <> "]"

  defp canonical(integer) when is_integer(integer), do: Integer.to_string(integer)

  defp canonical(text) when is_binary(text) do
    true = String.printable?(text)
    ~s(") <> String.replace(text, ["\\", "\""], &("\\" <> &1)) <> ~s(")
  end

  defp refuse(status, code), do: json(status, error(code))

  defp error(code, more \\ %{}) do
    error = %{"code" => code, "message" => code, "retryable" => false}
    %{"error" => Map.merge(error, more)}
  end

  defp json(status, body),
    do: {status, [{"content-type", "application/json"}], Jason.encode!(body)}
end
