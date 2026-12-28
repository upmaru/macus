defmodule Macus.Store.WorkloadDelivery do
  @moduledoc """
  One time that Macus sent, or was about to send, a dispatch to exOS
  (`Macus.Store.WorkloadDispatches.deliver/2`).

  `accepted_until` is the latest time at which exOS can still accept it. Like
  its dispatch it has no state: it is written once, and the database refuses
  every update and deletion.
  """

  use Ecto.Schema

  schema "workload_deliveries" do
    belongs_to :workload_dispatch, Macus.Store.WorkloadDispatch
    field :accepted_until, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}
end
