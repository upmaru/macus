defmodule Macus.MCP.ExOSServer do
  @moduledoc """
  `Macus.MCP.Server` for requests while agents reach Incus through exOS
  (`Macus.MCP.Route`). Only the definition of `search` differs. A test keeps
  the rest equal.
  """

  use TamaMCP.Server,
    name: "macus",
    version: "0.1.0",
    instructions:
      "Use search to find an operation for the Macus VM or its Incus workloads, then run it with execute, passing the cassette, operation_id and an input matching its input_schema. An error with dispatched true may have taken effect: check state before trying again."

  tool Macus.MCP.Tools.ExOSSearch, name: "search"
  tool Macus.MCP.Tools.Execute, name: "execute"
end
