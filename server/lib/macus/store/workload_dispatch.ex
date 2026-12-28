defmodule Macus.Store.WorkloadDispatch do
  @moduledoc """
  What Macus sent, or was about to send, to exOS for one idempotency key of
  an agent (`Macus.Store.WorkloadDispatches`).

  It has no state and no transitions: it is written once, and the database
  refuses every update and deletion. What became of the request is known to
  exOS alone.
  """

  use Ecto.Schema

  schema "workload_dispatches" do
    field :principal, :string
    field :target, :string
    field :key_sha256, :string
    field :operation, :string
    field :contract_version, :string
    field :dispatch_id, :string
    field :nonce, :string
    field :body_hmac, :string
    field :secret_id, :string
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}
end
