defmodule Macus.Store.PolicyChange do
  @moduledoc """
  One owner grants document that Macus sent to exOS, by its revision and
  digest (`Macus.Store.PolicyChanges`). It is stored before it is sent.
  `approvers` are the projects for which an approver entry in exactly this
  document is from Macus (`Macus.ExOS.OwnerGrants.with_owner/5`).

  Graph (`Transitions`): `sent` → `activated` (activate), `refused` (refuse,
  also when it never left this Mac) or `unanswered` (lose). `unanswered` →
  `activated` (activate) when exOS turns out to have it, or `superseded`
  (supersede) once exOS has a later one and can no longer accept this.
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "policy_changes" do
    field :revision, :integer
    field :digest, :string
    field :approvers, {:array, :string}, default: []
    field :current_state, :string, default: "sent"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  defmodule Event do
    @moduledoc "Append-only events of a policy change."
    alias Macus.Store.{Actor, PolicyChange}

    use Eventful, parent: {:policy_change, PolicyChange}, actor: {:actor, Actor}

    handle(:transitions, using: PolicyChange.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The policy change graph."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Store.PolicyChange

    PolicyChange
    |> transition([from: "sent", to: "activated", via: "activate"], fn changes ->
      transit(changes)
    end)

    PolicyChange
    |> transition([from: "sent", to: "refused", via: "refuse"], fn changes ->
      transit(changes)
    end)

    PolicyChange
    |> transition([from: "sent", to: "unanswered", via: "lose"], fn changes ->
      transit(changes)
    end)

    PolicyChange
    |> transition([from: "unanswered", to: "activated", via: "activate"], fn changes ->
      transit(changes)
    end)

    PolicyChange
    |> transition([from: "unanswered", to: "superseded", via: "supersede"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(record, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Store.PolicyChange.Event,
          record,
          actor,
          event_name,
          opts
        )
  end
end
