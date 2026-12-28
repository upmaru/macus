defmodule Macus.Store.WorkloadDispatches do
  @moduledoc """
  Binds an agent's idempotency key to one dispatch at exOS, so that a repeated
  call finds the original request instead of making a second one, also after a
  restart.

  A key belongs to a principal and a target. The binding is committed before
  anything is sent. It holds what is needed to build the same bytes again from
  a repeated call, and a digest to tell a changed call. It does not hold the
  input, which may contain passwords, and its digest is keyed
  (`Macus.Store.DispatchSecret`).

  The key is stored as a plain digest, so an agent's key can be guessed from a
  copy of the database. That is accepted, because the lookup must work without
  the secret: if a lost secret also hid which keys are bound, a repeated call
  would look like a new request. `search` tells agents to put no secret in a key.

  A binding is never deleted, because without it a repeated call would be a new
  request.

  ## Deliveries

  exOS can refuse a repeated delivery while an earlier one is still on its way
  and is accepted afterwards. So each delivery is recorded before it is sent,
  with the time until which exOS can accept it, and `settled?/1` says whether a
  refusal is the last word.

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`.
  """

  import Ecto.Query

  alias Macus.Repo
  alias Macus.Store.{WorkloadDelivery, WorkloadDispatch}

  @doc "The dispatch bound to `key`, if there is one."
  @spec find(String.t(), String.t(), String.t()) :: WorkloadDispatch.t() | nil
  def find(principal, target, key),
    do:
      Repo.get_by(WorkloadDispatch,
        principal: principal,
        target: target,
        key_sha256: sha256(key)
      )

  @doc """
  Binds `key` to `dispatch`, unless it is bound already. Returns the dispatch
  that the key is bound to, and `:new` only to the one caller that bound it.
  With an error nothing is bound, and nothing may be sent.
  """
  @spec bind(String.t(), String.t(), String.t(), map()) ::
          {:new | :bound, WorkloadDispatch.t()} | {:error, :not_stored}
  def bind(principal, target, key, dispatch) do
    {:ok, bound} =
      Repo.transaction(fn ->
        case find(principal, target, key) do
          nil ->
            binding = %WorkloadDispatch{
              principal: principal,
              target: target,
              key_sha256: sha256(key)
            }

            {:new, binding |> struct!(dispatch) |> Repo.insert!()}

          existing ->
            {:bound, existing}
        end
      end)

    bound
  rescue
    # Its message could quote the row.
    _error in [Exqlite.Error, DBConnection.ConnectionError, Ecto.ConstraintError] ->
      {:error, :not_stored}
  end

  @doc """
  Records that `dispatch` is about to be sent and that exOS can accept it until
  then. With an error nothing may be sent.
  """
  @spec deliver(WorkloadDispatch.t(), DateTime.t()) ::
          {:ok, WorkloadDelivery.t()} | {:error, :not_stored}
  def deliver(%WorkloadDispatch{id: id}, %DateTime{} = accepted_until) do
    {:ok,
     Repo.insert!(%WorkloadDelivery{workload_dispatch_id: id, accepted_until: accepted_until})}
  rescue
    _error in [Exqlite.Error, DBConnection.ConnectionError, Ecto.ConstraintError] ->
      {:error, :not_stored}
  end

  @doc """
  Whether no other delivery of the same dispatch could be accepted any more
  when this one was sent. It also counts those that followed: they can be
  accepted after exOS refused this one. It is false when the store cannot tell.
  """
  @spec settled?(WorkloadDelivery.t()) :: boolean()
  def settled?(%WorkloadDelivery{id: id, workload_dispatch_id: dispatch, inserted_at: sent}) do
    not Repo.exists?(
      from d in WorkloadDelivery,
        where: d.workload_dispatch_id == ^dispatch and d.id != ^id and d.accepted_until >= ^sent
    )
  rescue
    _error in [Exqlite.Error, DBConnection.ConnectionError] -> false
  end

  defp sha256(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
end
