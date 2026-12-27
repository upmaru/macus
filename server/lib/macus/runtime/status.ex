defmodule Macus.Runtime.Status do
  @moduledoc """
  What of the daemon's private runtime status may leave the server.

  The daemon names its private sockets in the status. They lie in the state
  directory and only the server uses them, so every public answer that holds a
  status passes through `public/1`.
  """

  @private ~w(incus_socket exos_socket)

  @doc "The status without the paths of the private sockets."
  @spec public(map()) :: map()
  def public(status) when is_map(status), do: Map.drop(status, @private)
end
