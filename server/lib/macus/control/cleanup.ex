defmodule Macus.Control.Cleanup do
  @moduledoc false
  # Removes the control socket file when the control supervisor stops, after
  # the listener (started after this process) has closed it. Only a socket
  # of the owner is removed.

  use GenServer

  def start_link({path, uid}), do: GenServer.start_link(__MODULE__, {path, uid})

  @impl true
  def init(state) do
    Process.flag(:trap_exit, true)
    {:ok, state}
  end

  @impl true
  def terminate(_reason, {path, uid}) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :other, uid: ^uid}} -> File.rm(path)
      _ -> :ok
    end
  end
end
