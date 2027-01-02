defmodule Macus.Store.OwnerGrants do
  @moduledoc """
  The owner grants documents that Macus sent to exOS or saw there
  (`Macus.Store.OwnerGrant`). `Macus.ExOS.OwnerGrantsDelivery` records each one
  before it is sent, and each one that it sees in exOS. So a lost answer can be
  compared with the policy that exOS has, also after a restart, and
  `Macus.Store.ExOSBaselines` keeps in the baseline what the one in exOS names.

  A document whose answer was lost can still arrive. exOS takes only a higher
  revision than it has, so once it has a later one, the lost one is over.

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`. Those with a `!` run inside the caller's transaction.
  """

  import Ecto.Query

  alias Macus.Repo
  alias Macus.Store.{Actor, Event, Governed, OwnerGrant}

  @open ["sent", "unanswered"]

  @doc """
  The document that exOS had when Macus last looked, or nil before that. If exOS
  had none, it is the one with revision 0 and no digest.
  """
  @spec active() :: OwnerGrant.t() | nil
  def active, do: Repo.one(from g in OwnerGrant, where: g.current_state == "active")

  @doc "Whether exOS may still have, or get, a document without Macus knowing."
  @spec open?() :: boolean()
  def open?, do: Repo.exists?(from g in OwnerGrant, where: g.current_state in @open)

  @doc "Whether Macus has ever sent a document."
  @spec sent?() :: boolean()
  def sent?, do: Repo.exists?(sent())

  @doc "Whether exOS did not take the last document that Macus sent. Macus tries again."
  @spec refused?() :: boolean()
  def refused? do
    last = from g in sent(), order_by: [desc: g.id], limit: 1
    match?(%{current_state: "refused"}, Repo.one(last))
  end

  @doc """
  A revision above `current`, the one exOS has, and all that Macus sent. exOS
  remembers used revisions even when it lost its policy, and Macus's store can
  be new too, so it is at least the time in seconds. It is also none that a
  document of somebody else has, so that each record is about one document.
  """
  @spec next_revision(non_neg_integer()) :: pos_integer()
  def next_revision(current),
    do: unused(Enum.max([current + 1, after_sent(), System.os_time(:second)]))

  defp unused(revision) do
    if Repo.exists?(from g in OwnerGrant, where: g.revision == ^revision),
      do: unused(revision + 1),
      else: revision
  end

  @doc "The number after the last document that Macus sent. Each later one has at least this."
  @spec after_sent() :: pos_integer()
  def after_sent, do: (Repo.aggregate(sent(), :max, :revision) || 0) + 1

  @doc """
  Whether a document of `revision` is from before the owner agreed to `grant`. Each
  document with that agreement has a higher revision than all that Macus sent
  before it. An entry of the same name in an earlier one is from an earlier agreement.
  """
  @spec before?(non_neg_integer(), Macus.Access.Grant.t()) :: boolean()
  def before?(revision, grant) do
    # Without its first event nothing says when the owner agreed.
    case Repo.aggregate(Event.of(grant), :min, :id) do
      nil -> true
      agreed -> revision <= (agreed |> sent_before() |> Repo.aggregate(:max, :revision) || 0)
    end
  end

  defp sent_before(event) do
    from g in sent(),
      join: e in subquery(Event.of(OwnerGrant)),
      on: e.record_id == g.id,
      where: e.name == "send" and e.id < ^event
  end

  @doc """
  Records a document that is about to be sent. `approvers` are the projects for
  which Macus wrote an approver entry in it.
  """
  @spec create!(pos_integer(), String.t(), [String.t()]) :: OwnerGrant.t()
  def create!(revision, digest, approvers \\ []) do
    insert!("send", %OwnerGrant{
      revision: revision,
      digest: digest,
      from_macus: true,
      approvers: approvers,
      current_state: "sent"
    })
  end

  defp insert!(event, grant) do
    grant = Repo.insert!(grant)
    {:ok, _} = Governed.created(grant, Actor.system(), event)
    grant
  end

  @doc """
  The projects for which Macus wrote an approver entry in the document that exOS
  has. In one that Macus did not send there are none, because the owner may have
  written each of them.
  """
  @spec approvers(non_neg_integer(), String.t() | nil) :: [String.t()]
  def approvers(revision, digest) do
    case get(revision, digest) do
      nil -> []
      grant -> grant.approvers
    end
  end

  @doc """
  Records that exOS did not take `grant`, with its code (`refuse`), or that the
  answer was lost (`lose`). `seen!/3` records that exOS has it.
  """
  @spec answer!(OwnerGrant.t(), String.t(), String.t() | nil) :: OwnerGrant.t()
  def answer!(grant, event, code \\ nil) when event in ["refuse", "lose"],
    do: move!(grant, event, %{}, comment: code)

  @doc "Gives up on answers that a stopped server or process still waited for."
  @spec abandon!() :: :ok
  def abandon! do
    for grant <- Repo.all(from g in OwnerGrant, where: g.current_state == "sent"),
        do: answer!(grant, "lose")

    :ok
  end

  @doc """
  Records the document that exOS has now, whoever wrote it, with what it `names`.
  The one before it is replaced, and a lost one that exOS can no longer take is
  over. A document that comes back is `active` again in its own record. The same
  one as last time records nothing.
  """
  @spec seen!(non_neg_integer(), String.t() | nil, map()) :: OwnerGrant.t()
  def seen!(revision, digest, names) do
    seen = get(revision, digest)
    supersede!(revision, seen)

    if seen && seen.current_state == "active" do
      seen
    else
      # exOS has one at a time.
      if earlier = active(), do: move!(earlier, "replace")
      activate!(seen, revision, digest, names)
    end
  end

  defp supersede!(revision, seen) do
    lost =
      from g in OwnerGrant,
        where: g.current_state == "unanswered" and g.revision <= ^revision,
        order_by: g.revision

    for grant <- Repo.all(lost),
        is_nil(seen) or grant.id != seen.id,
        do: move!(grant, "supersede")
  end

  defp activate!(nil, revision, digest, names) do
    insert!("see", %OwnerGrant{
      revision: revision,
      digest: digest,
      from_macus: false,
      names: names,
      current_state: "active"
    })
  end

  defp activate!(grant, _revision, _digest, names),
    do: move!(grant, "activate", %{names: names})

  defp move!(grant, event, fields \\ %{}, opts \\ []) do
    {:ok, grant} = Governed.transition(grant, Actor.system(), event, fields, opts)
    grant
  end

  defp sent, do: from(g in OwnerGrant, where: g.from_macus)

  defp get(revision, nil),
    do: Repo.one(from g in OwnerGrant, where: g.revision == ^revision and is_nil(g.digest))

  defp get(revision, digest), do: Repo.get_by(OwnerGrant, revision: revision, digest: digest)
end
