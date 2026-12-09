defmodule Macus.Ingress.Supervisor do
  @moduledoc false

  use Supervisor

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    children = [
      {Macus.Ingress.Listener, Keyword.put(opts, :name, Macus.Ingress.Listener)},
      {Macus.Ingress, opts}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end
end
