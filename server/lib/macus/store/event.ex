defmodule Macus.Store.Event do
  @moduledoc """
  One event of a governed record (`Macus.Store.Governed`): what happened, who
  did it and when. The events of every kind of record are in this one table.

  `record` is the table of the record and `record_id` its number there. This is
  no foreign key, because it can mean any of the tables. An event still always has
  its record: it is written in the transaction that writes the record, and the
  database refuses to delete a record, or to change or delete an event.

  Each record's `Event` module names this one as its recorder, so `record/3`
  writes the event of every transition. `Macus.Store.Governed.created/4` uses it
  for the first event too. Nothing else writes one.
  """

  use Ecto.Schema

  import Ecto.Changeset
  import Ecto.Query, only: [from: 2]

  alias Macus.Store.Actor

  @behaviour Eventful.Recorder

  schema "events" do
    field :record, :string
    field :record_id, :integer
    belongs_to :actor, Actor
    field :domain, :string
    field :name, :string
    embeds_one :metadata, Eventful.Metadata
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @impl true
  def record(repo, %Eventful.Record{} = transition, %{resource: %schema{id: id}}) do
    metadata =
      transition
      |> Map.take([:changes, :comment, :parameters])
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    %__MODULE__{
      record: schema.__schema__(:source),
      record_id: id,
      actor: transition.actor,
      domain: transition.domain,
      name: transition.name
    }
    |> cast(%{metadata: metadata}, [])
    |> cast_embed(:metadata)
    |> validate_required([:actor])
    |> repo.insert()
  end

  @doc """
  The events of `record`, or of all records of a schema. The numbers of events
  count over all kinds of records, so only compare them within such a query.
  """
  @spec of(struct() | module()) :: Ecto.Query.t()
  def of(%schema{id: id}), do: from(e in of(schema), where: e.record_id == ^id)

  def of(schema) when is_atom(schema),
    do: from(e in __MODULE__, where: e.record == ^schema.__schema__(:source))
end
