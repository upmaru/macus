defmodule Macus.Store.Actor do
  @moduledoc """
  Who performs a governed transition. `eventful` requires an actor for
  every event.

    * The owner: the Mac user the server serves, keyed `macus-owner:<uid>`
      (`Macus.Auth.owner_key/1`, the key gateway callers carry) with the
      account's short name. Owner requests on the control socket act as the
      owner.
    * `system:macus`: transitions the server makes itself, such as expiry
      and the one-time import.

  Both are upserted at every start from the server's verified owner, so a
  renamed account updates its display name. Actors are never deleted.
  Agents never act on store records.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Macus.Repo

  @system "system:macus"

  @type t :: %__MODULE__{}

  schema "actors" do
    field(:kind, :string)
    field(:key, :string)
    field(:display_name, :string)
    timestamps(type: :utc_datetime_usec)
  end

  @doc "The system actor's key."
  @spec system_key() :: String.t()
  def system_key, do: @system

  @doc """
  Upserts the owner actor for `uid` named `account`, and the system actor.
  Runs against the selected store repo.
  """
  @spec ensure(non_neg_integer(), String.t()) :: :ok | {:error, term()}
  def ensure(uid, account) when is_integer(uid) and is_binary(account) do
    with {:ok, _} <- upsert("owner", Macus.Auth.owner_key(uid), account),
         {:ok, _} <- upsert("system", @system, "Macus") do
      :ok
    end
  end

  defp upsert(kind, key, name) do
    %__MODULE__{}
    |> cast(%{kind: kind, key: key, display_name: name}, [:kind, :key, :display_name])
    |> validate_required([:kind, :key, :display_name])
    |> validate_inclusion(:kind, ["owner", "system"])
    |> Repo.insert(
      on_conflict: {:replace, [:display_name, :updated_at]},
      conflict_target: :key,
      returning: true
    )
  end

  @doc "The owner actor of `uid`, or nil."
  @spec owner(non_neg_integer()) :: %__MODULE__{} | nil
  def owner(uid), do: Repo.get_by(__MODULE__, key: Macus.Auth.owner_key(uid))

  @doc "The system actor, or nil."
  @spec system() :: %__MODULE__{} | nil
  def system, do: Repo.get_by(__MODULE__, key: @system)
end
