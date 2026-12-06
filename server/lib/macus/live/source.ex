defmodule Macus.Live.Source do
  @moduledoc """
  A source of live values, observed by one `Macus.Live.Observer` per key.

  The callbacks run inside the observer process, so a source can open a
  subscription, a port or a timer in `init/2` and receive its messages in
  `handle_info/2`. A source reports what it sees and nothing more:

    * `{:value, value, state}` — the current value. Pushed only when it
      differs from the last one.
    * `{:unavailable, reason, state}` — the source is fine but there is
      nothing current to show, such as Incus being closed to clients. The
      observer keeps the source running and pushes the reason.
    * `{:error, reason, state}` — the source failed. The observer ends it
      (`terminate/1`), pushes the reason and starts it again with backoff.

  A callback that raises or exits is a failure too, reported without its
  message. Reasons are short stable strings, shown to clients, so they
  MUST NOT contain secrets or backend output.
  """

  @type key :: term()
  @type reason :: String.t()
  @type result ::
          {:noreply, state :: term()}
          | {:value, term(), state :: term()}
          | {:unavailable, reason(), state :: term()}
          | {:error, reason(), state :: term()}

  @doc "The topic name for `key`, as clients join it."
  @callback topic(key()) :: String.t()

  @doc """
  Starts observing `key`. `opts` come from `Macus.Live.subscribe/3`.

  Its first subscribers wait for it, up to the 5 s call timeout, so it
  opens what it observes and returns: slow reads belong in `handle_info/2`,
  for example after sending itself a message.
  """
  @callback init(key(), opts :: keyword()) ::
              {:ok, state :: term()}
              | {:value, term(), state :: term()}
              | {:unavailable, reason(), state :: term()}
              | {:error, reason()}

  @doc "Handles a message sent to the observer process."
  @callback handle_info(message :: term(), state :: term()) :: result()

  @doc "Ends observing: closes what `init/2` opened."
  @callback terminate(state :: term()) :: term()
end
