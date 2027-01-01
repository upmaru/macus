defmodule Macus.MCP.ProjectRequest do
  @moduledoc """
  `macus_project_request`, with which an agent asks the owner for the project of the
  repository or the folder that it works in (`Macus.Store.ProjectRequests`).

  It belongs to the exOS route alone, so only `Macus.MCP.ExOS` knows it. It is in no
  operation document, and on the direct route it is `not_found` like any other name. A
  search shows it to an agent that may ask for changes now, and `execute` asks the
  store again. It works while exOS does not answer.

  The answer is `active` with the name of the project, `waiting` or `denied`. It does
  not say that another agent has the project, and it says `waiting` until exOS has
  confirmed that the agent can use it. The operation cannot answer a request.

  An agent can send a link with a password in it, also as the name of a field. So
  nothing here repeats what it sent, and its input is not checked by a schema, whose
  errors have the names of fields. `Macus.ExOS.RepoAddress` reads it.
  """

  alias Macus.MCP.CallLimit
  alias Macus.Store
  alias Macus.Store.{ProjectRequests, WorkloadRoutes}

  @cassette "macus"
  @operation "macus_project_request"
  @tags ["project"]
  # As long as a search waits for exOS.
  @search_ms 10_000
  @repeat "Repeat this call to see. It never makes a second request."

  @summary "Ask for the project of your repository"
  @description "Ask the owner for the Incus project of the repository or folder that you work in. " <>
                 "You need one before you create anything. " <>
                 "Send either repository or folder, and only the address or the name. " <>
                 "Never send a link, a password or a token: the owner sees what you send, and Macus keeps it. " <>
                 "The state is active with the name of your project, waiting until the owner has agreed " <>
                 "and the project is ready, or denied. " <>
                 "Repeat the call at any time to see the state or to find your project again. " <>
                 "It never makes a second request. At most #{ProjectRequests.most()} of your requests can wait."

  @fields %{
    "repository" => %{
      "type" => "string",
      "maxLength" => 255,
      "description" =>
        "The address of the repository, such as upmaru/macus or gitlab.example.com/team/api. " <>
          "Without a host it is on github.com. No link such as https://…"
    },
    "folder" => %{
      "type" => "string",
      "maxLength" => 255,
      "description" =>
        "For a folder without a repository: its own name, such as notes. Never the path."
    }
  }
  @schema %{
    "type" => "object",
    "properties" => @fields,
    "additionalProperties" => false,
    "oneOf" => [%{"required" => ["repository"]}, %{"required" => ["folder"]}]
  }

  @word ~r/[\p{L}\p{N}]+/u
  @words Regex.scan(
           @word,
           String.downcase(
             Enum.join([@operation, @summary, @description | @tags], " ") <>
               Enum.map_join(@fields, fn {name, field} -> " #{name} #{field["description"]}" end)
           )
         )
         |> List.flatten()
         |> Enum.uniq()

  @doc "The ID of the operation, in the cassette `macus`."
  @spec operation() :: String.t()
  def operation, do: @operation

  @doc "Whether `arguments` of a call, or a step of a batch, name the operation."
  @spec named?(term()) :: boolean()
  def named?(arguments),
    do: match?(%{"cassette" => @cassette, "operation_id" => @operation}, arguments)

  @doc "The operation as a result of `search`, or none if it does not match or the caller may not use it."
  @spec search(map(), TamaMCP.Context.t()) :: [map()]
  def search(arguments, context) do
    if matches?(arguments) and offered?(context),
      do: [result(Map.get(arguments, "include_schemas", true))],
      else: []
  end

  # As tama-dex does it: each word is the beginning of one in the texts.
  defp matches?(arguments) do
    words = Regex.scan(@word, String.downcase(arguments["query"] || "")) |> List.flatten()

    arguments["cassette"] in [nil, @cassette] and arguments["source"] in [nil, @cassette] and
      Map.get(arguments, "tags", []) -- @tags == [] and
      Enum.all?(words, fn word -> Enum.any?(@words, &String.starts_with?(&1, word)) end)
  end

  defp offered?(context) do
    CallLimit.run(min(CallLimit.call_ms(), @search_ms), fn ->
      ask_store(context, &WorkloadRoutes.access(&1, DateTime.utc_now()))
    end)
    |> then(&match?({:ok, {:ok, _principal, :changes}}, &1))
  end

  defp result(schema?) do
    base = %{
      "cassette" => @cassette,
      "cassette_version" => nil,
      "operation_id" => @operation,
      "source" => @cassette,
      "summary" => @summary,
      "description" => @description,
      "description_truncated" => false,
      "tags" => @tags,
      "scopes" => ["incus.write"],
      "destructive" => false,
      "deprecated" => false,
      "confirmation" => nil,
      "bounds" => %{}
    }

    if schema?, do: Map.put(base, "input_schema", @schema), else: base
  end

  @doc "Runs the operation with the arguments of `execute`."
  @spec execute(map(), TamaMCP.Context.t()) :: map()
  def execute(arguments, context) do
    asked =
      CallLimit.run(CallLimit.call_ms(), fn ->
        ask_store(context, &ProjectRequests.request(&1, arguments["input"]))
      end)

    case asked do
      {:ok, {:ok, state}} -> answer(state)
      {:ok, {:error, reason}} -> refused(reason)
      :timeout -> unknown("timeout")
      :ended -> unknown("route_changing")
    end
  end

  # The token's ID comes from its verifier, never from the request.
  defp ask_store(context, question) do
    with %{"token_id" => token_id} when is_binary(token_id) <- context.claims,
         {:ok, state, _uid} <- Macus.Auth.owner() do
      Store.run(state, fn -> question.(token_id) end)
    else
      _ -> {:error, :not_permitted}
    end
  end

  defp answer(state) do
    result =
      case state do
        {:active, project} ->
          %{
            "state" => "active",
            "project" => project,
            "message" => "This is your project. Name it as project in Incus operations."
          }

        :waiting ->
          %{
            "state" => "waiting",
            "message" =>
              "You cannot use a project for this yet. The owner has to agree first, and then Macus makes it ready. #{@repeat}"
          }

        :denied ->
          %{
            "state" => "denied",
            "message" =>
              "The owner denied this. For a day Macus does not ask again for the same address."
          }
      end

    %{
      "cassette" => @cassette,
      "operation_id" => @operation,
      "source" => @cassette,
      "result" => result
    }
  end

  defp refused(:not_permitted),
    do: error("not_found", "No such operation is available to this caller.")

  defp refused(:store_unavailable),
    do: error("not_ready", "Macus cannot ask the owner now. Try again shortly.")

  defp refused(:too_many_requests),
    do:
      error(
        "not_ready",
        "#{ProjectRequests.most()} of your requests wait for the owner already, so this one was not made. Try again when one of them has ended.",
        "too_many_requests"
      )

  # One of the fixed words of `Macus.ExOS.RepoAddress`.
  defp refused(word),
    do: error("invalid_input", why(word) <> " Nothing of it was kept.", Atom.to_string(word))

  defp why(:one_input), do: "Send either repository or folder as text, and nothing else."
  defp why(:too_long), do: "An address has at most 255 bytes."

  defp why(:link),
    do:
      "Send no link, and no address with @ or a question mark, because it can have a password in it. Send only the address, such as upmaru/macus."

  defp why(:characters),
    do: "An address has only ASCII letters, digits, dots, underscores and hyphens."

  defp why(:parts),
    do:
      "A repository is an owner and a name, such as upmaru/macus, with its host before them if that is not github.com. A folder is only its own name."

  defp unknown(code) do
    "dispatch_failed"
    |> error("It is not known whether the owner has this request. #{@repeat}", code)
    |> put_in(["error", "dispatched"], true)
  end

  @doc "The answer to a batch with this operation."
  @spec alone() :: map()
  def alone, do: error("not_batchable", "#{@operation} runs alone. Nothing was run.")

  defp error(kind, message, code \\ nil) do
    error = %{"kind" => kind, "dispatched" => false, "message" => message}
    %{"error" => if(code, do: Map.put(error, "details", %{"code" => code}), else: error)}
  end
end
