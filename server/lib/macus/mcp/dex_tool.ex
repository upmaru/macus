defmodule Macus.MCP.DexTool do
  @moduledoc """
  Builds the Macus `search` and `execute` TamaMCP tool modules from the
  tama-dex definitions.

  `TamaMCP.Tool` takes literal schemas, so `use Macus.MCP.DexTool, tool:
  :execute_tool` injects `TamaDEX.MCP.execute_tool/0` (or `search_tool/0`)
  at compile time: its title, description, annotations and input/output
  schemas. The tools need no tool-level scope. tama-dex checks every
  operation against the caller's verified scopes, so a scope on the tool
  would only be an outer gate.

  `:exos_search_tool` is `search_tool/0` for the exOS route: its description
  also states what exOS takes and how to ask again when something was left out,
  and a result can name the sources that were not searched, under
  `"unavailable"`.
  """

  @unavailable %{
    "type" => "array",
    "minItems" => 1,
    "description" => "Sources that were not searched. Their operations are missing.",
    "items" => %{
      "type" => "object",
      "required" => ["source", "code", "message"],
      "properties" => %{
        "source" => %{"type" => "string"},
        "code" => %{"enum" => ["exos_unavailable", "invalid_search", "unsupported_filter"]},
        "reason" => %{"type" => "string"},
        "message" => %{"type" => "string", "maxLength" => 256}
      },
      "additionalProperties" => false
    }
  }

  @exos_limits " Incus operations come from exOS, which needs a query of 1 to 16 words and at most " <>
                 "256 bytes, has no tags and returns at most 10 results. Without such a query only " <>
                 "Macus host operations are found, and unavailable says why. If truncated is true, " <>
                 "there are more results: search with a narrower query, a higher limit or " <>
                 "include_schemas false. If a result has schema_omitted, its schema did not fit: " <>
                 "search for its operation_id with a lower limit."

  defmacro __using__(opts) do
    tool = definition(Keyword.fetch!(opts, :tool))

    quote do
      use TamaMCP.Tool,
        task: :disabled,
        scopes: [],
        title: unquote(tool.title),
        description: unquote(tool.description),
        annotations: unquote(Map.to_list(tool.annotations))

      raw_input_schema(unquote(Macro.escape(tool.input_schema)))
      raw_output_schema(unquote(Macro.escape(tool.output_schema)))
    end
  end

  @doc "The definition behind a tool name of this module or of `TamaDEX.MCP`."
  @spec definition(atom()) :: TamaDEX.MCP.definition()
  def definition(:exos_search_tool) do
    success = [Access.key!(:output_schema), "oneOf", Access.at(0), "properties"]

    TamaDEX.MCP.search_tool()
    |> put_in(success ++ ["unavailable"], @unavailable)
    |> Map.update!(:description, &(&1 <> @exos_limits))
  end

  def definition(tool), do: apply(TamaDEX.MCP, tool, [])

  @doc """
  Sends a tama-dex handler response as structured content. An `"error"`
  object, or an executor's own `"operation_error"` (always `"dispatched" =>
  true`), is a tool error; the caller reconciles a dispatched error rather
  than retrying.
  """
  @spec respond(map()) :: {:ok, TamaMCP.Response.t()}
  def respond(structured) when is_map(structured) do
    failed? = Map.has_key?(structured, "error") or Map.has_key?(structured, "operation_error")
    build = if failed?, do: &TamaMCP.Response.tool_error/1, else: &TamaMCP.Response.success/1

    {:ok,
     build.(
       structured_content: structured,
       content: [TamaMCP.Response.text(Jason.encode!(structured))]
     )}
  end
end
