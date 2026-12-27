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

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`.
  """

  alias Macus.Repo
  alias Macus.Store.WorkloadDispatch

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

  defp sha256(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
end
