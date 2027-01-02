defmodule Macus.Store.Governed do
  @moduledoc """
  Shared rules for records whose `current_state` is governed by `eventful`.

  Every governed schema has `current_state` and `lock_version`, `use
  Eventful.Transitable` and `governs(:current_state, on: Event, lock:
  :lock_version)`. eventful updates a row only while the governed field still
  holds the state the transition started from; the lock is a second check on
  the same update, and every transition raises it by one, also one to the same
  state. When two transitions start from the same record, the later one matches
  no row, writes no event, and returns `{:error, :state_changed}`.

  A state changes only through `transition/5`, which calls
  `Eventful.Transit.perform/4`: the state and then its event
  (`Macus.Store.Event`: name, actor, the governed fields' previous and new
  values, and bounded comment and parameters) are written in one transaction.
  Other fields that change with the state (such as `revoked_at`) are written
  by an ordinary changeset in the same, outer transaction. A transition not in
  the record's graph is `{:error, :invalid_transition}` and writes nothing.

  A record's creation writes its first event with `created/4`, in the
  transaction of the caller that writes the record. Event comments are at most
  1 KiB and parameters 4 KiB of JSON; neither may hold secrets, verifiers or
  ciphertext, so callers pass only identifiers and public facts.
  """

  alias Macus.Repo
  alias Macus.Store.{Actor, Event}

  @max_comment 1_024
  @max_parameters 4_096

  @doc """
  The `Eventful.Transit` implementation body shared by governed schemas:
  dispatches `event_name` to the schema's transitions through `event`.
  """
  @spec perform(module(), struct(), Actor.t(), String.t(), keyword()) ::
          {:ok, Eventful.Transition.t()} | {:error, Eventful.Error.t()}
  def perform(event, resource, actor, event_name, opts) do
    event.handle(resource, actor, %{
      domain: Keyword.get(opts, :domain, "transitions"),
      name: event_name,
      comment: Keyword.get(opts, :comment),
      parameters: Keyword.get(opts, :parameters, %{})
    })
  end

  @doc """
  Moves `resource` along its graph by `event_name` as `actor`, then applies
  `fields` (a map of ungoverned fields, or a function of the transitioned
  resource returning one) in the same transaction. Options: `:comment`,
  `:parameters`.
  """
  @spec transition(struct(), Actor.t(), String.t(), map() | (struct() -> map()), keyword()) ::
          {:ok, struct()} | {:error, :invalid_transition | :state_changed | :invalid_metadata}
  def transition(resource, %Actor{} = actor, event_name, fields \\ %{}, opts \\ []) do
    with :ok <- bounded(opts) do
      Repo.transaction(fn ->
        with {:ok, %Eventful.Transition{resource: changed}} <-
               Eventful.Transit.perform(resource, actor, event_name, opts),
             {:ok, changed} <- apply_fields(changed, fields) do
          changed
        else
          {:error, error} -> Repo.rollback(reason(error))
        end
      end)
    end
  end

  defp apply_fields(resource, fields) when is_function(fields, 1),
    do: apply_fields(resource, fields.(resource))

  defp apply_fields(resource, fields) when map_size(fields) == 0, do: {:ok, resource}

  defp apply_fields(resource, fields) do
    resource |> Ecto.Changeset.change(fields) |> Repo.update()
  end

  defp reason(%Eventful.Error{code: :invalid_transition_event}), do: :invalid_transition

  defp reason(%Eventful.Error{code: :resource, message: %Ecto.Changeset{} = changeset}) do
    if Enum.any?(changeset.errors, fn {_field, {_message, meta}} -> meta[:stale] end),
      do: :state_changed,
      else: :invalid_transition
  end

  defp reason(%Eventful.Error{code: :resource}), do: :invalid_transition
  defp reason(%Ecto.Changeset{}), do: :invalid_transition
  defp reason(other), do: {:transition_failed, other}

  @doc """
  Writes the first event of a new governed `resource` (its first state from
  `nil`), as `actor`.
  """
  @spec created(struct(), Actor.t(), String.t(), keyword()) :: {:ok, Event.t()} | {:error, term()}
  def created(resource, %Actor{} = actor, name, opts \\ []) do
    state = resource.current_state

    with :ok <- bounded(opts) do
      Event.record(
        Repo,
        %Eventful.Record{
          name: name,
          domain: "transitions",
          field: :current_state,
          from: nil,
          to: state,
          resource: resource,
          changes: %{current_state: %{from: nil, to: state}},
          actor: actor,
          comment: Keyword.get(opts, :comment),
          parameters: Keyword.get(opts, :parameters)
        },
        %{resource: resource}
      )
    end
  end

  defp bounded(opts) do
    comment = Keyword.get(opts, :comment)
    parameters = Keyword.get(opts, :parameters, %{})

    cond do
      not (is_nil(comment) or (is_binary(comment) and byte_size(comment) <= @max_comment)) ->
        {:error, :invalid_metadata}

      not is_map(parameters) ->
        {:error, :invalid_metadata}

      byte_size(Jason.encode!(parameters)) > @max_parameters ->
        {:error, :invalid_metadata}

      true ->
        :ok
    end
  end

  @doc """
  A governed graph as sorted `{from, to, via}` triples, so tests can assert
  every transition and adding one is a reviewed change.
  """
  @spec graph(module()) :: [{String.t(), String.t(), String.t()}]
  def graph(transitions) do
    transitions.all() |> Enum.map(&{&1.from, &1.to, &1.via}) |> Enum.sort()
  end
end
