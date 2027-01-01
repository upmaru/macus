defmodule Macus.Store.SentOwnerGrants do
  @moduledoc """
  The owner grants documents that Macus sent to exOS
  (`Macus.Store.SentOwnerGrant`), so that a lost answer can be compared with
  the policy exOS has, also after a restart.

  A document whose answer was lost can still arrive. exOS takes only a higher
  revision than it has, so once it has a later one, the lost one is over.

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`, inside the caller's transaction.
  """

  import Ecto.Query

  alias Macus.Repo
  alias Macus.Store.{Actor, Governed, SentOwnerGrant}

  @open ["sent", "unanswered"]

  @doc "Whether exOS may still have, or get, a document without Macus knowing."
  @spec open?() :: boolean()
  def open?, do: Repo.exists?(from c in SentOwnerGrant, where: c.current_state in @open)

  @doc "Whether exOS did not take the last document. Macus tries again."
  @spec refused?() :: boolean()
  def refused? do
    last = from c in SentOwnerGrant, order_by: [desc: c.id], limit: 1
    match?(%{current_state: "refused"}, Repo.one(last))
  end

  @doc """
  A revision above `current`, the one exOS has, and all that Macus sent. exOS
  remembers used revisions even when it lost its policy, and Macus's store can
  be new too, so it is at least the time in seconds.
  """
  @spec next_revision(non_neg_integer()) :: pos_integer()
  def next_revision(current),
    do: Enum.max([current + 1, after_sent(), System.os_time(:second)])

  @doc "The number after the last document that Macus sent. Each later one has at least this."
  @spec after_sent() :: pos_integer()
  def after_sent, do: (Repo.aggregate(SentOwnerGrant, :max, :revision) || 0) + 1

  @doc """
  Records a document that is about to be sent. `approvers` are the projects for
  which Macus wrote an approver entry in it.
  """
  @spec create!(pos_integer(), String.t(), [String.t()]) :: SentOwnerGrant.t()
  def create!(revision, digest, approvers \\ []) do
    change =
      Repo.insert!(%SentOwnerGrant{revision: revision, digest: digest, approvers: approvers})

    {:ok, _} = Governed.created(SentOwnerGrant.Event, change, Actor.system(), "send")
    change
  end

  @doc """
  The projects for which Macus wrote an approver entry in the document that exOS
  has. In one that Macus did not send there are none, because the owner may have
  written each of them.
  """
  @spec approvers(non_neg_integer(), String.t() | nil) :: [String.t()]
  def approvers(_revision, nil), do: []

  def approvers(revision, digest) do
    case Repo.get_by(SentOwnerGrant, revision: revision, digest: digest) do
      nil -> []
      change -> change.approvers
    end
  end

  @doc "The answer to `change`: `activate`, `refuse` with exOS's code, or `lose`."
  @spec answer!(SentOwnerGrant.t(), String.t(), String.t() | nil) :: SentOwnerGrant.t()
  def answer!(change, event, code \\ nil) do
    {:ok, change} = Governed.transition(change, Actor.system(), event, %{}, comment: code)
    change
  end

  @doc "Gives up on answers that a stopped server or process still waited for."
  @spec abandon!() :: :ok
  def abandon! do
    for change <- Repo.all(from c in SentOwnerGrant, where: c.current_state == "sent"),
        do: answer!(change, "lose")

    :ok
  end

  @doc "Compares what was sent without an answer with the policy that exOS has."
  @spec compare!(non_neg_integer(), String.t() | nil) :: :ok
  def compare!(revision, digest) do
    lost = from c in SentOwnerGrant, where: c.current_state == "unanswered", order_by: c.revision

    for change <- Repo.all(lost), change.revision <= revision do
      same? = {change.revision, change.digest} == {revision, digest}
      answer!(change, if(same?, do: "activate", else: "supersede"))
    end

    :ok
  end
end
