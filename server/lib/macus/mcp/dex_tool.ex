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

  `:exos_search_tool` is `search_tool/0` for the exOS route: a result can also
  name the sources that were not searched, under `"unavailable"`.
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
    put_in(TamaDEX.MCP.search_tool(), success ++ ["unavailable"], @unavailable)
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
