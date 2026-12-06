defmodule Macus.Live.Subscription do
  @moduledoc """
  A subscriber's view of one observed source (`Macus.Live.subscribe/3`):
  which observer it follows, the sequence number of the entry it holds and
  that entry.
  """

  @enforce_keys [:source, :key, :opts, :topic, :observer, :ref, :seq, :current]
  defstruct @enforce_keys

  @type entry :: :pending | {:value, term()} | {:unavailable, String.t()}
  @type t :: %__MODULE__{
          source: module(),
          key: term(),
          opts: keyword(),
          topic: String.t(),
          observer: pid(),
          ref: reference(),
          seq: non_neg_integer(),
          current: entry()
        }

  @doc """
  Takes a broadcast if it is newer than what the subscription holds and
  comes from the observer it follows: `{:ok, subscription, entry}`, or
  `:ignore` for an older entry, a replaced observer's entry or another
  message.
  """
  @spec accept(t(), term()) :: {:ok, t(), entry()} | :ignore
  def accept(
        %__MODULE__{topic: topic, observer: observer, seq: held} = subscription,
        {Macus.Live, topic, observer, seq, entry}
      )
      when seq > held,
      do: {:ok, %{subscription | seq: seq, current: entry}, entry}

  def accept(_subscription, _message), do: :ignore

  @doc """
  Whether `message` says the followed observer exited. Its current entry is
  then unknown: present the topic as unavailable and call
  `Macus.Live.resubscribe/1`.
  """
  @spec down?(t(), term()) :: boolean()
  def down?(%__MODULE__{ref: ref}, {:DOWN, ref, :process, _pid, _reason}), do: true
  def down?(_subscription, _message), do: false
end
