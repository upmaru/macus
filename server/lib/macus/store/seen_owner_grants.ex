defmodule Macus.Store.SeenOwnerGrants do
  @moduledoc """
  What the owner grants document in exOS names (`Macus.Store.SeenOwnerGrant`).
  `Macus.ExOS.OwnerGrantsDelivery` records each one that it sees there, and
  `Macus.Store.ExOSBaselines` keeps in the baseline what it names.

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`. `seen!/3` runs inside the caller's transaction.
  """

  import Ecto.Query

  alias Macus.Repo
  alias Macus.Store.{Actor, Governed, SeenOwnerGrant}

  @doc "The document that exOS had when Macus last looked, or nil before that."
  @spec present() :: SeenOwnerGrant.t() | nil
  def present, do: Repo.one(from d in SeenOwnerGrant, where: d.current_state == "present")

  @doc "Records the document that exOS has now. The same one again records nothing."
  @spec seen!(non_neg_integer(), String.t() | nil, map()) :: SeenOwnerGrant.t()
  def seen!(revision, digest, names) do
    case present() do
      %{revision: ^revision, digest: ^digest} = present ->
        present

      earlier ->
        if earlier, do: {:ok, _} = Governed.transition(earlier, Actor.system(), "replace")

        document =
          Repo.insert!(%SeenOwnerGrant{revision: revision, digest: digest, names: names})

        {:ok, _} = Governed.created(SeenOwnerGrant.Event, document, Actor.system(), "see")
        document
    end
  end
end
