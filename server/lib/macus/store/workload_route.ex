defmodule Macus.Store.WorkloadRoute do
  @moduledoc """
  One change of the route agent requests take: `exos` for a switch to exOS,
  `direct` for a rollback (`Macus.Store.WorkloadRoutes`). The table is
  append-only, so the number of its records is the number of changes.
  """

  use Ecto.Schema

  alias Macus.Store.Actor

  schema "workload_routes" do
    field :route, :string
    belongs_to :actor, Actor
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}
end
